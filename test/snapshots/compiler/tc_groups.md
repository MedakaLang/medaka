# META
source_lines=2807
stages=DESUGAR,MARK
# SOURCE
-- tc_groups: binding-group analysis and the generalization policy at a binding boundary: the
-- free-variable walk that forms groups, the value restriction and the recursive-value restriction
-- (`checkRecursiveValue`, `checkRecBindNonFunction`, `checkLetGroupCycles`), group generalization,
-- goals required below (`requireGoalsBelow`) and the prerequisite walk over them
-- (`nestedRequireGoals`), signature constraints.  The mark pass over groups and the write-back of
-- its clauses are `tc_occurrence`.
--
-- Spec: HM-CORE section 1 (gen-value), section 4, section 5 (owed, #2555); DICT section 4.1 G2,
-- section 6.3 at binders.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_pat`,
-- `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import support.diag_codes.{DiagCode(..)}
import list.{findMap, indexed, mapWithIndex, reverse, sortBy, zip}
import types.tc_types.{
  dynFor,
  OblProjection(..),
  GoalReach(..),
  BindingRole(..),
  BuiltinClass(..),
  Predicate(..),
  Provenance(..),
  RecDictApp(..),
  UObligation(..),
  ConstraintReg,
  DeclEnvModule,
  DynCtx,
  GoalPayload(..),
  GoalWindow,
  GraphCtx,
  HeldWrittenGoal(..),
  ImplRow(..),
  InstRef(..),
  ModuleCtx,
  Obligation,
  ReqStep(..),
  ReqWalk,
  ScopedMember,
  SigVars,
  SiteKind(..),
  siteFor,
  TcEnv,
  ReqStep(..),
}
import types.tc_mono.{
  authCellsIn,
  oncePerVars,
  boundTyvarIds,
  cohApply,
  containsI,
  declaredOblArgId,
  declaredOblArgOk,
  dedupI,
  hasDupI,
  headsUnifier,
  isBareTyvarMono,
  monoUnboundIds,
  monoVarCells,
  monoVectorClosed,
  oblArgKey,
  oblArgKeyNaming,
  patVarsListTc,
  patVarsTc,
  propParamNamesTc,
  schemeIds,
  schemeMono,
  sigCellsOf,
  sigTvarIds,
  tyvarId,
  tyVarNames,
  unrigidSig,
}
import types.tc_diag_text.{
  annotTooGeneralMsg,
  openedGoalMsg,
  groundedSigVarMsg,
  letRecNonFunctionMsg,
  localCyclicValueMsg,
  escapedSigVarsMsg,
  contextOverExpansiveMsg,
  mainContextMsg,
  sigOverExpansiveMsg,
  sigTooGeneralMsg,
  siblingSharedSigVarMsg,
}
import types.tc_state.{mctxAtIfSome, wLive}
import types.tc_env.{
  builtinIfaceRef,
  ceLookupAt,
  ceRowOrd,
  envAlphaLets,
  extendLocalVar,
  foldFunClauses,
  funClausePair,
  ieRowIface,
  ieRowInst,
  ieRowOrd,
  ieRowTys,
  ieRowsOwnedBy,
  ifaceTabKey,
  implMethodNameTc,
  lookupCtorIdent,
  namesToSet,
  originMethodName,
  seedAlphaLets,
}
import types.tc_diag.{
  boundaryOwnsOpen, ppTypeHere, pushTypeError, pushTypeErrorAt,
  pushTypeErrorOnceAt
}
import types.route_key.{ifaceWordOf}
import types.effect_authority.{
  authvarId, authvarLevel, authvarName, isClosedLevel, Authority(..), Authvar
}
import types.tc_unify.{
  escapedVariables,
  freeGenVars,
  poisonVars,
  generalizeBindingDeclared,
  lowerAuthLevels,
  monoUnboundVarLevels,
  lowerRowLevels,
  lowerToCurrent,
  quantifiesNothing,
  unify,
  unifyInto,
  wantAuthorityWith,
}
import types.tc_decls_types.{
  fromAstTypeE, sigConstraintsOf, writtenTypeRecovers
}
import types.tc_decls.{constraintNameMonos}
import types.tc_solve_givens.{
  goalGivenAt, lookupPredicateSlots, predicateSlotKnownArgs
}
import types.tc_scope.{methodIfaceHere}
import types.tc_solve_entail.{
  determinedGoalInstance,
  freshRowHeadsTvs,
  openRowReqMatch,
  goalCandidates,
  goalIsProjection,
  goalReach,
  goalRows,
  occurrenceParamMonos,
  rowHeadMatches,
  selectedRowReqMatch,
  reqWalkEnter,
  reqWalkSeed,
}
import types.tc_solve.{
  determineByUniqueInstance,
  equateGoalIndices,
  determinePrerequisite,
  goalVarsAllHeld,
  goalWindowOf,
  posedByLocalUses,
  goalsSince,
  isLocalAbsName,
  localSourceName,
  methodReturnArgs,
  recDictAppEntry,
  reqToObligation,
  uOblArgs,
  noteWalkGoalFollowed,
  solvedReusably,
  walkGoalFollowed,
}
import types.tc_solve_check.{
  goalPredsOver,
  handOffPartialVars,
  joinedVars,
  predsLeftOver,
  residualBoundPreds,
  uncarriedVars,
  undeterminedGoalExempt,
  prerequisiteOnWalk,
}
import types.tc_effects.{
  ownIndices, quantifyCarriedIndices, scopeRolesOf, LeftIndices(..)
}
import types.tc_grants.{clausesAt, clausesOf, evOrdinal}
import types.tc_init.{InitViolation(..), localCycles}
import types.tc_occurrence.{ctorHeadShaped, isSyntacticValue, valueReferences}
import frontend.ast.{
  constraintTakesSlot, Arm(..), BinderId(..), Constraint(..), Decl(..),
  DoStmt(..), Expr(..), FieldAssign(..), FunClause(..), Guard(..), GuardArm(..),
  Ident(..), IfaceMethod(..), ImplMethod(..), InterpPart(..), LetBind(..),
  Loc(..), MethodDefault(..), NameRef(..), Ns(..), Pat(..), Require(..),
  Section(..), Super(..), Ty(..), firstTyLoc, identModule, letBindName,
  stripLocE
}
import types.repr.{
  Tyvar(..),
  AuthResidual(..),
  IfaceRef(..),
  Mono(..),
  Scheme(..),
  VecObl(..),
  normalize,
}
import types.effect_bindings.{BindingSummary(..)}
import types.effect_infer.{AlphaBinder(..)}
import types.effect_rows.{effvarId, EffRow(..), Effvar, effrowNorm, pureRow}
import map.{Map}
import support.ordmap.{
  omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omLookup, omMapValues,
  omSize, OrdMap
}
import types.effect_solver.{ScopeRoles(..)}
import types.superclass.{SuperNode(..)}
import support.util.{
  allList,
  anyList,
  contains,
  dedup,
  dedupBy,
  filterList,
  isEmptyL,
  isNonEmptyL,
  joinWith,
  lenKey,
  listLen,
  lookupAssoc,
}
import frontend.desugar.{exprSpanLoc}
import types.registry.{regKeyOfTab}
import support.scc.{tarjanSCCs}
import map as IdMap

idSetInsertAll : List Int -> Map Int Unit -> Map Int Unit
idSetInsertAll [] m = m
idSetInsertAll (i :: rest) m = idSetInsertAll rest (IdMap.insert i () m)

-- ── value restriction (T1) ────────────────────────────────────────────────
-- A binding RHS is *non-expansive* (a syntactic value, `isSyntacticValue` in
-- compiler/types/tc_occurrence.mdk) iff it cannot allocate a
-- mutable cell: literals, variables and lambdas are values; annotations are
-- transparent; tuples/lists are values iff their elements are.  Constructor
-- applications of non-expansive arguments are non-expansive (SML value
-- restriction relaxation, Phase 66 extension) EXCEPT `Ref`, excluded by name in
-- `isDeclaredCtorHead` below: generalizing `Ref x` would be unsound (polymorphic
-- reference: write at one type, read at another).
--
-- The head test is an actual constructor lookup, not a spelling test —
-- issue 1150 (S0, memory-safety), fixed 2026-08-26.  `isDeclaredCtorHead`
-- asks `lookupCtorIdent`, so the predicate now answers "is this name a
-- REAL, DECLARED constructor?" instead of "does this name start with a capital
-- letter?".  Threading the `TcEnv` this needs is why `isNonexpansive`,
-- `clausesAreValue`/`clauseIsValue`,
-- `memberClauseIsValue` and `sccSchemes` all take an env parameter.
--
-- What the old first-character heuristic (`ctorHeadShaped`, retained below
-- only as a cheap pre-filter) got wrong: a MODULE ALIAS is REQUIRED to be
-- uppercase (`aliasNameFor`, frontend/parser.mdk — lowercase is a hard parse
-- error) and an alias-qualified value desugars to a FLAT `EVar` carrying the
-- dotted name (`rewriteAliasQual`, frontend/desugar.mdk, via `qualifiedLocal`
-- in frontend/ast.mdk: `"\{alias}.\{n}"`).  So `ctorHeadIsUpper "H.new"` (its first form) read
-- `'H'` and said True: EVERY alias-qualified call in the language was
-- CLASSIFIED as a constructor application.  Classification is not the whole
-- test: the spine walk also tests every argument, so it
-- still rejects the spine if any argument is expansive, so `H.f (g 1)` was
-- classified but NOT generalized.  It was enough for the repro, whose argument
-- is a value: `let m = H.new ()` over `stdlib/hash_map.mdk` yielded a
-- polymorphic mutable table — `check` exit 0, `run` E-NOT-A-FUNCTION, built
-- binary SEGFAULT.  Under the lookup, `"H.new"` is absent from the ctor map and
-- the binding is value-restricted: `check` REJECTS the program.
--
-- Why the lookup is sound (i.e. why "present in the ctor map" implies "really a
-- constructor").  `lookupCtorIdent` reads `TcEnv`'s 2nd `OrdMap`, and that map is
-- written in exactly TWO places — `addCtor` (sole call site, inside
-- `addVariants`, reached only from `registerVariants`, itself called only from
-- `registerData`'s `DData` and `DNewtype` arms) and the two prelude ctors
-- `True`/`False`, hand-seeded straight into the map by `builtinCtors`, bypassing
-- `addCtor` entirely.  Both writers are constructor-only, so `addCtor` alone is
-- not the writer set.  Re-derive with
-- `grep -n 'addCtor\|builtinCtors' compiler/types/typecheck.mdk`.
--
-- An uppercase mutable-cell extern cannot pass the head test, BY CONSTRUCTION
-- rather than by audit: the grammar still permits an
-- uppercase extern NAME (`externNameFor (TUpper x) = emit x`,
-- frontend/parser.mdk, vs `identNameFor`, which accepts only `TIdent`), but an
-- extern is never passed to `addCtor`, so no extern — uppercase or not — can
-- pass the head test any more.  `Ref` (`extern Ref : a -> Ref a`,
-- stdlib/runtime.mdk) is exactly such an extern; its by-name exclusion is kept
-- below purely as defense-in-depth, since the lookup alone already rejects it.
-- See issue 1150 and docs/spec/DICT-SEMANTICS.md §4.1 G2.
--
-- Record creates are non-expansive iff all field expressions are.
-- Note: this ignores the `mut` flag (like the oracle), so `let mut x = []`
-- generalizes — the separate `mut`-gen hole is a both-sides follow-up (T1b).
export
isNonexpansive : TcEnv -> Expr -> Bool
isNonexpansive env e = isSyntacticValue (isDeclaredCtorHead env) e

-- The head test itself: `name` is a constructor DECLARED in this `TcEnv`, asked of
-- the environment via `lookupCtorIdent` rather than guessed from its spelling (issue
-- 1150; see the head-test paragraph on `isNonexpansive` above).  `Ref` stays
-- excluded by name as defense-in-depth: it is an extern FUNCTION, never passed to
-- `addCtor`, so `lookupCtorIdent` already rejects it on its own.
--
-- `ctorHeadShaped` is a pure FAST PATH in front of the lookup: an ordinary
-- function-application head, the overwhelmingly common `let` RHS, fails on a
-- character read instead of an `OrdMap` probe.
isDeclaredCtorHead : TcEnv -> Option Ident -> String -> Bool
isDeclaredCtorHead env ident name =
  name /= "Ref"
    && ctorHeadShaped name
    && isSome (lookupCtorIdent env ident name)

-- ── references that take evidence ────────────────────────────────────────────
-- A reference to a method, to a constrained name or through a numeric literal is
-- elaborated to an application of dictionaries.  While one of them is a parameter of the
-- binding, the binding is a function and each use evaluates its body again.  When every
-- one is an instance's, the body is evaluated once, and it is a value only if what the
-- reference denotes there is: a definition with parameters, or a right-hand side that
-- is itself a value.  DICT-SEMANTICS section 4.1 G2.

-- The goal, obligation and call windows as they stood when a binding's scope opened.
public export data GoalMarks = GoalMarks {
  gmGoals : Int,
  gmObls : Int,
  gmCalls : Int,
}

-- What makes a binding evaluate once something its uses would share: the form of its
-- right-hand side, or a reference in it, as written; or that the binding is `main`, which
-- the program runs once and passes no dictionary.
public export data Obstacle =
  | ExpansiveForm
  | EvaluatedReference String
  | RunWithoutDictionary

-- Why a binding of the right-hand sides [bodies] at type [t] is not a value, if it is
-- not.  Asked once the binding's scope has closed and its goals are improved, determined
-- and defaulted: before that, the instance a reference selects is not known.  This is
-- what generalizes a binding; `isNonexpansive`, which takes every reference for a value,
-- is asked earlier and never answers no where this finds nothing.  [abstracts] is
-- whether the binding takes a dictionary parameter.
valueObstacle : TcEnv ->
  GoalMarks ->
  (Unit -> Bool) ->
  Mono ->
  List Expr ->
  Option Obstacle
valueObstacle env marks abstracts t bodies
  | not (allList (isNonexpansive env) bodies) = Some ExpansiveForm
  | otherwise = match filterList takesEvidence (flatMap valueReferences bodies)
    [] => None
    _ if quantifiesNothing env.teDyn.dcModule t => None
    refs =>
      let goals = goalsByNodeSince env.teDyn.dcModule marks.gmGoals
      match filterList (e => not (refIsValue env goals e)) refs
        e :: _ if not (abstracts ()) =>
          Some (EvaluatedReference (referenceText e))
        _ => None

referenceText : Expr -> String
referenceText (EMethodAt name _ _) = name
referenceText (EDictAt name _ _) = localSourceName name
referenceText (ENumLit n _ "") = intToString n
referenceText (ENumLit _ _ written) = written
referenceText (EWideLit _ _ _ written) = written
referenceText _ = "it"

-- Any reference but a plain variable may carry a dictionary.
takesEvidence : Expr -> Bool
takesEvidence (EVar _) = False
takesEvidence (ERef _ _) = False
takesEvidence _ = True

-- Whether a local binding is a value.  It declares no context: it abstracts the
-- predicates its goals leave over its own variables, if the mark pass made it a binder
-- that can carry them.
--
-- [evaluated] holds the rows evaluating the right-hand side recorded for the body
-- around it.  A binding that abstracts a dictionary is evaluated again at each
-- use, and a row is charged once, where the binding stands: so a right-hand
-- side that performs is no value, whatever its form (DICT-SEMANTICS 4.1 G3).  A
-- reference to a method or a name declared with a forcing row is the case
-- (`mk : <Stdout> a`); a lambda's body records nothing where the lambda stands.
-- A binding whose form is a value's and whose type has variables to quantify is
-- noted, so that a clash at a use of it can say why it keeps one type.
export
localIsValue : TcEnv ->
  GoalMarks ->
  String ->
  BinderId ->
  Mono ->
  List EffRow ->
  List Expr ->
  Bool
localIsValue env marks name bid t evaluated bodies =
  let mctx = env.teDyn.dcModule
  let abstracts = _ => isLocalAbsName name && abstractsOverOwn mctx marks t
  let isValueForm = isNone (valueObstacle env marks abstracts t bodies)
  let performs = anyList rowMayPerform evaluated
  if isValueForm && performs && not (quantifiesNothing mctx t) then
    mctx.mcCells.performingLocals :=
      (bid, localSourceName name) :: !mctx.mcCells.performingLocals
  isValueForm && not performs

-- Whether what recorded [row] may perform: the row holds an atom, or a tail
-- nothing has solved to the empty row.  Asked once the binding's effect scope
-- has closed.
rowMayPerform : EffRow -> Bool
rowMayPerform row = match effrowNorm row
  EffRow [] None => False
  _ => True

abstractsOverOwn : ModuleCtx -> GoalMarks -> Mono -> Bool
abstractsOverOwn mctx marks t =
  let own = dedupI (freeGenVars mctx.mcCells.currentLevel.value t)
  isNonEmptyL (predsLeftOver mctx own marks.gmObls marks.gmCalls)

-- A signed binding abstracts its written context, an unsigned one what its goals leave.
memberAbstracts : ModuleCtx -> GoalMarks -> ScopedMember -> Bool
memberAbstracts mctx marks member
  | member.smSigned.value =
    any
      (ty => isNonEmptyL (slotConstraintsOf ty))
      (declaredTypeOf mctx member.smName)
  | otherwise = abstractsOverOwn mctx marks member.smMono

-- The goals recorded since [mark], under the ordinal of the node each was posed for.
goalsByNodeSince : ModuleCtx -> Int -> Map Int (List Obligation)
goalsByNodeSince mctx mark =
  fold
    (acc o =>
      let node = evOrdinal o.oNode
      IdMap.insert node (o :: optionOr [] (IdMap.get node acc)) acc)
    IdMap.empty
    (goalsSince mctx.mcGraph mark)

-- Whether the reference [e] of a binding that takes no dictionary is a value, from the
-- goals recorded for its node.  One with nothing of its own left to quantify is, and so
-- is one whose goal no instance answers yet (`goalIsOpen`).  A literal or a constrained
-- name that recorded no goal takes no dictionary.
refIsValue : TcEnv -> Map Int (List Obligation) -> Expr -> Bool
refIsValue env goals e =
  let mctx = env.teDyn.dcModule
  let goalsAt = ev => optionOr [] (IdMap.get (evOrdinal ev) goals)
  match e
    ENumLit _ ev _ => allList (literalGoalIsValue mctx) (goalsAt ev)
    EWideLit _ _ ev _ => allList (literalGoalIsValue mctx) (goalsAt ev)
    EMethodAt name _ ev => anyList (methodGoalIsValue mctx name) (goalsAt ev)
    EDictAt name ref ev => allList (dictGoalIsValue env name ref) (goalsAt ev)
    _ => False

-- A goal over the binding's own variables alone, which no instance answers: nothing is
-- evaluated at one.  The binding abstracts the goal, or its signature leaves the
-- constraint out and `checkWrittenContext` rejects it for that.  An instance
-- answers such a goal only where a boundary's determination committed the goal to it.
goalIsOpen : ModuleCtx -> IfaceRef -> List Mono -> Bool
goalIsOpen mctx iface args =
  isNonEmptyL args
    && allList
      (arg => isBareTyvarMono arg && not (quantifiesNothing mctx arg))
      args
    && isNone (determinedGoalInstance mctx iface args)

-- A literal is `fromInt` applied to a number, so at any type but a closed one it is an
-- application.
literalGoalIsValue : ModuleCtx -> Obligation -> Bool
literalGoalIsValue mctx o = match o.oPayload
  GPSite _ _ (SKNumReturn predicate _) =>
    let args = predicate.predicateArguments
    allList (quantifiesNothing mctx) args
      || goalIsOpen mctx predicate.predicateInterface args
  _ => True

-- Of the goals a method occurrence records, the one that selects its instance.
methodGoalIsValue : ModuleCtx -> String -> Obligation -> Bool
methodGoalIsValue mctx name o = match o.oPayload
  GPSite _ _ (SKReturn _ occurrence) =>
    methodAtIsValue
      mctx
      name
      occurrence
      (occurrenceParamMonos mctx name occurrence [])
  GPSite _ _ (SKArg _ occurrence omitted) =>
    methodAtIsValue
      mctx
      name
      occurrence
      (occurrenceParamMonos mctx name occurrence omitted)
  GPSite _ _ (SKExactReturn _ request) =>
    methodAtIsValue
      mctx
      name
      request.mrrOccurrence
      (methodReturnArgs mctx.mcGraph request)
  -- A spelling several interfaces declare names no one instance here.
  GPSite _ _ (SKAdmittedReturn _ _ occurrence) =>
    quantifiesNothing mctx occurrence
  _ => False

methodAtIsValue : ModuleCtx -> String -> Mono -> Option (List Mono) -> Bool
methodAtIsValue mctx name occurrence args =
  quantifiesNothing mctx occurrence
    || optionOr False (do
      iface <- methodIfaceHere mctx name
      goal <- args
      Some
        (goalIsOpen mctx iface goal
          || instanceMethodIsValue mctx name iface goal))

instanceMethodIsValue : ModuleCtx -> String -> IfaceRef -> List Mono -> Bool
instanceMethodIsValue mctx name iface goal = optionOr False (do
  row <- matchedInstance mctx iface (map normalize goal)
  clauses <- instanceMethodClauses mctx row (originMethodName mctx name)
  Some (clausesDenoteValue mctx omEmpty (fst clauses) (snd clauses)))

-- The instance whose head a goal matches with every variable of the goal held rigid,
-- or the one a boundary's determination committed the goal to.
matchedInstance : ModuleCtx -> IfaceRef -> List Mono -> Option ImplRow
matchedInstance mctx iface args =
  let rigidIds =
    omFromNames (map intToString (flatMap monoUnboundIds args)) omEmpty
  let candidates = goalCandidates mctx rigidIds args (goalRows mctx iface args)
  match goalReach args candidates
    ReachOne row if rowHeadMatches args row => Some row
    _ => determinedGoalInstance mctx iface args

-- The clauses of the method [name] at the instance [row], with the module they are
-- written in: the instance's own, or the interface default it inherits.
instanceMethodClauses : ModuleCtx ->
  ImplRow ->
  String ->
  Option (String, List (List Pat, Expr))
instanceMethodClauses mctx row name = do
  home <- declaringModule mctx (ieRowOrd row)
  methods <- implRowMethods mctx home row
  match filterList (m => implMethodNameTc m == name) methods
    [] => defaultMethodClauses mctx row name
    own => Some (home.demId, map ((ImplMethod _ pats e) => (pats, e)) own)

declaringModule : ModuleCtx -> Int -> Option DeclEnvModule
declaringModule mctx ord =
  find (m => m.demOrd == ord) mctx.mcGraph.declEnvsRef.value.deModules

-- A module's instance rows are filed in the order it declares them.
implRowMethods : ModuleCtx ->
  DeclEnvModule ->
  ImplRow ->
  Option (List ImplMethod)
implRowMethods mctx home row =
  let rows = ieRowsOwnedBy home.demOrd mctx.mcGraph.declEnvsRef.value.deImpls
  map
    snd
    (find
      (p => sameInstance (ieRowInst (fst p)) (ieRowInst row))
      (zip rows (flatMap implDeclMethods (map bareDecl home.demDecls))))

-- Rows of one module, which the sequence number alone tells apart.
sameInstance : InstRef -> InstRef -> Bool
sameInstance (InstRef _ _ seqA) (InstRef _ _ seqB) = seqA == seqB

implDeclMethods : Decl -> List (List ImplMethod)
implDeclMethods (DImpl { methods, reqs = _, ... }) = [methods]
implDeclMethods _ = []

defaultMethodClauses : ModuleCtx ->
  ImplRow ->
  String ->
  Option (String, List (List Pat, Expr))
defaultMethodClauses mctx row name = do
  let iface = ieRowIface row
  declared <- ceLookupAt
    (regKeyOfTab (ifaceTabKey iface.irOrigin iface.irName))
    (ieRowOrd row)
    mctx.mcGraph.declEnvsRef.value.deIfaces
  home <- declaringModule mctx (ceRowOrd declared)
  clauses <- findMap
    (ifaceDefault iface.irName name)
    (map bareDecl home.demDecls)
  Some (home.demId, map funClausePair clauses)

bareDecl : Decl -> Decl
bareDecl (DAttrib _ d) = bareDecl d
bareDecl d = d

ifaceDefault : String -> String -> Decl -> Option (List FunClause)
ifaceDefault iface name (DInterface { name = n, methods, ... })
  | n == iface = findMap (methodDefault name) methods
ifaceDefault _ _ _ = None

methodDefault : String -> IfaceMethod -> Option (List FunClause)
methodDefault name (IfaceMethod n _ (Some (MethodDefault clauses)) _)
  | n == name = Some clauses
methodDefault _ _ = None

-- Whether a definition read from its declaration in module [mid] denotes a value at any
-- dictionaries: it has parameters, or its right-hand side is a value.  The declaration
-- is not inferred here, so a method or a name the scope does not bind is not decided and
-- answers no, and a literal is read at any type it could have.  [seen] are the names
-- being asked.
clausesDenoteValue : ModuleCtx ->
  OrdMap Unit ->
  String ->
  List (List Pat, Expr) ->
  Bool
clausesDenoteValue mctx seen mid clauses = allList denotes clauses
  where
    denotes ([], rhs) =
      isSyntacticValue (_ => declaredCtorIn mctx mid) rhs
        && allList (declaredRefIsValue mctx seen mid) (valueReferences rhs)
    denotes _ = True

-- `isDeclaredCtorHead` asked of the scope of the module [name] is written in.
declaredCtorIn : ModuleCtx -> String -> String -> Bool
declaredCtorIn mctx mid name =
  name /= "Ref"
    && ctorHeadShaped name
    && any
      (ms => isSome (ms.msNamespace mid NsCtor name))
      mctx.mcGraph.markSetsRef.value

declaredRefIsValue : ModuleCtx -> OrdMap Unit -> String -> Expr -> Bool
declaredRefIsValue mctx seen _ (ERef _ (Global i)) = identIsValue mctx seen i
declaredRefIsValue mctx seen mid (EVar name) =
  let ref = do
    ms <- mctx.mcGraph.markSetsRef.value
    ms.msReference mid name
  match ref
    Some (Global i) => identIsValue mctx seen i
    _ => False
declaredRefIsValue mctx _ _ (ENumLit _ _ _) = literalsHaveClosedTypes mctx
declaredRefIsValue mctx _ _ (EWideLit _ _ _ _) = literalsHaveClosedTypes mctx
declaredRefIsValue _ _ _ _ = False

-- Whether no `Num` instance in the import closure is of a type with a parameter: then a
-- literal, whichever instance reads it, has a type with nothing to quantify.
literalsHaveClosedTypes : ModuleCtx -> Bool
literalsHaveClosedTypes mctx =
  allList
    (row => allList isTypeName (ieRowTys row))
    (goalRows mctx (builtinIfaceRef mctx.mcGraph BNum) [])

isTypeName : Ty -> Bool
isTypeName (TyCon { tyConName = _ }) = True
isTypeName _ = False

-- Whether a use of the declared name [i] is a value at any dictionaries.  A name whose
-- signature writes no context is a variable, whatever its body: it takes no dictionary,
-- and it is as polymorphic as its own check let it be.
identIsValue : ModuleCtx -> OrdMap Unit -> Ident -> Bool
identIsValue _mctx _ (Ident NsCtor _ _) = True
identIsValue mctx seen (i@(Ident NsValue _ name)) =
  let mid = identModule i
  let key = "\{mid}.\{name}"
  let home = do
    ord <- omLookup mid mctx.mcGraph.declEnvsRef.value.deOrdIndex
    declaringModule mctx ord
  match home
    None => mid == "runtime"
    Some m if anyList
      (d => declaresUnconstrained name (bareDecl d))
      m.demDecls => True
    Some m =>
      let clauses = clausesNamed name m.demDecls
      not (omHasKey key seen)
        && isNonEmptyL clauses
        && clausesDenoteValue mctx (omInsert key () seen) m.demId clauses
identIsValue _mctx _ _ = False

-- The clauses [decls] give [name], in declaration order.
clausesNamed : String -> List Decl -> List (List Pat, Expr)
clausesNamed name decls =
  foldFunClauses
    (n pats body rest => if n == name then (pats, body) :: rest else rest)
    []
    decls

declaresUnconstrained : String -> Decl -> Bool
declaresUnconstrained name (DTypeSig _ n ty _) =
  n == name && isEmptyL (sigConstraintsOf ty)
declaresUnconstrained name (DExtern d) = d.edName == name
declaresUnconstrained _ _ = False

-- A use of a constrained name applies it to the dictionaries its goal lists.
dictGoalIsValue : TcEnv -> String -> NameRef -> Obligation -> Bool
dictGoalIsValue env name ref o = match o.oPayload
  GPDictApp app =>
    let mctx = env.teDyn.dcModule
    isEmptyL app.pdaMonos
      || isNonEmptyL app.pdaIfaces
        && allList
          ((iface, args) => goalIsOpen mctx iface args)
          (zip app.pdaIfaces app.pdaArgVecs)
      || quantifiesNothing mctx app.pdaOccurrence
      || calleeIsValue env name ref
  _ => True

calleeIsValue : TcEnv -> String -> NameRef -> Bool
calleeIsValue env name ref
  | isLocalAbsName name = match lookupAssoc name (envAlphaLets env)
    Some (ALet rhs) =>
      isNonexpansive env rhs
        && not (anyList takesEvidence (valueReferences rhs))
    Some AParam => True
    _ => False
  | otherwise = match ref
    Global i => identIsValue env.teDyn.dcModule omEmpty i
    Local _ => False

-- Generalize a value RHS; value-restrict (monomorphize, lowering free vars)
-- otherwise.  monoScheme leaves the mono ungeneralized.
export
genBindingRestricted : DynCtx ->
  Map Int Unit ->
  List AuthResidual ->
  Bool ->
  EffRow ->
  Mono ->
  Scheme
genBindingRestricted dyn declared residual isValue force t
  | isValue = generalizeBindingDeclared dyn declared residual force t
  | otherwise =
    keepOneType dyn force t
    -- a binding that turns out monomorphic after its scope kept residuals
    -- (a local pinned for dictionary forwarding) owes them where it lives
    each
      (r =>
        lowerAuthLevels
          dyn.dcModule
          dyn.dcModule.mcCells.currentLevel.value
          r.arLower
        lowerAuthLevels
          dyn.dcModule
          dyn.dcModule.mcCells.currentLevel.value
          r.arUpper
        wantAuthorityWith dyn.dcModule r.arExact r.arLower r.arUpper)
      residual
    Forall [] [] [] [] force t

-- `genBindingRestricted` for a local binding of its own, [marks] opening its goals.
export
genLocalBinding : DynCtx ->
  GoalMarks ->
  List AuthResidual ->
  Bool ->
  Mono ->
  Scheme
genLocalBinding dyn marks residual isValue t =
  let sch = genBindingRestricted dyn IdMap.empty residual isValue pureRow t
  match quantifyGoalVars dyn.dcModule marks [sch]
    [quantified] => quantified
    _ => sch

-- [schemes], those of a closing group's members, each quantifying beside its type's
-- variables the group's own that its goals since [marks] join to them
-- (DICT-SEMANTICS §4.1 G5), and the rows and authorities of those goals.  A goal poses
-- the parameters a method's type omits at variables of its own (`omittedParamVars`), and
-- a nested call's result can be in no member's type either.  Every use poses such a goal
-- at variables of its own, whose instance the use determines.
--
-- A goal joined to no variable that every member quantifies has no use to determine
-- it and keeps its variables.  So does one with a variable in no member's type that is
-- joined to a variable some member lacks (`quantifyingPartners` has the others), and
-- one an annotation inside the group has yet to judge, since no use may take on
-- what the annotation omits.
export
quantifyGoalVars : ModuleCtx -> GoalMarks -> List Scheme -> List Scheme
quantifyGoalVars mctx marks schemes = match dedupI (flatMap schemeIds schemes)
  [] => schemes
  typedIds =>
    match (wLive mctx mctx.mcCells.implObls marks.gmObls
      ++ wLive mctx mctx.mcCells.obls marks.gmCalls)
      [] => schemes
      goals =>
        let typed = idSetInsertAll typedIds IdMap.empty
        let shared = idSetInsertAll (sharedSchemeIds schemes) IdMap.empty
        let own = match openGoals mctx typed shared goals
          [] => []
          found => mergeAlike mctx (anchoredComponents found)
        schemes
          |> quantifyingPartners (partnerGoals mctx typed shared goals)
          |> map (quantifyingToo own)
          |> quantifyCarriedIndices mctx goals

-- The group's own variables in each of [goals] that has one only some members' types
-- mention, and none that is in no member's type.  A variable of an enclosing binder is a
-- constant to the group.
partnerGoals : ModuleCtx ->
  Map Int Unit ->
  Map Int Unit ->
  List UObligation ->
  List (List Int)
partnerGoals mctx typed shared goals =
  let level = mctx.mcCells.currentLevel.value
  let varsOf o =
    flatMap monoUnboundVarLevels (uOblArgs mctx.mcGraph o)
      |> filterList (v => snd v > level)
      |> map fst
      |> dedupI
  filterList
    (ids =>
      allList (i => IdMap.has i typed) ids
        && anyList (i => not (IdMap.has i shared)) ids)
    (map varsOf goals)

-- Each scheme with the variables its goals join to its own.  A member carries every
-- goal on a variable of its type, so one that also mentions a variable of a partner's
-- type alone is posed by the member's uses, each at a variable of its own.
quantifyingPartners : List (List Int) -> List Scheme -> List Scheme
quantifyingPartners [] schemes = schemes
quantifyingPartners goals schemes =
  let goalsAt = fold fileGoalVars IdMap.empty goals
  let joinedTo i = flatMap identity (optionOr [] (IdMap.get i goalsAt))
  let joined sch =
    let own = schemeIds sch
    let reached = joinedVars joinedTo (idSetInsertAll own IdMap.empty) own
    quantifyingToo (filterList (i => not (containsI i own)) reached) sch
  map joined schemes

fileGoalVars : Map Int (List (List Int)) ->
  List Int ->
  Map Int (List (List Int))
fileGoalVars at ids =
  fold (m i => IdMap.insert i (ids :: optionOr [] (IdMap.get i m)) m) at ids

quantifyingToo : List Int -> Scheme -> Scheme
quantifyingToo own (Forall ids rows auths kept force body) =
  Forall (ids ++ own) rows auths kept force body

-- The type variables every one of [schemes] quantifies.
sharedSchemeIds : List Scheme -> List Int
sharedSchemeIds [] = []
sharedSchemeIds (first :: rest) =
  fold
    (ids sch => match (ids, schemeIds sch)
      ([], _) => []
      (_, own) =>
        let quantified = idSetInsertAll own IdMap.empty
        filterList (i => IdMap.has i quantified) ids)
    (schemeIds first)
    rest

-- A variable of a goal: of a type, of a row or of an authority.
data OpenVar =
  | OpenType (Ref Tyvar)
  | OpenRow (Ref Effvar)
  | OpenAuth (Ref Authvar)

openMono : OpenVar -> Mono
openMono (OpenType c) = TVar c
openMono (OpenRow c) = TEff (EffRow [] (Some c))
openMono (OpenAuth c) = TAuth (AVar c)

-- One number for each variable: types are numbered apart from rows and authorities.
openVarKey : OpenVar -> Int
openVarKey (OpenType c) = 2 * tyvarId c
openVarKey (OpenRow c) = indexVarKey (effvarId c)
openVarKey (OpenAuth c) = indexVarKey (authvarId c)

indexVarKey : Int -> Int
indexVarKey id = 2 * id + 1

-- A goal with variables of its group that no member's type mentions, [ogOpen];
-- whether it also mentions one that every member's type does, and whether one that
-- only some members' types do.
data OpenGoal = OpenGoal {
  ogIface : IfaceRef,
  ogArgs : List Mono,
  ogOpen : List OpenVar,
  ogAnchored : Bool,
  ogPartial : Bool,
}

-- Those of [goals]: [typed] are the variables of the members' types and [shared] the
-- ones all of them mention.  A variable quantified by a local under the group is that
-- local's.
openGoals : ModuleCtx ->
  Map Int Unit ->
  Map Int Unit ->
  List UObligation ->
  List OpenGoal
openGoals mctx typed shared goals =
  let level = mctx.mcCells.currentLevel.value
  let taken = mctx.mcGraph.graphRun.localAbs.lasQuantified.value
  let isOpen c = match !c
    Unbound id owner =>
      owner > level
        && not (IdMap.has id typed)
        && not (omHasKey (intToString id) taken)
    Link _ => False
  let openGoal o =
    let args = uOblArgs mctx.mcGraph o
    let cells = flatMap monoVarCells args
    let isPartial c =
      let id = tyvarId c
      IdMap.has id typed && not (IdMap.has id shared)
    let indices = ownIndices mctx level args
    match (map OpenType (filterList isOpen cells)
      ++ map OpenRow (IdMap.values indices.liRows)
      ++ map OpenAuth (IdMap.values indices.liAuths))
      [] => []
      open => [
        OpenGoal {
          ogIface = o.pred.iface,
          ogArgs = args,
          ogOpen = open,
          ogAnchored = anyList (c => IdMap.has (tyvarId c) shared) cells,
          ogPartial = anyList isPartial cells,
        },
      ]
  match flatMap openGoal goals
    [] => []
    found =>
      let judgedHere =
        idSetInsertAll
          (flatMap
            (h =>
              uOblArgs mctx.mcGraph h.hwGoal
                |> flatMap monoUnboundIds
                |> map (2 * _))
            mctx.mcCells.heldWrittenGoalsRef.value)
          IdMap.empty
      flatMap
        (g =>
          match (filterList
            (c => not (IdMap.has (openVarKey c) judgedHere))
            g.ogOpen)
            [] => []
            open => [{ g | ogOpen = open }])
        found

-- [goals] by their position, and the positions of the goals each open variable is in.
data OpenGoalGraph = OpenGoalGraph {
  ggGoals : Map Int OpenGoal,
  ggAt : Map Int (List Int),
}

-- [goals] in the groups their shared open variables join them into, each in its order
-- in [goals], less the groups that have no anchored goal or have a partial one.
anchoredComponents : List OpenGoal -> List (List OpenGoal)
anchoredComponents goals =
  let placed = indexed goals
  let graph = OpenGoalGraph {
    ggGoals = IdMap.fromList placed,
    ggAt =
      fold
        (at (i, g) =>
          fold
            (m c =>
              let id = openVarKey c
              IdMap.insert id (i :: optionOr [] (IdMap.get id m)) m)
            at
            g.ogOpen)
        IdMap.empty
        placed,
  }
  let componentAt (seen, found) (i, _) =
    if IdMap.has i seen then
      (seen, found)
    else
      let reached = reachedGoals graph IdMap.empty IdMap.empty [i]
      let component =
        filterMap (j => IdMap.get j graph.ggGoals) (IdMap.keys reached)
      (
        idSetInsertAll (IdMap.keys reached) seen,
        if anyList (g => g.ogAnchored) component
          && not (anyList (g => g.ogPartial) component) then
          component :: found
        else
          found,
      )
  reverse (snd (fold componentAt (IdMap.empty, []) placed))

-- The positions reached from [queue], beside [goals], through open variables other
-- than [vars].
reachedGoals : OpenGoalGraph ->
  Map Int Unit ->
  Map Int Unit ->
  List Int ->
  Map Int Unit
reachedGoals _ goals _ [] = goals
reachedGoals graph goals vars (i :: rest)
  | IdMap.has i goals = reachedGoals graph goals vars rest
  | otherwise =
    let ids =
      optionOr
        []
        (IdMap.get i graph.ggGoals |> map (g => map openVarKey g.ogOpen))
    let fresh = filterList (v => not (IdMap.has v vars)) (dedupI ids)
    let next = flatMap (v => optionOr [] (IdMap.get v graph.ggAt)) fresh
    reachedGoals
      graph
      (IdMap.insert i () goals)
      (idSetInsertAll fresh vars)
      (next ++ rest)

-- The open variables of each of [components], those of components that differ only in
-- which open variables they are written with made one.  Nothing outside a component
-- mentions its open variables, so an instance answers two alike the same way at every
-- use, and one dictionary serves both.  Without this a binding would abstract one
-- dictionary for each use it makes of another such binding.
mergeAlike : ModuleCtx -> List (List OpenGoal) -> List Int
mergeAlike mctx components =
  let keep (seen, kept) component =
    let cells = openCellsOf component
    let key = componentKey component cells
    match omLookup key seen
      Some same =>
        each ((a, b) => unify mctx (openMono a) (openMono b)) (zip cells same)
        (seen, kept)
      None => (omInsert key cells seen, cells :: kept)
  let (_, kept) = fold keep (omEmpty, []) components
  flatMap (flatMap (monoUnboundIds << openMono)) (reverse kept)

-- The open variables of [component], in the order its goals mention them.
openCellsOf : List OpenGoal -> List OpenVar
openCellsOf component =
  let add (seen, cells) c =
    if IdMap.has (openVarKey c) seen then
      (seen, cells)
    else
      (IdMap.insert (openVarKey c) () seen, c :: cells)
  reverse (snd (fold add (IdMap.empty, []) (flatMap (g => g.ogOpen) component)))

-- [component]'s goals, each open variable written as its place in [cells].
componentKey : List OpenGoal -> List OpenVar -> String
componentKey component cells =
  let places =
    IdMap.fromList (map ((i, c) => (openVarKey c, i)) (indexed cells))
  let nameAt keyOf id = match IdMap.get (keyOf id) places
    Some i => "o\{intToString i}"
    None => intToString id
  let argKey = oblArgKeyNaming (nameAt (2 * _)) (nameAt indexVarKey)
  joinWith
    ";"
    (map
      (g =>
        "\{lenKey (ifaceWordOf g.ogIface.irOrigin g.ogIface.irName)}\{joinWith "," (map argKey g.ogArgs)}")
      component)

-- Leaves every variable of [t] and [force] to the enclosing scope.  A group does this
-- for each member that is not a value before it generalizes the others: a variable such
-- a member holds has one type, so a sibling that shares it may not quantify it, whatever
-- order the two are written in.
keepOneType : DynCtx -> EffRow -> Mono -> Unit
keepOneType dyn force t =
  lowerToCurrent dyn.dcModule t
  lowerRowLevels dyn.dcModule dyn.dcModule.mcCells.currentLevel.value force

-- Expected-type propagation for an application whose argument is a lambda.
-- Inferring `andThen e (stream => Ok [JArray stream])` naively infers the lambda
-- BODY first with `stream : freshVar`, so a downstream conflicting use inside the
-- body (`JArray stream` wants `Array Json`) pins that variable to the WRONG type before
-- the function's declared param type (`List Json`) is ever reconciled — the later
-- reconciliation then fails at the application with no good site, and the hover
-- side-channel records the wrong parameter type.  Fix (bidirectional "checking"
-- mode, the do-bind/higher-order case): infer `f` first, peel its parameter type,
-- and unify it onto the lambda's parameter BEFORE inferring the body.  Then the
-- body sees `stream : List Json` and the type error localizes to the `JArray`
-- USE, and recordLocalBind captures the right hover type.  Purely additive: the
-- final `unify ft (TFun xt …)` in inferApp imposes the same equality regardless,
-- so the solution is unchanged — we only make it available earlier.
export
exprLoc : Expr -> Option Loc
exprLoc (ELoc l _) = Some l
exprLoc (EDoOrigin l _) = Some l
exprLoc _ = None

-- the tyvar NAME a constraint argument mentions (`Num a` → "a"); None for a non-tyvar
-- argument (a concrete head), which carries no per-call obligation here.
constraintArgVarName : Ty -> Option String
constraintArgVarName (TyVar v) = Some v
constraintArgVarName _ = None

export
checkRecursiveValue : DynCtx -> BindingSummary -> Unit
checkRecursiveValue dyn owned =
  unifyInto dyn True owned.bsRecursiveValue owned.bsValue

-- C3: each type variable named in the
-- annotation asserts polymorphism, so after unification it must still be a
-- DISTINCT, unbound variable.  If one ground to a concrete type, or two
-- annotation variables collapsed to the same variable, the annotation is more
-- polymorphic than the expression — reject.  `sigTvarIds` keeps only the entries
-- that normalize to a TVar, so a grounded var drops out (count shrinks) and a
-- collapse shows as a duplicate id.  EHeadAnnot is exempt (no call to this).
export
checkAnnotTooGeneral : ModuleCtx -> Ty -> List Mono -> Unit
checkAnnotTooGeneral mctx ty resolved =
  let ids = sigTvarIds resolved
  if listLen ids < listLen resolved || hasDupI ids then
    pushTypeError mctx TTypeTooGeneral (annotTooGeneralMsg ty)

-- A `where` block is checked one dependency component at a time, a
-- component's dependencies first, as a module's top level is: a binding that
-- only USES a sibling sees it generalized, rather than sharing its type
-- variables as a member of one recursive group would, so a helper may be used
-- at two types and keeps its own authority residual (#3487).  Members keep
-- their source order inside a component.  A block that repeats a name stays
-- one group: its components are not well defined.
export
letGroupComponents : List LetBind -> List (List LetBind)
letGroupComponents binds =
  let names = map letBindName binds
  let (_, indexed) =
    fold
      ((i, rows) b => (i + 1, omInsert (letBindName b) (i, b) rows))
      (0, omEmpty)
      binds
  if omSize indexed < listLen names then
    [binds]
  else
    let grouped =
      omMapValues
        ((_, LetBind _ clauses _ _) => map funClausePair clauses)
        indexed
    map
      (component =>
        let rows =
          flatMap
            (n => match omLookup n indexed
              Some row => [row]
              None => [])
            component
        map snd (sortBy (a b => compare (fst a) (fst b)) rows))
      (tarjanSCCs names (depGraphMap names grouped))

-- A recursive binding must be a syntactic lambda, locations aside.
export
isSyntacticLambda : Expr -> Bool
isSyntacticLambda e = match stripLocE e
  ELam _ _ => True
  _ => False

-- D2 fix: check all top-level DLetGroup declarations for non-function recursive
-- bindings.  A binding is illegal
-- when ALL its clauses have zero params AND none is a syntactic lambda.
-- Pushes the error into typeErrors for each violating member.
export
checkLetRecDecls : ModuleCtx -> List Decl -> Unit
checkLetRecDecls _mctx [] = ()
checkLetRecDecls mctx ((DLetGroup _ binds) :: rest) =
  checkLetBinds mctx binds
  checkLetRecDecls mctx rest
checkLetRecDecls mctx (_ :: rest) = checkLetRecDecls mctx rest

checkLetBinds : ModuleCtx -> List LetBind -> Unit
checkLetBinds _mctx [] = ()
checkLetBinds mctx ((LetBind name clauses _ _) :: rest) =
  checkLetBind mctx name clauses
  checkLetBinds mctx rest

checkLetBind : ModuleCtx -> String -> List FunClause -> Unit
checkLetBind mctx name clauses
  | allList clauseIsNonFunction clauses =
    pushTypeError
      (mctxAtIfSome (clausesSpanLoc clauses) mctx)
      TNonrecValueLet
      (letRecNonFunctionMsg name)
  | otherwise = ()

clauseIsNonFunction : FunClause -> Bool
clauseIsNonFunction (FunClause [] rhs) = not (isSyntacticLambda rhs)
clauseIsNonFunction (FunClause _ _) = False

-- blockRecLet/inferRecLet already have the bound name's (possibly-curried) RHS
-- expr in hand: `curryLam pats e1` for a function-form clause is always an
-- ELam, so this only ever flags the genuinely zero-param, non-lambda case —
-- identical discrimination to clauseIsNonFunction, just on the curried form.
-- Both call sites are ELet, produced ONLY from a singleton binding (a plain
-- `let f a… = e1 [in e2]` or an explicit `let rec` — "with" mutual-grouping was
-- removed), so — unlike ELetGroup below — there is no risk of an innocent
-- bystander binding riding along; mirroring the top-level "not a syntactic
-- lambda ⇒ reject" rule verbatim is safe here. Unlike the top-level call site
-- (which has no expression in hand to locate against), this DOES have the RHS
-- expr and passes it to pushTypeErrorAt via exprLoc (ERROR-QUALITY.md) — but
-- that is a BEST-EFFORT location, not a guaranteed one: exprLoc only recognizes
-- an ELoc/EDoOrigin wrapper, and not every Expr shape the parser produces is
-- wrapped in one (e.g. a bare `EBinOp` RHS like `let rec x = x + 1` has no
-- ELoc, so exprLoc returns None and the diagnostic falls back to the zero
-- range — same as the top-level guard's own unlocated call). A wrapped RHS
-- (the common case — most expressions ARE ELoc-wrapped) gets a real range.
export
checkRecBindNonFunction : ModuleCtx -> String -> Expr -> Unit
checkRecBindNonFunction mctx name e
  | isSyntacticLambda e = ()
  | otherwise =
    pushTypeErrorAt mctx TNonrecValueLet (exprLoc e) (letRecNonFunctionMsg name)

-- A `where` group's values obey the rule top-level values do (language-design I3, read by
-- `localCycles`): a value may not evaluate itself, directly or through a sibling function
-- it calls, while it is computed, and may mention itself where that is read only when
-- called.  Unlike a `let rec`, a group holds values that are not lambdas.
export
checkLetGroupCycles : ModuleCtx -> List LetBind -> Unit
checkLetGroupCycles mctx binds
  | not (anyList letBindIsValue binds) = ()
  | otherwise = match localCycles binds
    [] => ()
    violations =>
      let locs = omFromPairs (map letBindLoc binds) omEmpty
      each (reportLocalCycle mctx locs) violations

letBindIsValue : LetBind -> Bool
letBindIsValue (LetBind _ clauses _ _) = allList clauseIsNonFunction clauses

letBindLoc : LetBind -> (String, Option Loc)
letBindLoc (LetBind name clauses _ _) = (name, clausesSpanLoc clauses)

-- A local value has no purity violation: its effects are its enclosing body's.
reportLocalCycle : ModuleCtx -> OrdMap (Option Loc) -> InitViolation -> Unit
reportLocalCycle mctx locs (CyclicValue name path _) =
  pushTypeErrorAt
    mctx
    TNonrecValueLet
    (optionOr None (omLookup name locs))
    (localCyclicValueMsg name path)
reportLocalCycle _ _ (ImpureValue _ _ _) = ()

-- The span of the first clause's right-hand side, unwrapped nodes included.
clausesSpanLoc : List FunClause -> Option Loc
clausesSpanLoc [] = None
clausesSpanLoc ((FunClause _ rhs) :: _) = exprSpanLoc rhs

export
groupNames : List (String, (List Pat, Expr)) -> OrdMap Unit -> List String
groupNames [] _ = []
groupNames ((n, _) :: rest) seen = match omLookup n seen
  Some _ => groupNames rest seen
  None => n :: groupNames rest (omInsert n () seen)

-- Whether a where/let group member generalizes, and its type.
export
letBindGeneralizes : TcEnv ->
  (LetBind, (String, BindingSummary)) ->
  (Bool, Mono)
letBindGeneralizes env (LetBind _ clauses _ _, (_, summary)) =
  (clausesAreValue env clauses, summary.bsValue)

export
generalizeGroup : TcEnv ->
  GoalMarks ->
  Map Int (List AuthResidual) ->
  List EffRow ->
  List (LetBind, (String, Scheme)) ->
  TcEnv
generalizeGroup env marks residuals evaluated members =
  let judged = map (judgeLetBind env marks) (zip evaluated members)
  each
    ((_, mono, isVal) => if not isVal then keepOneType env.teDyn pureRow mono)
    judged
  -- A member that keeps one type has no use of its own, so what it held apart from
  -- the others is judged again.
  if anyList ((_, _, isVal) => not isVal) judged then
    let mctx = env.teDyn.dcModule
    handOffPartialVars
      mctx
      (mctx.mcCells.currentLevel.value + 1)
      (map ((_, mono, _) => mono) judged)
      (wLive mctx mctx.mcCells.implObls marks.gmObls
        ++ wLive mctx mctx.mcCells.obls marks.gmCalls)
  let schemes =
    mapWithIndex
      (index (_, mono, isVal) =>
        genBindingRestricted
          env.teDyn
          IdMap.empty
          (residualsOf index residuals)
          isVal
          pureRow
          mono)
      judged
  fold
    (acc (bind, sch) => bindGeneralized acc bind sch)
    env
    (zip (map fst members) (quantifyGoalVars env.teDyn.dcModule marks schemes))

-- A where/let group member with its type and whether it is a value.
judgeLetBind : TcEnv ->
  GoalMarks ->
  (EffRow, (LetBind, (String, Scheme))) ->
  (LetBind, Mono, Bool)
judgeLetBind env marks (evaluated, (bind@(LetBind name clauses _ bid), (_, sch))) =
  let mono = schemeMono sch
  (
    bind,
    mono,
    localIsValue env marks name bid mono [evaluated] (zeroParamBodies clauses),
  )

-- WS-2: α scope-seed — single-clause zero-param bindings only (mirror α's
-- alphaCollectBinds rule); a multi-clause / parameterized binding is not a
-- known prefix.
bindGeneralized : TcEnv -> LetBind -> Scheme -> TcEnv
bindGeneralized env (LetBind name clauses _ _) sch =
  let bound = extendLocalVar env name sch
  match clauses
    [FunClause [] rhs] => seedAlphaLets bound name rhs
    _ => bound

-- The right-hand sides a binding evaluates where it is bound: those of its clauses
-- without parameters.
zeroParamBodies : List FunClause -> List Expr
zeroParamBodies clauses = memberBodies (map funClausePair clauses)

memberBodies : List (List Pat, Expr) -> List Expr
memberBodies clauses =
  flatMap (c => if isEmptyL (fst c) then [snd c] else []) clauses

-- A where-clause binding is a value (generalizable) iff every clause has params
-- (it's a function) or its zero-arg RHS is non-expansive.
clausesAreValue : TcEnv -> List FunClause -> Bool
clausesAreValue env clauses = allList (clauseIsValue env) clauses

clauseIsValue : TcEnv -> FunClause -> Bool
clauseIsValue env (FunClause [] rhs) = isNonexpansive env rhs
clauseIsValue _env (FunClause _ _) = True

-- How a walk goes from a goal to its prerequisites: the variables the boundary holds
-- rigid, those that are live, whether it also follows an instance the goal does not
-- select as it stands, and how it enters a prerequisite.
data RequireWalk = RequireWalk {
  rwRigid : OrdMap Unit,
  rwLive : OrdMap Unit,
  rwUnselected : Bool,
  rwEnter : ReqWalk -> UObligation -> List (UObligation, ReqWalk),
}

-- [o]'s prerequisites under the one instance its goal reaches, each entered on [o]'s
-- walk.
requireGoalsBelow : ModuleCtx ->
  RequireWalk ->
  (UObligation, ReqWalk) ->
  List (UObligation, ReqWalk)
requireGoalsBelow mctx (RequireWalk { rwRigid = rigidIds, rwLive = liveIds, rwUnselected, rwEnter }) (o, walk) =
  let args = map normalize (uOblArgs mctx.mcGraph o)
  let iface = o.pred.iface
  let parentIds = flatMap monoUnboundIds args
  if isEmptyL args
    || monoVectorClosed args
    || goalVarsAllHeld rigidIds args
    || goalGivenAt mctx.mcGraph iface args o.uoScope
    || anyList (i => omHasKey (intToString i) liveIds) parentIds
      && not (undeterminedGoalExempt mctx iface args o.uoScope) then
    []
  else
    let rows = goalRows mctx iface args
    let reach =
      if goalIsProjection args rows then
        ReachMany
      else
        goalReach args (goalCandidates mctx rigidIds args rows)
    match reach
      ReachOne row =>
        let goalsOf =
          ids subst reqs =>
            flatMap
              (req =>
                flatMap
                  (rwEnter walk)
                  (requireGoalAt o ids (reqToObligation mctx subst req)))
              reqs
        let selected = match selectedRowReqMatch mctx args row
          None => openRowReqMatch mctx args row
          found => found
        match selected
          Some (subst, reqs) => goalsOf parentIds subst reqs
          None if not rwUnselected => []
          None => match unifiedRowReqs mctx rigidIds args row
            Some (subst, fresh, reqs) => goalsOf (parentIds ++ fresh) subst reqs
            None => []
      _ => []

-- The prerequisites of [row] under the unifier of its heads with [args] (every
-- variable in [rigidIds] held rigid), for a goal the row's head determines without
-- matching it as it stands (`B ?a` under `impl B (List b)`).  The unifier is not
-- committed, so the head variable it introduces (`?b` in `?a := List ?b`) stands
-- for a part of the goal's variable only while nothing outside the boundary can
-- still bind that variable: every goal variable it binds must be the boundary's.
-- One a scheme quantifies makes the goal the caller's, and the caller walks it on
-- its own variables.  The substitution keeps the goal's own variables where the
-- unifier held them rigid, and the variables it introduces are returned beside it.
unifiedRowReqs : ModuleCtx ->
  OrdMap Unit ->
  List Mono ->
  ImplRow ->
  Option (List (String, Mono), List Int, List Require)
unifiedRowReqs mctx rigidIds args (row@(ImplRow _ _ _ _ reqs _ _)) =
  let (tvs, heads) = freshRowHeadsTvs mctx row
  let goalIds = flatMap monoUnboundIds args
  do
    scratch <- headsUnifier mctx.mcGraph rigidIds args heads
    if allList
      (b =>
        not (containsI (fst b) goalIds)
          || boundaryOwnsOpen mctx rigidIds (fst b))
      !scratch then
      let sigCells = sigCellsOf rigidIds (flatMap monoVarCells args)
      let bound =
        map
          (nv => (fst nv, unrigidSig sigCells (cohApply scratch (snd nv))))
          tvs
      Some (bound, flatMap (nv => monoUnboundIds (snd nv)) bound, reqs)
    else
      None

-- A prerequisite as a goal at [o]'s site.  One that mentions a variable the
-- instance's head does not fix is left to the module's obligation check.
requireGoalAt : UObligation ->
  List Int ->
  (IfaceRef, List Mono) ->
  List UObligation
requireGoalAt o parentIds (iface, args)
  | not (allList (i => containsI i parentIds) (flatMap monoUnboundIds args)) =
    []
  | otherwise = [
    UObligation {
      pred = Predicate { iface = iface, args = args },
      originId = o.originId,
      prov = o.prov,
      loc = o.loc,
      uoScope = o.uoScope,
      oblProj = OpProjected,
    },
  ]

-- What a call of a promoted member from inside its own group owes: the callee's
-- inferred predicates, which are the group's as they stand, posed where the call is
-- made.  A caller's own inference collected them already when it is unsigned; a signed
-- caller has to give them from its signature.
export
groupCallGoals : ModuleCtx ->
  (String -> Option Loc) ->
  Obligation ->
  List UObligation
groupCallGoals mctx spanOf o =
  flatMap
    ((RecDictApp _ callee encl _ scope _) =>
      map
        (slot => UObligation {
          pred = Predicate {
            iface = slot.psIface,
            args = predicateSlotKnownArgs slot.psArgs,
          },
          originId = 0,
          prov = PCallSlot,
          loc = spanOf encl,
          uoScope = scope,
          oblProj = OpProjected,
        })
        (optionOr
          []
          (lookupPredicateSlots
            callee
            mctx.mcCells.funPredicateSlotsIdxRef.value)))
    (recDictAppEntry o)

-- The prerequisites of the instances [obls]' goals select, as goals of the same
-- boundary at their parents' sites (DICT-SEMANTICS §3).  An instance answers a goal
-- only once its `requires` is answered too, so a prerequisite left open is judged
-- like a goal the boundary posed itself.  A goal a given
-- answers whole selects no instance; a goal every variable of which is held rigid
-- leaves its prerequisites to the enclosing scope; a closed goal's are closed, and
-- the obligation gate's.  A goal whose verdict waits for quiescence, on a variable
-- of [liveIds], is walked there with it (`judgeQuiescentGoals`), after a later
-- group could ground that variable.  Each prerequisite continues its parent's walk
-- under the shared `requires` measure (`reqWalkEnter`), which bounds a chain that does
-- not shrink; a repeated or out-of-fuel prerequisite is reported at its site.
-- The goals come level by level, in the order the walk reaches them.  A goal one
-- seed's walk reaches again, at the same fuel, is the same goal with the same
-- prerequisites, so it is kept and followed once (`wmFollowed`).  Each seed's walk
-- goes down one branch before the next, so a context that keeps growing its goal
-- ends the walk (`wmStopped`) at the foot of the first one.
export
nestedRequireGoals : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  List UObligation ->
  List UObligation
nestedRequireGoals mctx rigidIds liveIds obls =
  map
    fst
    (goalsBelow
      mctx
      RequireWalk {
        rwRigid = rigidIds,
        rwLive = liveIds,
        rwUnselected = True,
        rwEnter = prerequisiteOnWalk mctx,
      }
      obls)

-- The goals [how] reaches from each of [obls], with the walk each ends.
goalsBelow : ModuleCtx ->
  RequireWalk ->
  List UObligation ->
  List (UObligation, ReqWalk)
goalsBelow mctx how obls = flatMap identity (foldRight mergeLevels [] (map levelsBelowSeed obls))
  where
    levelsBelowSeed o =
      let walk = reqWalkSeed o.pred.iface (uOblGoalArgs mctx.mcGraph o)
      levelsBelow (o, walk)
    levelsBelow goal =
      foldRight
        mergeLevels
        []
        (map levelsFrom (followRequireGoal mctx how goal))
    levelsFrom (o, walk)
      | walkGoalFollowed walk o.pred.iface (uOblGoalArgs mctx.mcGraph o) = []
      | otherwise = [(o, walk)] :: levelsBelow (o, walk)

-- Determination at a boundary's close (DICT-SEMANTICS §3): the goals [obls] it posed, and
-- once they rest, the open prerequisites of the instances they select as they stand.  A
-- prerequisite that takes its one instance can make a posed goal's unique, so the
-- posed goals are swept again.
--
-- Each round but the last gives a variable of some goal a type, and no round follows a
-- chain that grows without end (`requiresEnd`), so the rounds end.
--
-- [quantified] are the types of the members the boundary may generalize.  A prerequisite
-- on a variable of one is a predicate of its scheme, which each use answers, so it binds
-- none, except one no use can answer for (`uncarriedVars`): the group owns that.
export
determineGoals : ModuleCtx ->
  OrdMap Unit ->
  List Mono ->
  List UObligation ->
  Unit
determineGoals mctx unownedIds quantified obls =
  sweep ()
  equateGoalIndices (dynFor mctx) obls
  where
    sweep () =
      determineByUniqueInstance mctx unownedIds obls
      let owner = mctx.mcCells.currentLevel.value + 1
      let uncarried = uncarriedVars mctx owner quantified obls
      let typedIds =
        filterList
          (i => not (IdMap.has i uncarried))
          (flatMap monoUnboundIds quantified)
      let rigidIds = omFromNames (map intToString typedIds) unownedIds
      match openPrerequisites mctx rigidIds obls
        [] => ()
        below =>
          let window = goalWindowOf mctx.mcGraph (obls ++ below)
          let ends = requiresEnd mctx rigidIds
          if determineBelow mctx rigidIds [window] ends below then sweep ()

-- Determines each of the prerequisites [goals], and those below one that took its
-- instance's shape; True when some goal did.  [windows] hold the goals beside them, and
-- [ends] is whether the prerequisites below a goal come to an end: where they do, so do
-- those below each of them.
determineBelow : ModuleCtx ->
  OrdMap Unit ->
  List GoalWindow ->
  (UObligation -> Bool) ->
  List UObligation ->
  Bool
determineBelow mctx rigidIds outer endsBelow = level outer endsBelow False
  where
    level _ _ changed [] = changed
    level windows ends changed (o :: rest) =
      let now = determinePrerequisite mctx rigidIds windows (_ => ends o) o
      if now then descend windows (openPrerequisites mctx rigidIds [o])
      level windows ends (now || changed) rest
    descend _ [] = ()
    descend windows below =
      let window = goalWindowOf mctx.mcGraph below
      let _ = level (window :: windows) (_ => True) False below
      ()

-- The prerequisites with a variable the boundary may bind, below the instances the
-- goals [obls] select as they stand.  One that repeats on its walk, or runs it out of
-- fuel, is `nestedRequireGoals`'s to report.
openPrerequisites : ModuleCtx ->
  OrdMap Unit ->
  List UObligation ->
  List UObligation
openPrerequisites mctx rigidIds obls =
  let argsOf o = uOblGoalArgs mctx.mcGraph o
  let isOpen o =
    let args = argsOf o
    not (monoVectorClosed args)
      && not (goalVarsAllHeld rigidIds args)
      && not (posedByLocalUses mctx.mcGraph (flatMap monoUnboundIds args))
  match filterList isOpen obls
    [] => []
    open =>
      goalsBelow
          mctx
          RequireWalk {
            rwRigid = rigidIds,
            rwLive = omEmpty,
            rwUnselected = False,
            rwEnter =
              walk g => match reqWalkEnter walk g.pred.iface (argsOf g)
                ReqOn next => [(g, next)]
                _ => [],
          }
          open
        |> map fst
        |> filterList isOpen

-- Whether the prerequisites below [o], each taken from its one instance, come to an end.
requiresEnd : ModuleCtx -> OrdMap Unit -> UObligation -> Bool
requiresEnd mctx rigidIds o =
  let cut = Ref False
  let enter walk g =
    match reqWalkEnter walk g.pred.iface (uOblGoalArgs mctx.mcGraph g)
      ReqOn next => [(g, next)]
      _ =>
        cut := True
        []
  let _ =
    goalsBelow
      mctx
      RequireWalk {
        rwRigid = rigidIds,
        rwLive = omEmpty,
        rwUnselected = True,
        rwEnter = enter,
      }
      [o]
  not !cut

-- The goals of two subtrees, level with level, the left subtree's first.
mergeLevels : List (List a) -> List (List a) -> List (List a)
mergeLevels [] ys = ys
mergeLevels xs [] = xs
mergeLevels (x :: xs) (y :: ys) = x ++ y :: mergeLevels xs ys

-- [o]'s prerequisites, a repeated or out-of-fuel one reported at its site; [o] is
-- recorded as followed when selecting them minted none of their variables
-- (`solvedReusably`).
followRequireGoal : ModuleCtx ->
  RequireWalk ->
  (UObligation, ReqWalk) ->
  List (UObligation, ReqWalk)
followRequireGoal mctx how (o, walk) =
  let (reusable, below) =
    solvedReusably
      mctx
      (goals => flatMap (g => uOblArgs mctx.mcGraph (fst g)) goals)
      (_ => requireGoalsBelow mctx how (o, walk))
  if reusable then
    noteWalkGoalFollowed walk o.pred.iface (uOblGoalArgs mctx.mcGraph o)
  below

uOblGoalArgs : GraphCtx -> UObligation -> List Mono
uOblGoalArgs gctx o = map normalize (uOblArgs gctx o)

-- every variable reference in an expr, bound ones included (an over-approximation
-- of its free references); the dependency graph uses `freeEVars` instead
export
allEVars : Expr -> List String
allEVars (EVar x) = [x]
allEVars (ERef x _) = [x]
allEVars (EMethodAt n _ _) = [n]
allEVars (EDictAt n _ _) = [n]
allEVars (ELit _) = []
allEVars (EApp f x) = allEVars f ++ allEVars x
allEVars (ELam _ b) = allEVars b
allEVars (ELet _ _ _ e1 e2) = allEVars e1 ++ allEVars e2
allEVars (ELetGroup binds body) = flatMap letBindEVars binds ++ allEVars body
allEVars (EMatch e arms) = allEVars e ++ flatMap armEVars arms
allEVars (EIf c t e) = allEVars c ++ allEVars t ++ allEVars e
allEVars (EBinOp _ l r _) = allEVars l ++ allEVars r
allEVars (EUnOp _ e _) = allEVars e
allEVars (EInfix op l r) = op :: allEVars l ++ allEVars r
allEVars (EFieldAccess e _ _) = allEVars e
allEVars (ETuple es) = flatMap allEVars es
allEVars (EListLit es) = flatMap allEVars es
allEVars (EArrayLit es) = flatMap allEVars es
allEVars (ERangeList a b _) = allEVars a ++ allEVars b
allEVars (ERangeArray a b _) = allEVars a ++ allEVars b
allEVars (ESlice e a b _) = allEVars e ++ allEVars a ++ allEVars b
allEVars (EIndex e i) = allEVars e ++ allEVars i
allEVars (EAnnot e _) = allEVars e
allEVars (EBlock stmts) = flatMap doStmtEVars stmts
allEVars (ERecordCreate _ _ fs) = flatMap fieldAssignEVars fs
allEVars (ERecordUpdate e fs _) = allEVars e ++ flatMap fieldAssignEVars fs
allEVars (EVariantUpdate _ _ e fs) = allEVars e ++ flatMap fieldAssignEVars fs
allEVars (ELoc _ e) = allEVars e
allEVars (EDoOrigin _ e) = allEVars e
allEVars (EHeadAnnot e _) = allEVars e
allEVars (EAsPat _ e) = allEVars e
allEVars (EOrPat es) = flatMap allEVars es
allEVars (EMapLit _ kvs) = flatMap kvEVars kvs
allEVars (ESetLit _ es) = flatMap allEVars es
allEVars (EDo _ stmts) = flatMap doStmtEVars stmts
allEVars (EStringInterp parts) = flatMap interpEVars parts
allEVars (EGuards arms) = flatMap guardArmEVars arms
allEVars (ESection s) = sectionEVars s
-- The arms above mirror `rewriteArgScoped`'s traversal (children only, binders
-- ignored).  What is left for the catch-all, derived against `Expr`'s full
-- constructor set, is exactly four
-- constructors that carry no sub-`Expr` reachable here:
--   ENumLit, EDictApp  — leaves;
--   EMethodRef         — no production verb mints one (see `declRefNames` below);
--   EVarAt             — minted by `annotateProgram`, which runs after typecheck.
-- A new reference-bearing constructor therefore needs an arm above: falling to the
-- catch-all silently drops a dependency edge rather than erroring.
allEVars (EMethodRef _ | EDictApp _ | EVarAt _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  []

kvEVars : (Expr, Expr) -> List String
kvEVars (k, v) = allEVars k ++ allEVars v

interpEVars : InterpPart -> List String
interpEVars (InterpStr _) = []
interpEVars (InterpExpr e) = allEVars e

guardArmEVars : GuardArm -> List String
guardArmEVars (GuardArm guards body) =
  flatMap guardEVars guards ++ allEVars body

sectionEVars : Section -> List String
sectionEVars (SecBare op _) = [op]
sectionEVars (SecRight op e _) = op :: allEVars e
sectionEVars (SecLeft e op _) = op :: allEVars e

letBindEVars : LetBind -> List String
letBindEVars (LetBind _ clauses _ _) = flatMap funClauseEVars clauses

funClauseEVars : FunClause -> List String
funClauseEVars (FunClause _ body) = allEVars body

armEVars : Arm -> List String
armEVars (Arm _ guards body) = flatMap guardEVars guards ++ allEVars body

guardEVars : Guard -> List String
guardEVars (GBool e) = allEVars e
guardEVars (GBind _ e) = allEVars e

doStmtEVars : DoStmt -> List String
doStmtEVars (DoExpr e) = allEVars e
doStmtEVars (DoLet _ _ _ e _) = allEVars e
doStmtEVars (DoBind _ e) = allEVars e
doStmtEVars (DoAssign _ e) = allEVars e

fieldAssignEVars : FieldAssign -> List String
fieldAssignEVars (FieldAssign _ e) = allEVars e

-- The names `e` reads that are not bound by a binder inside `e` or in `bound`,
-- ahead of [acc], so a long operator chain costs one cons a name:
-- `allEVars` with the binders subtracted, for the dependency graph (`clauseRefs`).
-- Scoping follows resolve's `stampExpr`, the walk that decides which binding an
-- occurrence names: a lambda's and a clause's params, a let's pattern (in its own
-- right-hand side too when recursive), a let group's names, an arm's pattern and
-- its `<-` guards, and a statement's pattern for the statements after it.  An
-- `ERef` is read by its name: a local letrec's bodies are stamped before they
-- are grouped, so its binder's `Local` ref names no group.
-- A recursive non-`PVar` `ELet` binds the pattern in its own right-hand side here,
-- wider than `stampExpr`; the worst case is a group split that could have stayed
-- merged.
freeEVars : OrdMap Unit -> Expr -> List String -> List String
freeEVars bound (EVar x) acc = freeName bound x acc
freeEVars bound (ERef x _) acc = freeName bound x acc
freeEVars _ (EMethodAt n _ _) acc = n :: acc
freeEVars _ (EDictAt n _ _) acc = n :: acc
freeEVars bound (EApp f x) acc = freeEVars bound f (freeEVars bound x acc)
freeEVars bound (ELam ps b) acc =
  freeEVars (namesToSet (patVarsListTc ps) bound) b acc
freeEVars bound (ELet _ r p e1 e2) acc =
  let after = namesToSet (patVarsTc p) bound
  freeEVars (if r then after else bound) e1 (freeEVars after e2 acc)
freeEVars bound (ELetGroup binds body) acc =
  let inner = namesToSet (map letBindName binds) bound
  freeEach (freeLetBindEVars inner) binds (freeEVars inner body acc)
freeEVars bound (EMatch e arms) acc =
  freeEVars bound e (freeEach (freeArmEVars bound) arms acc)
freeEVars bound (EIf c t e) acc =
  freeEVars bound c (freeEVars bound t (freeEVars bound e acc))
freeEVars bound (EBinOp _ l r _) acc = freeEVars bound l (freeEVars bound r acc)
freeEVars bound (EUnOp _ e _) acc = freeEVars bound e acc
freeEVars bound (EInfix op l r) acc =
  freeName bound op (freeEVars bound l (freeEVars bound r acc))
freeEVars bound (EFieldAccess e _ _) acc = freeEVars bound e acc
freeEVars bound (ETuple es) acc = freeEach (freeEVars bound) es acc
freeEVars bound (EListLit es) acc = freeEach (freeEVars bound) es acc
freeEVars bound (EArrayLit es) acc = freeEach (freeEVars bound) es acc
freeEVars bound (ERangeList a b _) acc =
  freeEVars bound a (freeEVars bound b acc)
freeEVars bound (ERangeArray a b _) acc =
  freeEVars bound a (freeEVars bound b acc)
freeEVars bound (ESlice e a b _) acc =
  freeEVars bound e (freeEVars bound a (freeEVars bound b acc))
freeEVars bound (EIndex e i) acc = freeEVars bound e (freeEVars bound i acc)
freeEVars bound (EAnnot e _) acc = freeEVars bound e acc
freeEVars bound (EBlock stmts) acc = freeStmtsEVars bound stmts acc
freeEVars bound (ERecordCreate _ _ fs) acc =
  freeEach (freeFieldEVars bound) fs acc
freeEVars bound (ERecordUpdate e fs _) acc =
  freeEVars bound e (freeEach (freeFieldEVars bound) fs acc)
freeEVars bound (EVariantUpdate _ _ e fs) acc =
  freeEVars bound e (freeEach (freeFieldEVars bound) fs acc)
freeEVars bound (ELoc _ e) acc = freeEVars bound e acc
freeEVars bound (EDoOrigin _ e) acc = freeEVars bound e acc
freeEVars bound (EHeadAnnot e _) acc = freeEVars bound e acc
freeEVars bound (EAsPat _ e) acc = freeEVars bound e acc
freeEVars bound (EOrPat es) acc = freeEach (freeEVars bound) es acc
freeEVars bound (EMapLit _ kvs) acc = freeEach (freeKvEVars bound) kvs acc
freeEVars bound (ESetLit _ es) acc = freeEach (freeEVars bound) es acc
freeEVars bound (EDo _ stmts) acc = freeStmtsEVars bound stmts acc
freeEVars bound (EStringInterp parts) acc =
  freeEach (freeInterpEVars bound) parts acc
freeEVars bound (EGuards arms) acc = freeEach (freeGuardArmEVars bound) arms acc
freeEVars bound (ESection (SecBare op _)) acc = freeName bound op acc
freeEVars bound (ESection (SecRight op e _)) acc =
  freeName bound op (freeEVars bound e acc)
freeEVars bound (ESection (SecLeft e op _)) acc =
  freeName bound op (freeEVars bound e acc)
-- Leaves.  `EMethodRef` and `EVarAt` never reach the dependency graph (see
-- `allEVars`'s catch-all), and are not counted there either.
freeEVars _ (ELit _) acc = acc
freeEVars _ (ENumLit _ _ _) acc = acc
freeEVars _ (EWideLit _ _ _ _) acc = acc
freeEVars _ (EDictApp _) acc = acc
freeEVars _ (EMethodRef _) acc = acc
freeEVars _ (EVarAt _ _) acc = acc

-- The names [walk] adds for each of [xs], in order, ahead of [acc].
freeEach : (a -> List String -> List String) ->
  List a ->
  List String ->
  List String
freeEach walk xs acc = foldRight walk acc xs

freeKvEVars : OrdMap Unit -> (Expr, Expr) -> List String -> List String
freeKvEVars bound (k, v) acc = freeEVars bound k (freeEVars bound v acc)

freeName : OrdMap Unit -> String -> List String -> List String
freeName bound x acc = if omHasKey x bound then acc else x :: acc

freeInterpEVars : OrdMap Unit -> InterpPart -> List String -> List String
freeInterpEVars _ (InterpStr _) acc = acc
freeInterpEVars bound (InterpExpr e) acc = freeEVars bound e acc

freeFieldEVars : OrdMap Unit -> FieldAssign -> List String -> List String
freeFieldEVars bound (FieldAssign _ e) acc = freeEVars bound e acc

freeLetBindEVars : OrdMap Unit -> LetBind -> List String -> List String
freeLetBindEVars bound (LetBind _ clauses _ _) acc =
  freeEach (c => clauseRefsUnder bound (funClausePair c)) clauses acc

clauseRefsUnder : OrdMap Unit -> (List Pat, Expr) -> List String -> List String
clauseRefsUnder bound (ps, body) acc =
  freeEVars (namesToSet (patVarsListTc ps) bound) body acc

freeArmEVars : OrdMap Unit -> Arm -> List String -> List String
freeArmEVars bound (Arm p guards body) acc =
  freeGuardsEVars (namesToSet (patVarsTc p) bound) guards body acc

freeGuardArmEVars : OrdMap Unit -> GuardArm -> List String -> List String
freeGuardArmEVars bound (GuardArm guards body) acc =
  freeGuardsEVars bound guards body acc

-- guards left to right, a `p <- e` guard binding `p` for the guards after it and
-- for the body
freeGuardsEVars : OrdMap Unit ->
  List Guard ->
  Expr ->
  List String ->
  List String
freeGuardsEVars bound0 guards0 body acc = go bound0 guards0
  where
    go bound [] = freeEVars bound body acc
    go bound ((GBool e) :: rest) = freeEVars bound e (go bound rest)
    go bound ((GBind p e) :: rest) =
      freeEVars bound e (go (namesToSet (patVarsTc p) bound) rest)

freeStmtsEVars : OrdMap Unit -> List DoStmt -> List String -> List String
freeStmtsEVars _ [] acc = acc
freeStmtsEVars bound ((DoExpr e) :: rest) acc =
  freeEVars bound e (freeStmtsEVars bound rest acc)
freeStmtsEVars bound ((DoLet _ r p e _) :: rest) acc =
  let after = namesToSet (patVarsTc p) bound
  freeEVars (if r then after else bound) e (freeStmtsEVars after rest acc)
freeStmtsEVars bound ((DoBind p e) :: rest) acc =
  freeEVars bound e (freeStmtsEVars (namesToSet (patVarsTc p) bound) rest acc)
freeStmtsEVars bound ((DoAssign x e) :: rest) acc =
  freeEVars bound e (freeStmtsEVars (namesToSet [x] bound) rest acc)

export
depGraphMap : List String ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List String)
depGraphMap names grouped =
  buildAdj names (namesToSet names omEmpty) grouped omEmpty

-- defs grouped by name ONCE (name -> its clauses, in defs order), so `depsOf`
-- does an O(log n) lookup instead of re-scanning all defs per name (was
-- O(names·defs)). Built by prepend (O(1)); `clausesOf` reverses on read to
-- restore defs order — so the per-name clause list is identical to the old
-- `clausesFor name defs`, keeping dep lists / SCC order / output byte-identical.
export
groupClauses : List (String, (List Pat, Expr)) -> OrdMap (List (List Pat, Expr))
groupClauses defs = groupClausesGo defs omEmpty

groupClausesGo : List (String, (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr))
groupClausesGo [] m = m
groupClausesGo ((n, c) :: rest) m =
  groupClausesGo rest (omInsert n (c :: clausesAt n m) m)

buildAdj : List String ->
  OrdMap Unit ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List String) ->
  OrdMap (List String)
buildAdj xs0 nameSet cbn m0 = go xs0 m0
  where
    go [] m = m
    go (n :: rest) m = go rest (omInsert n (depsOf n nameSet cbn) m)

-- per-name dependencies: the other group names a binding's bodies reference FREE.
-- Consumed by depGraphMap → Tarjan.  An over-approximated edge is not harmless:
-- it merges two bindings into one SCC, which infers them monomorphically together
-- and can leak one member's constraints into the other's scheme.  So a local
-- binder or parameter that shadows a group name must not count as a reference to
-- it (`clauseRefs` → `freeEVars`).
depsOf : String -> OrdMap Unit -> OrdMap (List (List Pat, Expr)) -> List String
depsOf name nameSet cbn =
  filterNonSelf
    name
    (keepGroupNames nameSet (dedup (groupRefs (clausesOf name cbn))))

groupRefs : List (List Pat, Expr) -> List String
groupRefs clauses = flatMap clauseRefs clauses

clauseRefs : (List Pat, Expr) -> List String
clauseRefs clause = clauseRefsUnder omEmpty clause []

keepGroupNames : OrdMap Unit -> List String -> List String
keepGroupNames nameSet refs = filterList (r => omHasKey r nameSet) refs

filterNonSelf : String -> List String -> List String
filterNonSelf name xs = filterList (/= name) xs

-- A multi-member SCC is a mutually-recursive group (always a function group, like
-- the oracle's DLetGroup); a singleton is a plain binding gated on its RHS.  Self-
-- recursive singletons have had their self-edge stripped (filterNonSelf) so they
-- arrive as size-1 SCCs — strict evaluation rules out a self-recursive zero-arg
-- value, so gating them on the RHS is sound and matches the oracle's DFunDef path.
export
isLetrecGroup : List String -> Bool
isLetrecGroup [] = False
isLetrecGroup [_] = False
isLetrecGroup _ = True

export
memberForce : ScopedMember -> EffRow
memberForce member =
  optionOrElse (_ => optionOr pureRow member.smForce) member.smForceBound.value

sigTvMapUnboundIds : (String, Ty, List (String, Mono)) -> List Int
sigTvMapUnboundIds (_, _, tvs) = flatMap (p => monoUnboundIds (snd p)) tvs

-- A declared signature variable is a caller-chosen universal, so Num defaulting
-- never grounds it, whatever the group's shape. Every recursive occurrence of a
-- signed member instantiates its written contract afresh (`preunifySigsEx` installs
-- the declared scheme as `smRecursive`), so a declared variable never appears in
-- another member's type: an unsigned sibling's copy is its own inference variable
-- and defaults or generalizes under the ordinary rules. The former "shared by every
-- generalizable member" bound assumed monomorphic recursion, under which the
-- declared variable and the sibling's copy were one cell; with fresh contracts that
-- bound protected nothing, and both members of a signed mutual group defaulted to
-- Int without any too-general diagnostic.
export
sccProtectedSignatureIds : List (String, Ty, List (String, Mono)) -> OrdMap Unit
sccProtectedSignatureIds sigTvMaps =
  omFromNames (map intToString (flatMap sigTvMapUnboundIds sigTvMaps)) omEmpty

-- One entry per predicate a signature's context writes: its interface and the names of
-- the type variables its arguments mention anywhere, of which a predicate over a row
-- alone, or over neither, has none.  A binding takes one dictionary parameter per entry,
-- and `sigConstraintArgTys` gives the arguments of the same entries in the same order.
--
-- All the names are kept, because which of them is still an abstract type variable once
-- the body is inferred is known only at member-slot registration, and a predicate with
-- any abstract one takes its parameter.
export
sigConstraints : Ty -> List (IfaceRef, List String)
sigConstraints ty = map constraintTyVars (slotConstraintsOf ty)

-- The predicates of a signature's own context that take a dictionary parameter.
slotConstraintsOf : Ty -> List Constraint
slotConstraintsOf (TyConstrained cs _) = filterList constraintTakesSlot cs
slotConstraintsOf _ = []

constraintTyVars : Constraint -> (IfaceRef, List String)
constraintTyVars (Constraint { constraintHead = iface, constraintArgs = tys, constraintOrigin = co }) =
  (IfaceRef { irName = iface, irOrigin = co }, tyVarArgNames tys)

tyVarArgNames : List Ty -> List String
tyVarArgNames tys = dedup (flatMap tyVarNames tys)

-- The argument types of each entry of `sigConstraints`, in the same order.
export
sigConstraintArgTys : Ty -> List (List Ty)
sigConstraintArgTys ty = map (c => c.constraintArgs) (slotConstraintsOf ty)

-- Each constraint with the monos its variables were instantiated to; a name absent from
-- [tvMap] contributes none.
export
constraintVarIfaceMonos : List (IfaceRef, List String) ->
  List (String, Mono) ->
  List (IfaceRef, List Mono)
constraintVarIfaceMonos constraints tvMap =
  map ((iface, names) => (iface, constraintNameMonos names tvMap)) constraints

-- Each predicate's argument vector at the signature's instantiation.  The arguments are
-- read under the instance's own [sigVars] and [tvMap], so a row or an authority the
-- context names is the one the signature's body names.
export
constraintVarArgMonos : ModuleCtx ->
  List (List Ty) ->
  SigVars ->
  List (String, Mono) ->
  List (List Mono)
constraintVarArgMonos mctx argLists sigVars tvMap =
  map (tys => map (fromAstTypeE mctx sigVars tvMap) tys) argLists

-- generalize each member's (sig-and-body-unified) placeholder.  A signature was
-- already unified into the placeholder by preunifySigs, so generalizing the
-- result respects it AND any further specialization the body forces (e.g.
-- sum : t a -> a with body `fold (+) 0` reports a Int -> Int, not the raw sig).
-- Value restriction (DICT-SEMANTICS §4.1 G2): generalize a member only if it is
-- a syntactic *value* — every one of its clauses has params, or its zero-arg RHS
-- is a value once the group's goals are solved (`memberVerdicts`).  The decision is per
-- MEMBER, on every group shape:
--   * a multi-member SCC gets no exemption (#2554): a zero-arg expansive member
--     such as `cell = Ref (helper 0)` inside a mutually-recursive group is a
--     polymorphic reference if generalized, and its siblings with params are
--     values on their own account, so "a group is always a function group" was
--     never the premise that made generalizing it safe;
--   * a signed binding gets no exemption from its type (#2556): the old
--     "post-unify type is an arrow" reading admitted `weird : a -> a ;
--     weird = mk ()`, whose RHS allocates a Ref before returning the arrow, so
--     one cell was read at two types.  A point-free binding is a value only
--     if G2 says so — write `maximum xs = fold step None xs`, not
--     `maximum = fold step None`.
-- A non-function expansive binding (`r = Ref []`) is value-restricted and stays
-- monomorphic whether or not it is signed, except that one `checkSigsOverExpansive`
-- rejects is generalized to the type it declares, so its uses are not reported for
-- the same mistake.  The letrec flag argument is retained
-- for the caller signature; it does not influence the decision.
export
sccSchemes : TcEnv ->
  List (String, Ty) ->
  Bool ->
  Map Int (List AuthResidual) ->
  Int ->
  List (ScopedMember, Option Obstacle) ->
  List (String, Scheme)
sccSchemes env _sigs _isLetrec residuals index0 verdicts =
  each
    ((member, obstacle) =>
      if isSome obstacle then
        keepOneType env.teDyn (memberForce member) member.smMono)
    members
  go index0 members
  where
    members =
      map
        ((member, obstacle) => (
          member,
          if any (rejected member) obstacle then None else obstacle,
        ))
        verdicts
    rejected member obstacle =
      any
        (ty => isSome (overExpansiveMsg member obstacle ty))
        (declaredTypeOf env.teDyn.dcModule member.smName)
    go _ [] = []
    go index ((member, obstacle) :: rest) =
      let m = member.smName
      let isVal = isNone obstacle
      let inferred =
        genBindingRestricted
          env.teDyn
          member.smDeclaredAuths.value
          (residualsOf index residuals)
          isVal
          (memberForce member)
          member.smMono
      let published =
        if isVal && isNonEmptyL (escapedSigVariables env member)
          || signatureRecovers env.teDyn.dcModule member then
          optionOr inferred (contractSchemeOf member)
        else
          inferred
      (m, published) :: go (index + 1) rest

-- The scheme a signature states.  A member `checkSigsEscaped` rejects is
-- published at it, so its uses are not reported for the same mistake; so is one whose
-- signature writes a refused type (`signatureRecovers`), which its body may have fixed.
contractSchemeOf : ScopedMember -> Option Scheme
contractSchemeOf member =
  map (binding => binding.ebValue.vsScheme) member.smRecursive.value

signatureRecovers : ModuleCtx -> ScopedMember -> Bool
signatureRecovers mctx member =
  member.smSigned.value
    && any (writtenTypeRecovers mctx) (declaredTypeOf mctx member.smName)

-- The authority variables each member of a group will quantify, keyed to the
-- member's index: the argument-position authorities of an unsigned value
-- member (`qualifierAuthIds`, the ones publication keeps).  A variable two
-- members' types share is a recursive group's monomorphic link and is solved
-- as before; a signed member publishes its signature, so it keeps none.
export
quantifiableAuthorities : TcEnv ->
  OrdMap (List (List Pat, Expr)) ->
  List ScopedMember ->
  ScopeRoles
quantifiableAuthorities env grouped members =
  scopeRolesOf
    (map
      (member => (
        memberRole
          -- the presence set, not a scan of every signature: this runs once
          -- per binding group (`sigNameSetRef`)
          (omHasKey
            member.smName
            env.teDyn.dcModule.mcCells.sigNameSetRef.value)
          (allList (memberClauseIsValue env) (clausesOf member.smName grouped)),
        member.smMono,
      ))
      members)

memberRole : Bool -> Bool -> BindingRole
memberRole True _ = RoleDeclared
memberRole False True = RoleQuantifies
memberRole False False = RoleMonomorphic

export
residualsOf : Int -> Map Int (List AuthResidual) -> List AuthResidual
residualsOf index residuals = optionOr [] (IdMap.get index residuals)

-- a top-level clause is a value if it has params (function) or a non-expansive RHS
memberClauseIsValue : TcEnv -> (List Pat, Expr) -> Bool
memberClauseIsValue env ([], rhs) = isNonexpansive env rhs
memberClauseIsValue _env (_, _) = True

-- ── polymorphic signature over an expansive body ─────────────────────────────
-- HM-CORE-SEMANTICS §1 clause 4 / DICT-SEMANTICS §4.1 G2.  A signed member whose
-- signature declares a variable (a type, a row or an authority: the value
-- restriction keeps all three), or writes a context, but whose clauses are not
-- syntactic values cannot generalize to what it declares: `sccSchemes` keeps it monomorphic, and
-- the declared scheme would otherwise be exported over a body that carries no
-- dictionary parameter — `check` narrowed it silently to its first use while
-- `build` panicked on an unbound witness (the former "point-free constrained
-- CAF", `sumOf : (Foldable t, Num a) => t a -> a ; sumOf = fold (+) 0`).  A context
-- over no variable is a dictionary parameter too, under which each use would run the
-- body again: `r : Eq Int => Ref Int ; r = Ref 0` would be a new cell at every use.
-- Reject at the definition and name the remedy.
export
checkSigsOverExpansive : TcEnv -> List (ScopedMember, Option Obstacle) -> Unit
checkSigsOverExpansive env members = each check members
  where
    check (_, None) = ()
    check (member, Some obstacle) =
      each
        (ty =>
          each
            (pushTypeError env.teDyn.dcModule TSigOverExpansive)
            (overExpansiveMsg member obstacle ty))
        (declaredTypeOf env.teDyn.dcModule member.smName)

-- What is wrong with the signature [ty] of a member that is no value, if anything is.
overExpansiveMsg : ScopedMember -> Obstacle -> Ty -> Option String
overExpansiveMsg member obstacle ty
  | member.smName == "main" && isNonEmptyL (slotConstraintsOf ty) =
    Some (mainContextMsg ty)
  | isNonEmptyL member.smDeclaredVars.value =
    Some (sigOverExpansiveMsg member.smName ty (evaluatedOnce obstacle))
  | isNonEmptyL (slotConstraintsOf ty) =
    Some (contextOverExpansiveMsg member.smName ty)
  | otherwise = None

evaluatedOnce : Obstacle -> Option String
evaluatedOnce (EvaluatedReference name) = Some name
evaluatedOnce ExpansiveForm = None
evaluatedOnce RunWithoutDictionary = None

-- Each member with why it is not a value, if it is not, asked once the group's goals are
-- solved: the one answer its generalization and the checks on its signature read.
export
memberVerdicts : TcEnv ->
  GoalMarks ->
  OrdMap (List (List Pat, Expr)) ->
  List ScopedMember ->
  List (ScopedMember, Option Obstacle)
memberVerdicts env marks grouped members =
  map
    (member => (
      member,
      memberObstacle
        env
        marks
        member
        (memberBodies (clausesOf member.smName grouped)),
    ))
    members

memberObstacle : TcEnv ->
  GoalMarks ->
  ScopedMember ->
  List Expr ->
  Option Obstacle
memberObstacle env marks member bodies =
  let abstracts = _ => memberAbstracts env.teDyn.dcModule marks member
  match valueObstacle env marks abstracts member.smMono bodies
    Some obstacle => Some obstacle
    None if member.smName == "main"
      && member.smSigned.value
      && isNonEmptyL bodies
      && abstracts () => Some RunWithoutDictionary
    None => None

memberIsValue : TcEnv -> OrdMap (List (List Pat, Expr)) -> ScopedMember -> Bool
memberIsValue env grouped member =
  allList (memberClauseIsValue env) (clausesOf member.smName grouped)

declaredTypeOf : ModuleCtx -> String -> Option Ty
declaredTypeOf mctx name = omLookup name mctx.mcCells.sigTyMapRef.value

-- A value member's declared variable that an older binding holds
-- (`escapedVariables`): the body passed it to a binding evaluated once, whose
-- one type every use shares.  Runs once the group's level is closed.  An
-- expansive member is `checkSigsOverExpansive`'s case.
export
checkSigsEscaped : TcEnv ->
  OrdMap (List (List Pat, Expr)) ->
  List ScopedMember ->
  Unit
checkSigsEscaped env grouped members =
  each (checkSigEscaped env grouped) members

escapedSigVariables : TcEnv -> ScopedMember -> List String
escapedSigVariables env member =
  escapedVariables env.teDyn.dcModule member.smDeclaredVars.value

checkSigEscaped : TcEnv ->
  OrdMap (List (List Pat, Expr)) ->
  ScopedMember ->
  Unit
checkSigEscaped env grouped member =
  let mctx = env.teDyn.dcModule
  match escapedSigVariables env member
    [] => ()
    escaped if memberIsValue env grouped member =>
      each
        (ty =>
          pushTypeErrorOnceAt
            mctx
            TTypeTooGeneral
            (firstTyLoc ty)
            (escapedSigVarsMsg member.smName escaped))
        (declaredTypeOf mctx member.smName)
    _ => ()

-- ── signature-too-general check ──────────────────────────────────────────────
-- After body inference, the declared signature's type variables must map to
-- DISTINCT TVar refs.  If two declared tyvars (e.g. `a` and `b` in `a -> b`)
-- collapse to the SAME TVar or become a concrete type, the body is not universal.
-- Recursive calls instantiate the written contract, so silently narrowing its
-- definition can also change dictionary arity underneath those calls.
--
-- Returns the members it rejected.
export
checkSigsTooGeneral : ModuleCtx ->
  List (String, Ty, List (String, Mono)) ->
  List String
checkSigsTooGeneral mctx sigTvMaps =
  flatMap
    ((m, ty, tvs) => if signatureTooGeneral mctx m ty tvs then [m] else [])
    sigTvMaps

-- Whether the body of [name] fixes what its signature leaves to a caller, reported.
-- The type a variable was fixed to is explained by the report, and with it every goal
-- over what that type leaves open.
signatureTooGeneral : ModuleCtx -> String -> Ty -> List (String, Mono) -> Bool
signatureTooGeneral mctx name ty tvs = match groundedSignatureVariable tvs
  Some (vname, actual) =>
    pushTypeErrorOnceAt
      mctx
      TTypeTooGeneral
      (firstTyLoc ty)
      (groundedSigVarMsg vname name (ppTypeHere mctx actual))
    poisonVars mctx (monoUnboundIds actual)
    True
  None =>
    let collapsed = hasDupI (sigTvarIds (map snd tvs))
    if collapsed then
      pushTypeError mctx TTypeTooGeneral (sigTooGeneralMsg name ty)
    collapsed

-- The signatures of [sigTvMaps] whose variables the bodies left variables: only over
-- those does a goal ask for something the signature could give.
export
standingSignatures : List (String, Ty, List (String, Mono)) ->
  List (String, Ty, List (String, Mono))
standingSignatures =
  filterList ((_, _, tvs) => isNone (groundedSignatureVariable tvs))

-- [schemes] with each member of [rejected] at the scheme its signature states: the
-- mistake is in its body, so a use that agrees with the signature is no second one.
-- Every member named there has its report, without which a use would be accepted at a
-- type the body does not have.
export
publishContracts : List String ->
  List ScopedMember ->
  List (String, Scheme) ->
  List (String, Scheme)
publishContracts [] _ schemes = schemes
publishContracts rejected members schemes =
  let stated = flatMap contractRow members
  let publish (m, scheme) = (
    m,
    if contains m rejected then
      optionOr scheme (lookupAssoc m stated)
    else
      scheme,
  )
  map publish schemes

contractRow : ScopedMember -> List (String, Scheme)
contractRow member =
  map (scheme => (member.smName, scheme)) (toList (contractSchemeOf member))

groundedSignatureVariable : List (String, Mono) -> Option (String, Mono)
groundedSignatureVariable [] = None
groundedSignatureVariable ((name, mono) :: rest) = match normalize mono
  TVar _ => groundedSignatureVariable rest
  actual => Some (name, actual)

-- The third way a declared variable stops being universal: a value-restricted
-- sibling in the same group shares it.  `sccSchemes` keeps that sibling
-- monomorphic (it is evaluated once, so it has one type), which fixes the signed
-- member's declared variable to that one evaluation; the group can neither
-- generalize the variable for the sibling nor default it for the signed member,
-- and publishing the sibling with the variable free would let a later use pick
-- the type after the shared value already ran.  Reported at the signature, like
-- the grounded and collapsed forms, because the contract is what the body fails.
-- A signed expansive member is `checkSigsOverExpansive`'s case and is skipped here.
export
checkSigsFixedByExpansive : TcEnv ->
  List (ScopedMember, Option Obstacle) ->
  List (String, Ty, List (String, Mono)) ->
  Unit
checkSigsFixedByExpansive env members sigTvMaps =
  let fixed =
    flatMap
      ((member, obstacle) =>
        if member.smSigned.value || isNone obstacle then
          []
        else
          map (id => (id, member.smName)) (monoUnboundIds member.smMono))
      members
  match fixed
    [] => ()
    _ => checkSigsFixedBy env.teDyn.dcModule fixed sigTvMaps

checkSigsFixedBy : ModuleCtx ->
  List (Int, String) ->
  List (String, Ty, List (String, Mono)) ->
  Unit
checkSigsFixedBy mctx fixed xs0 = go xs0
  where
    go [] = ()
    go ((name, ty, tvs) :: rest) =
      match sigVarFixedBy fixed tvs
        Some (vname, sibling) =>
          pushTypeErrorOnceAt
            mctx
            TTypeTooGeneral
            (firstTyLoc ty)
            (siblingSharedSigVarMsg vname name sibling)
        None => ()
      go rest

sigVarFixedBy : List (Int, String) ->
  List (String, Mono) ->
  Option (String, String)
sigVarFixedBy _ [] = None
sigVarFixedBy fixed ((vname, mono) :: rest) = match normalize mono
  TVar cell => match fixedSibling (tyvarId cell) fixed
    Some sibling => Some (vname, sibling)
    None => sigVarFixedBy fixed rest
  _ => sigVarFixedBy fixed rest

fixedSibling : Int -> List (Int, String) -> Option String
fixedSibling _ [] = None
fixedSibling id ((i, sibling) :: rest)
  | i == id = Some sibling
  | otherwise = fixedSibling id rest

-- #11 soundness (ALWAYS-ON): for each generalized member, record the deferred impl
-- obligations it quantifies over — an addedObls entry whose discriminating mono is a
-- TVar among the member's scheme ids becomes (iface, that id).  A signed member's
-- declared `=>` constraints come from its sig instead (registered via funConstraints);
-- but recording the inferred obligation list here too is harmless (a satisfiable
-- concrete instantiation passes; an unsatisfiable one SHOULD error).  Runs on every
-- path (NOT gated on dictEligibleSetRef), so the plain check path catches the hole.
-- SOURCING (#619 DECLARED-ONLY; supersedes the #607/#610 UNION): the predicates a
-- binding abstracts are its PRINCIPAL context, and per DICT-SEMANTICS §4 `gen`/`var`
-- an ASCRIBED signature IS that context — a contract the body must satisfy, not a
-- floor it can raise (Jones; Hall-Peyton-Jones-Wadler; Haskell).  So:
--   • SIGNED binding   → obligations come SOLELY from the declared `=>` context
--       (declaredSchemeOblsFor).  The body's inferred obligations
--       (`inferredContext`) are NOT merged in — they are
--       CHECKED as entailed by the declared context (checkWrittenContext);
--       a body that genuinely needs MORE than the signature declares is a def-site
--       type error (T-MISSING-CONSTRAINT), not a silent widening.
--   • UNSIGNED binding → no declared context exists, so the inferred principal
--       context stands: direct body dispatch plus any constraint forwarded from a
--       constrained callee (`inferredContext`).  Its
--       inferred constraints are promoted, not checked (see checkWrittenContext).
-- #610 stays satisfied: a declared constraint the body never dispatches on
-- (`sz2 : Sz a => a -> Int; sz2 x = 9`) is still sourced from declaredSchemeOblsFor,
-- so the scheme keeps `Sz a` and every caller discharges it.  #619 additionally drops
-- the union's redundant superclass display — `when : Thenable m => …` whose body's
-- `pure` infers Applicative now renders just `Thenable a =>` (Applicative is entailed
-- by `Thenable requires Applicative`, so it is checked-and-dropped, not merged).
-- #837: [defIds] carries each TOP-LEVEL member's binding id (processSCC passes
-- schemeDefIdsRef); the local/where call sites pass omEmpty so their members key under
-- the sentinel id 0.  A member absent from [defIds] is a local/where binder → 0.
export
registerSchemeObligations : ModuleCtx ->
  OrdMap Int ->
  List ConstraintReg ->
  List (String, Ty, List (String, Mono)) ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  List (String, Scheme) ->
  Unit
registerSchemeObligations mctx defIds regs sigTvMaps callObls addedObls schemes =
  let contextOver = oncePerVars (inferredContext mctx callObls addedObls)
  each
    ((m, sch) =>
      deferQuantified mctx sch
      let context = schemeContext mctx regs sigTvMaps contextOver m sch
      refuseOpenedContext mctx callObls addedObls context
      recordSchemeContext mctx defIds m context)
    schemes

-- A scheme carries no predicate that names an authority a pattern of its body opened:
-- the arm has ended, and no caller can name that authority to find an instance at it.
-- The goal is refused where it was posed.
export
refuseOpenedContext : ModuleCtx ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  List VecObl ->
  Unit
refuseOpenedContext mctx callObls addedObls context =
  if not (IdMap.isEmpty mctx.mcCells.openedAuthvarsRef.value) then
    let namedBy args = fold (acc t => authCellsIn t acc) IdMap.empty args
    let opened =
      filterList
        (cell =>
          isClosedLevel (authvarLevel cell)
            && IdMap.has (authvarId cell) mctx.mcCells.openedAuthvarsRef.value)
        (IdMap.values (namedBy (flatMap (o => o.voArgs) context)))
    let goals =
      callObls
        ++ map
          (o => (o.pred.iface, uOblArgs mctx.mcGraph o, o.loc))
          (if isEmptyL opened then [] else addedObls)
    each
      (cell =>
        let posed =
          findMap
            ((_, args, loc) =>
              if IdMap.has (authvarId cell) (namedBy args) then
                Some loc
              else
                None)
            goals
        pushTypeErrorOnceAt
          mctx
          TAuthorityEscape
          (optionOr None posed)
          (openedGoalMsg (authvarName cell)))
      opened

-- Record a binding's QUANTIFIED (generalized) var ids as
-- caller-deferrable.  A var this binding ∀-quantifies is FORWARDED to its callers
-- (each use re-instantiates it fresh), so an end-of-run call obligation carrying
-- that exact id is this binding's own deferred predicate — undeterminedGoalExempt
-- defers it into the scheme instead of a spurious `Ambiguous instance` reject.
-- This uses the POST-generalization `schemeIds`, NOT the
-- pre-generalization member monos.  A value-restricted intermediate (`let x = mk n`,
-- `mk : Int -> a`) does NOT quantify its var (`Forall []`), so an escaped ambiguous
-- var never enters this set and the undetermined-goal verdict rejects it (a1_greet/a1_letleak).
export
deferQuantified : ModuleCtx -> Scheme -> Unit
deferQuantified mctx sch =
  mctx.mcCells.deferrableVarIds :=
    idSetInsertAll (schemeIds sch) mctx.mcCells.deferrableVarIds.value

-- Keep [m]'s [context] for the uses that instantiate it, under its binding id in
-- [defIds], or 0 for a local.  An empty context has no entry.
export
recordSchemeContext : ModuleCtx -> OrdMap Int -> String -> List VecObl -> Unit
recordSchemeContext _ _ _ [] = ()
recordSchemeContext mctx defIds m context =
  mctx.mcCells.schemeObligationsRef :=
    ((m, optionOr 0 (omLookup m defIds)), context)
      :: mctx.mcCells.schemeObligationsRef.value

-- #619: a SIGNED binding's scheme context is EXACTLY its declared `=>` predicates
-- (authoritative); an UNSIGNED binding's is its inferred principal context (direct
-- dispatch + forwarded).  Signedness is `lookupSigTvMap … = Some` — true for any
-- signed member, including a signed binding with an EMPTY `=>` (whose declared
-- context is correctly empty), which is what distinguishes it from an unsigned one.
-- [contextOver] gives an unsigned one's for its variables (`inferredContext`).
schemeContext : ModuleCtx ->
  List ConstraintReg ->
  List (String, Ty, List (String, Mono)) ->
  (List Int -> List VecObl) ->
  String ->
  Scheme ->
  List VecObl
schemeContext mctx regs sigTvMaps contextOver m sch =
  match lookupSigTvMap m sigTvMaps
    Some _ =>
      dedupVecObls (declaredSchemeOblsFor mctx regs sigTvMaps m (schemeIds sch))
    None => contextOver (schemeIds sch)

-- The context an unsigned binding quantifying given variables takes from the goals of
-- its group: each predicate they leave over those variables once.
--
-- [callObls] are the goals of constrained callees, which are never in [addedObls]: a
-- caller of a forwarder (a function whose constraint is its callee's) poses the
-- forwarded predicate at its own instance only if the forwarder's context has it.
-- Both are projected to a predicate, whole, and mapped by the one `vecOblOfPred`: a
-- joint predicate split into one goal per argument would give `Ix a` and `Ix i` beside
-- the real `Ix a i`, and a reduction done for one source and not the other would leave
-- the context short.
export
inferredContext : ModuleCtx ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  List Int ->
  List VecObl
inferredContext mctx callObls addedObls =
  let predsOver = goalPredsOver mctx callObls addedObls
  boundIds =>
    dedupVecObls
      (flatMap (vecOblOfPred mctx True boundIds) (predsOver boundIds))

-- the DECLARED `=>` predicates of signed member [m], each as its argument vector of
-- scheme-quantified tyvar ids.  A predicate is kept only if EVERY argument is a plain
-- tyvar that instantiated to one of this scheme's quantified vars: a predicate
-- over no type variable is kept whole, and a partial vector would be a different
-- predicate.  An unsigned member contributes nothing.
declaredSchemeOblsFor : ModuleCtx ->
  List ConstraintReg ->
  List (String, Ty, List (String, Mono)) ->
  String ->
  List Int ->
  List VecObl
declaredSchemeOblsFor mctx regs sigTvMaps m boundIds = match (
  lookupSigTvMap m sigTvMaps,
  regSigVarsFor m regs,
)
  (Some (ty, tvMap), Some sigVars) =>
    flatMap (declaredOblOne mctx boundIds sigVars tvMap) (sigConstraintsOf ty)
  _ => []

-- The row variables and authority binders of [m]'s signature, at the instance
-- its body was checked against.
regSigVarsFor : String -> List ConstraintReg -> Option SigVars
regSigVarsFor _ [] = None
regSigVarsFor m (reg :: rest)
  | m == reg.crName = Some reg.crSigVars
  | otherwise = regSigVarsFor m rest

declaredOblOne : ModuleCtx ->
  List Int ->
  SigVars ->
  List (String, Mono) ->
  Constraint ->
  List VecObl
declaredOblOne mctx boundIds sigVars tvMap (Constraint { constraintHead = iface, constraintArgs = args, constraintOrigin = co }) =
  -- U1b (#1482): `constraintOrigin` is the #1110 interface-OCCURRENCE identity of the
  -- `=>` predicate as written in this module's scope — the same layer `DImpl.implOrigin`
  -- is stamped in, which is what makes the goal and the impl comparable.
  let ifref = IfaceRef { irName = iface, irOrigin = co }
  match constraintArgMonos args tvMap
    None => declaredOblMixed mctx boundIds ifref sigVars tvMap args
    Some monos => match boundTyvarIds boundIds monos
      Some ids => [VecObl { voIface = ifref, voIds = ids, voArgs = [] }]
      None => []

-- #1161 SYMPTOM 2: the predicate has an argument that is not a bare tyvar, so
-- `constraintArgMonos` answers `None`, and discarding the WHOLE predicate would let
-- `Ix a Bool =>` with no `impl Ix _ Bool` anywhere reach neither the displayed scheme
-- nor any caller's obligation list: `check` would accept it at exit 0 while the call
-- dispatched to an unrelated impl.  DICT-SEMANTICS §3 makes `match(IE, Ix Int Bool)`
-- empty and the goal a missing-instance rejection, so the predicate must survive the
-- channel: record its WHOLE argument vector in `voArgs`, and the ids of its bare-tyvar
-- positions in `voIds` (one dict slot per deferred variable, unchanged cardinality).
--
-- The admission test is deliberately narrow, and every clause of it is load-bearing —
-- this is a NARROWING (programs that were accepted now reject), so an argument this
-- function admits without being able to instantiate CORRECTLY would substitute to a
-- wrong-but-CONCRETE goal, which is strictly worse than the missing one it replaces:
--   * a BARE tyvar bound by this scheme — `recordSchemeCallObligations` maps it through
--     the call's instantiation subst, exactly as the ids-only path always did;
--   * a GROUND argument (no tyvars anywhere, `monoTyvarIds` empty) — it needs no
--     substitution, so the signature's mono IS the call's mono;
--   * #1937: a STRUCTURED argument whose tyvar leaves are ALL bound by this scheme
--     (`Conv (Wrap a) b =>`) — `substOblArgs` now walks `TApp`/`TFun` structurally and
--     substitutes at each leaf, so the caller's goal is `Conv (Wrap Char) Bool`, not the
--     signature's own cell.  Before that walk existed this class HAD to be dropped, and
--     the two halves must stay together: admitting without the structural walk
--     substitutes to a wrong-but-CONCRETE goal;
--   * nothing else.  An unbound tyvar — bare, or as a leaf of a structured argument —
--     has no id to defer on and is dropped exactly as before.
-- A predicate over no type variable (`Sz Int =>`) is a goal of every use as well, at that
-- use's rows: the caller supplies its evidence like any other's.
declaredOblMixed : ModuleCtx ->
  List Int ->
  IfaceRef ->
  SigVars ->
  List (String, Mono) ->
  List Ty ->
  List VecObl
declaredOblMixed mctx boundIds ifref sigVars tvMap args =
  let monos = map (fromAstTypeE mctx sigVars tvMap) args
  let ids = flatMap (declaredOblArgId boundIds) monos
  if allList (declaredOblArgOk (i => containsI i boundIds)) monos then
    [VecObl { voIface = ifref, voIds = ids, voArgs = monos }]
  else
    []

-- the monos a predicate's arguments resolve to under a tyvar-name -> mono map, in
-- declaration order; None if ANY argument is not a plain tyvar or is absent from the
-- map (a partial vector is a DIFFERENT predicate, so the whole thing is dropped).
-- Shared by the declared-context sourcing and recordSigConstraintArgs.
constraintArgMonos : List Ty -> List (String, Mono) -> Option (List Mono)
constraintArgMonos [] _ = Some []
constraintArgMonos (a :: rest) tvMap = do
  mono <- constraintArgMono a tvMap
  map (mono :: _) (constraintArgMonos rest tvMap)

-- the mono ONE predicate argument resolves to: None unless it is a plain tyvar
-- present in [tvMap].
constraintArgMono : Ty -> List (String, Mono) -> Option Mono
constraintArgMono a tvMap = do
  v <- constraintArgVarName a
  lookupAssoc v tvMap

lookupSigTvMap : String ->
  List (String, Ty, List (String, Mono)) ->
  Option (Ty, List (String, Mono))
lookupSigTvMap _ [] = None
lookupSigTvMap m ((n, ty, tvMap) :: rest)
  | m == n = Some (ty, tvMap)
  | otherwise = lookupSigTvMap m rest

-- #242: routed through the canonical O(n·log n) `support.util.dedupBy` (was a
-- private O(n²) `List`-as-a-set scan).  The iface name is length-prefixed and
-- the id VECTOR is comma-joined — ints carry no comma, so the encoding is
-- injective over both components.
-- Keyed on the interface's identity: two interfaces of one spelling are two
-- predicates, each with its own dictionary slot.
dedupVecObls : List VecObl -> List VecObl
dedupVecObls xs = dedupBy vecOblKey xs

-- #1161: the GROUND half of the vector joins the key.  `(Ix a Bool, Ix a Char)` is two
-- predicates sharing one interface AND one id vector — without the ground positions the
-- dedup would collapse them into one, silently dropping half a declared context.  An
-- ids-only entry contributes a constant empty suffix, so its key is order-equivalent to
-- the pre-widening one.
-- S-nonlead-arg-identity (#1904) made `oblArgKey` structural and id-carrying.  On THIS
-- channel that is mostly redundant — `voIds` already carries every position's id — but
-- not entirely: `voIds` is a FLATTENED concatenation with no position boundaries, so
-- `Ix (Pair a b) (Pair c d)` and `Ix (Pair a c) (Pair b d)` shared both `voIds` and the
-- old head-name-only suffix.  The partition this key induces is strictly FINER than
-- before and identical on bare-tyvar vectors.
vecOblKey : VecObl -> String
vecOblKey o =
  "\{lenKey (ifaceWordOf o.voIface.irOrigin o.voIface.irName)}\{joinWith "," (map intToString o.voIds)}|\{joinWith "," (map oblArgKey o.voArgs)}"

-- a single recorded predicate contributes ONE joint (iface, ids) entry iff EVERY one of
-- its dispatch monos is a bound tyvar of the scheme.  Before #607 the multi-mono case
-- fell into a `_ => []` wildcard and the obligation was DISCARDED — which is why an
-- unsatisfiable `Ix a i =>` reached neither the displayed scheme nor any caller's
-- obligation list, and `check` accepted it at exit 0 while the built binary did raw
-- pointer arithmetic.
-- #1549: a predicate whose argument vector is NOT all bare bound tyvars is first REDUCED
-- by §3 entailment (`residualVecObls`), and the residual that reduction leaves over this
-- scheme's own quantified vars is deferred here.  Dropping it outright would sever
-- `nest x = tagOf (Wrap x)` from its `Tag a` (DICT-SEMANTICS §4 `gen` / §4.2 OD2).
vecOblOfPred : ModuleCtx ->
  Bool ->
  List Int ->
  (IfaceRef, List Mono, Option Loc) ->
  List VecObl
vecOblOfPred mctx generalizing boundIds (iface, ds, loc) =
  match boundTyvarIds boundIds ds
    Some ids => [VecObl { voIface = iface, voIds = ids, voArgs = [] }]
    None => residualVecObls mctx generalizing boundIds iface ds loc

-- ── #1549: residual reduction at `gen` ──────────────────────────────────────
-- DICT-SEMANTICS §4 `gen` makes a binding's principal context `P'` = "the predicates
-- DEFERRED to this binding", and §4.2 OD2 says a non-ground predicate defers to the
-- binder that quantifies its variables.  A predicate like `Tag (Wrap t)` is neither
-- deferrable as written (its head is concrete, so it is not `P'`) nor dischargeable
-- (its `t` is generalizable): §3 `inst` reduces it against `impl Tag (Wrap a) requires
-- Tag a`, and the RESIDUAL `Tag t` is what defers.  Reducing here is what makes the
-- deferral OD2 already performs on the CHECK side (`undeterminedGoalExempt`
-- defers `Tag t` "to the caller") actually reach a caller: without the residual in the
-- scheme there is no context for `(var)` to discharge and no `λd̄.` for `gen` to
-- abstract, so `check` was silent, `run` fell back to declaration order, and the built
-- binary read a dict word that was never passed (issue 1549, S0).
--
-- Deliberately the FALLBACK arm only: when every argument is already a bound tyvar the
-- predicate IS its own residual and the direct path above owns it, so this returns []
-- for that case and the behaviour of every predicate that reached a VecObl before is
-- unchanged.  A predicate mentioning none of this scheme's quantified vars can have no
-- residual over them either (grounding is monotone), and is rejected by the cheap guard
-- before any impl lookup — that keeps the common ground obligation (`Display String`)
-- off the reduction path entirely.
--
-- [loc] is load-bearing and is not decoration: dropping it moves a diagnostic.
-- `residualPredsOf` reaches `findMatchingImplReqsU`, which asks the min⊑ selector WHICH
-- impl matched — so this is a SECOND goal-posing site outside the five resolver drains
-- (the first is `checkNestedReqs`, whose header says the same thing).  When the goal is
-- ambiguous the selector calls `reportAmbiguousOverlap`, which reads the context's `sxSite` and
-- falls back to the record's `mcLoc` when it is `None`.  At a generalized group's close
-- that is the construct around the close, not the site that recorded the
-- predicate, so that badly-located push stands beside, or in place of, the well-located
-- one a later resolver drain would emit.
-- MEASURED on `test/dict_fixtures/s6-c1-rigid-goal-no-call-discriminator.mdk`
-- (`firstRow xss = index xss 0`): with the recorded loc dropped, the caret moved off the
-- `index` call at 29:15 onto the literal `0` at 29:25 — same code, same message, worse
-- span, and NO gate saw it because the dict-semantics gate asserted the code alone.
-- So hand the reduction a context whose `sxSite` is the obligation's OWN snapshotted span,
-- as `checkNestedReqs` does; a walk outside a drain gets no site and the selector falls
-- back rather than inheriting a stale span.
residualVecObls : ModuleCtx ->
  Bool ->
  List Int ->
  IfaceRef ->
  List Mono ->
  Option Loc ->
  List VecObl
residualVecObls mctx generalizing boundIds iface ds loc =
  map
    keepBoundResidual
    (residualBoundPreds (siteFor mctx) generalizing boundIds iface ds loc)

-- `voArgs` is the ids-only `[]` for an all-bare residual and the whole vector for a
-- mixed one: the same split `declaredOblOne` makes between its own arm and
-- `declaredOblMixed`, so the OBLIGATION channel's readers (`substVecOblArgs`,
-- `dedupVecObls`) see, for each shape, precisely the shape they
-- have always seen from the declared channel.  Every residual that reached a `VecObl`
-- before this change is all-bare by construction (it came through `boundTyvarIds`), so
-- its entry is byte-identical; the mixed entries are the ones #1905 adds.
-- The argument vector the DICT channel consumes (the constraint-args table) is the third
-- component of the triple and is unaffected by this projection.
keepBoundResidual : (IfaceRef, List Int, List Mono) -> VecObl
keepBoundResidual (iface, ids, args) =
  VecObl { voIface = iface, voIds = ids, voArgs = residualOblArgs ids args }

-- #1937: the test is not `listLen ids == listLen args`.  `declaredOblArgId` contributes
-- one id per bound leaf, so a STRUCTURED argument makes equal lengths not mean
-- "every position is a bare tyvar": `Conv (Wrap a) b` has two ids for two arguments and
-- would take the ids-only `[]` arm — instantiating through `substMonos o.voIds` to the goal `Conv a b`,
-- i.e. silently DROPPING the `Wrap`.  Ask the structural question directly instead:
-- every position a bare tyvar, and each of them one of [ids] (a bare variable the
-- scheme does not quantify contributes no id, and the ids-only arm would drop it).
residualOblArgs : List Int -> List Mono -> List Mono
residualOblArgs ids args
  | allList isBareTyvarMono args && listLen ids == listLen args = []
  | otherwise = args

-- The names a declaration's bodies read that no binder inside the declaration
-- binds: a clause's, impl method's or `prop`'s own parameters, and every `where`,
-- `let`, lambda, arm, guard and `do` binder in the body, are not references
-- (`freeEVars`).  The declaration's own name is not bound here: it is a top-level name.
export
declRefNames : Decl -> List String
declRefNames (DAttrib _ d) = declRefNames d
declRefNames (DFunDef _ _ ps body _ _) = clauseRefs (ps, body)
declRefNames (DProp _ _ params _ body) =
  freeEVars (namesToSet (propParamNamesTc params) omEmpty) body []
declRefNames (DTest _ _ _ body) = freeEVars omEmpty body []
declRefNames (DLetGroup _ binds) = freeEach (freeLetBindEVars omEmpty) binds []
declRefNames (DImpl { methods, ... }) = flatMap implMethodEVars methods
declRefNames (DInterface { methods, ... }) = flatMap ifaceMethodEVars methods
declRefNames _ = []

implMethodEVars : ImplMethod -> List String
implMethodEVars (ImplMethod _ ps body) = clauseRefs (ps, body)

ifaceMethodEVars : IfaceMethod -> List String
ifaceMethodEVars (IfaceMethod _ _ d _) = match d
  Some (MethodDefault clauses) => groupRefs (map funClausePair clauses)
  None => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false) (mem "mapWithIndex" false) (mem "reverse" false) (mem "sortBy" false) (mem "zip" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "dynFor" false) (mem "OblProjection" true) (mem "GoalReach" true) (mem "BindingRole" true) (mem "BuiltinClass" true) (mem "Predicate" true) (mem "Provenance" true) (mem "RecDictApp" true) (mem "UObligation" true) (mem "ConstraintReg" false) (mem "DeclEnvModule" false) (mem "DynCtx" false) (mem "GoalPayload" true) (mem "GoalWindow" false) (mem "GraphCtx" false) (mem "HeldWrittenGoal" true) (mem "ImplRow" true) (mem "InstRef" true) (mem "ModuleCtx" false) (mem "Obligation" false) (mem "ReqStep" true) (mem "ReqWalk" false) (mem "ScopedMember" false) (mem "SigVars" false) (mem "SiteKind" true) (mem "siteFor" false) (mem "TcEnv" false) (mem "ReqStep" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "oncePerVars" false) (mem "boundTyvarIds" false) (mem "cohApply" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "declaredOblArgOk" false) (mem "dedupI" false) (mem "hasDupI" false) (mem "headsUnifier" false) (mem "isBareTyvarMono" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "oblArgKey" false) (mem "oblArgKeyNaming" false) (mem "patVarsListTc" false) (mem "patVarsTc" false) (mem "propParamNamesTc" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "sigCellsOf" false) (mem "sigTvarIds" false) (mem "tyvarId" false) (mem "tyVarNames" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "annotTooGeneralMsg" false) (mem "openedGoalMsg" false) (mem "groundedSigVarMsg" false) (mem "letRecNonFunctionMsg" false) (mem "localCyclicValueMsg" false) (mem "escapedSigVarsMsg" false) (mem "contextOverExpansiveMsg" false) (mem "mainContextMsg" false) (mem "sigOverExpansiveMsg" false) (mem "sigTooGeneralMsg" false) (mem "siblingSharedSigVarMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAtIfSome" false) (mem "wLive" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "ceLookupAt" false) (mem "ceRowOrd" false) (mem "envAlphaLets" false) (mem "extendLocalVar" false) (mem "foldFunClauses" false) (mem "funClausePair" false) (mem "ieRowIface" false) (mem "ieRowInst" false) (mem "ieRowOrd" false) (mem "ieRowTys" false) (mem "ieRowsOwnedBy" false) (mem "ifaceTabKey" false) (mem "implMethodNameTc" false) (mem "lookupCtorIdent" false) (mem "namesToSet" false) (mem "originMethodName" false) (mem "seedAlphaLets" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "boundaryOwnsOpen" false) (mem "ppTypeHere" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorOnceAt" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authvarId" false) (mem "authvarLevel" false) (mem "authvarName" false) (mem "isClosedLevel" false) (mem "Authority" true) (mem "Authvar" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "escapedVariables" false) (mem "freeGenVars" false) (mem "poisonVars" false) (mem "generalizeBindingDeclared" false) (mem "lowerAuthLevels" false) (mem "monoUnboundVarLevels" false) (mem "lowerRowLevels" false) (mem "lowerToCurrent" false) (mem "quantifiesNothing" false) (mem "unify" false) (mem "unifyInto" false) (mem "wantAuthorityWith" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false) (mem "sigConstraintsOf" false) (mem "writtenTypeRecovers" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "constraintNameMonos" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "goalGivenAt" false) (mem "lookupPredicateSlots" false) (mem "predicateSlotKnownArgs" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "determinedGoalInstance" false) (mem "freshRowHeadsTvs" false) (mem "openRowReqMatch" false) (mem "goalCandidates" false) (mem "goalIsProjection" false) (mem "goalReach" false) (mem "goalRows" false) (mem "occurrenceParamMonos" false) (mem "rowHeadMatches" false) (mem "selectedRowReqMatch" false) (mem "reqWalkEnter" false) (mem "reqWalkSeed" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "determineByUniqueInstance" false) (mem "equateGoalIndices" false) (mem "determinePrerequisite" false) (mem "goalVarsAllHeld" false) (mem "goalWindowOf" false) (mem "posedByLocalUses" false) (mem "goalsSince" false) (mem "isLocalAbsName" false) (mem "localSourceName" false) (mem "methodReturnArgs" false) (mem "recDictAppEntry" false) (mem "reqToObligation" false) (mem "uOblArgs" false) (mem "noteWalkGoalFollowed" false) (mem "solvedReusably" false) (mem "walkGoalFollowed" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "goalPredsOver" false) (mem "handOffPartialVars" false) (mem "joinedVars" false) (mem "predsLeftOver" false) (mem "residualBoundPreds" false) (mem "uncarriedVars" false) (mem "undeterminedGoalExempt" false) (mem "prerequisiteOnWalk" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "ownIndices" false) (mem "quantifyCarriedIndices" false) (mem "scopeRolesOf" false) (mem "LeftIndices" true))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "clausesAt" false) (mem "clausesOf" false) (mem "evOrdinal" false))))
(DUse false (UseGroup ("types" "tc_init") ((mem "InitViolation" true) (mem "localCycles" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "ctorHeadShaped" false) (mem "isSyntacticValue" false) (mem "valueReferences" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "constraintTakesSlot" false) (mem "Arm" true) (mem "BinderId" true) (mem "Constraint" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" true) (mem "MethodDefault" true) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "Require" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "firstTyLoc" false) (mem "identModule" false) (mem "letBindName" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "effvarId" false) (mem "EffRow" true) (mem "Effvar" false) (mem "effrowNorm" false) (mem "pureRow" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "ScopeRoles" true))))
(DUse false (UseGroup ("types" "superclass") ((mem "SuperNode" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lenKey" false) (mem "listLen" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig false "idSetInsertAll" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "idSetInsertAll" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "idSetInsertAll" ((PCons (PVar "i") (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "idSetInsertAll") (EVar "rest")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "m"))))
(DTypeSig true "isNonexpansive" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isNonexpansive" ((PVar "env") (PVar "e")) (EApp (EApp (EVar "isSyntacticValue") (EApp (EVar "isDeclaredCtorHead") (EVar "env"))) (EVar "e")))
(DTypeSig false "isDeclaredCtorHead" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isDeclaredCtorHead" ((PVar "env") (PVar "ident") (PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "Ref"))) (EApp (EVar "ctorHeadShaped") (EVar "name"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EVar "ident")) (EVar "name")))))
(DData Public "GoalMarks" () ((variant "GoalMarks" (ConNamed (field "gmGoals" (TyCon "Int")) (field "gmObls" (TyCon "Int")) (field "gmCalls" (TyCon "Int"))))) ())
(DData Public "Obstacle" () ((variant "ExpansiveForm" (ConPos)) (variant "EvaluatedReference" (ConPos (TyCon "String"))) (variant "RunWithoutDictionary" (ConPos))) ())
(DTypeSig false "valueObstacle" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Obstacle"))))))))
(DFunDef false "valueObstacle" ((PVar "env") (PVar "marks") (PVar "abstracts") (PVar "t") (PVar "bodies")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "isNonexpansive") (EVar "env"))) (EVar "bodies"))) (EApp (EVar "Some") (EVar "ExpansiveForm")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "filterList") (EVar "takesEvidence")) (EApp (EApp (EVar "flatMap") (EVar "valueReferences")) (EVar "bodies"))) (arm (PList) () (EVar "None")) (arm PWild ((GBool (EApp (EApp (EVar "quantifiesNothing") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "t")))) (EVar "None")) (arm (PVar "refs") () (EBlock (DoLet false false (PVar "goals") (EApp (EApp (EVar "goalsByNodeSince") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "marks") "gmGoals"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "refIsValue") (EVar "env")) (EVar "goals")) (EVar "e"))))) (EVar "refs")) (arm (PCons (PVar "e") PWild) ((GBool (EApp (EVar "not") (EApp (EVar "abstracts") (ELit LUnit))))) (EApp (EVar "Some") (EApp (EVar "EvaluatedReference") (EApp (EVar "referenceText") (EVar "e"))))) (arm PWild () (EVar "None"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "referenceText" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "referenceText" ((PCon "EMethodAt" (PVar "name") PWild PWild)) (EVar "name"))
(DFunDef false "referenceText" ((PCon "EDictAt" (PVar "name") PWild PWild)) (EApp (EVar "localSourceName") (EVar "name")))
(DFunDef false "referenceText" ((PCon "ENumLit" (PVar "n") PWild (PLit (LString "")))) (EApp (EVar "intToString") (EVar "n")))
(DFunDef false "referenceText" ((PCon "ENumLit" PWild PWild (PVar "written"))) (EVar "written"))
(DFunDef false "referenceText" ((PCon "EWideLit" PWild PWild PWild (PVar "written"))) (EVar "written"))
(DFunDef false "referenceText" (PWild) (ELit (LString "it")))
(DTypeSig false "takesEvidence" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "takesEvidence" ((PCon "EVar" PWild)) (EVar "False"))
(DFunDef false "takesEvidence" ((PCon "ERef" PWild PWild)) (EVar "False"))
(DFunDef false "takesEvidence" (PWild) (EVar "True"))
(DTypeSig true "localIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))))))
(DFunDef false "localIsValue" ((PVar "env") (PVar "marks") (PVar "name") (PVar "bid") (PVar "t") (PVar "evaluated") (PVar "bodies")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "abstracts") (ELam (PWild) (EBinOp "&&" (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EApp (EApp (EVar "abstractsOverOwn") (EVar "mctx")) (EVar "marks")) (EVar "t"))))) (DoLet false false (PVar "isValueForm") (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "valueObstacle") (EVar "env")) (EVar "marks")) (EVar "abstracts")) (EVar "t")) (EVar "bodies")))) (DoLet false false (PVar "performs") (EApp (EApp (EVar "anyList") (EVar "rowMayPerform")) (EVar "evaluated"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EVar "isValueForm") (EVar "performs")) (EApp (EVar "not") (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EVar "t")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "performingLocals")) (EBinOp "::" (ETuple (EVar "bid") (EApp (EVar "localSourceName") (EVar "name"))) (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "performingLocals")))) (ELit LUnit))) (DoExpr (EBinOp "&&" (EVar "isValueForm") (EApp (EVar "not") (EVar "performs"))))))
(DTypeSig false "rowMayPerform" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowMayPerform" ((PVar "row")) (EMatch (EApp (EVar "effrowNorm") (EVar "row")) (arm (PCon "EffRow" (PList) (PCon "None")) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "abstractsOverOwn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "abstractsOverOwn" ((PVar "mctx") (PVar "marks") (PVar "t")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "dedupI") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t")))) (DoExpr (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "predsLeftOver") (EVar "mctx")) (EVar "own")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls"))))))
(DTypeSig false "memberAbstracts" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "ScopedMember") (TyCon "Bool")))))
(DFunDef false "memberAbstracts" ((PVar "mctx") (PVar "marks") (PVar "member")) (EIf (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EApp (EVar "any") (ELam ((PVar "ty")) (EApp (EVar "isNonEmptyL") (EApp (EVar "slotConstraintsOf") (EVar "ty"))))) (EApp (EApp (EVar "declaredTypeOf") (EVar "mctx")) (EFieldAccess (EVar "member") "smName"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "abstractsOverOwn") (EVar "mctx")) (EVar "marks")) (EFieldAccess (EVar "member") "smMono")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "goalsByNodeSince" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Obligation"))))))
(DFunDef false "goalsByNodeSince" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "o")) (EBlock (DoLet false false (PVar "node") (EApp (EVar "evOrdinal") (EFieldAccess (EVar "o") "oNode"))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "node")) (EBinOp "::" (EVar "o") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "node")) (EVar "acc"))))) (EVar "acc")))))) (EVar "IdMap.empty")) (EApp (EApp (EVar "goalsSince") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mark"))))
(DTypeSig false "refIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Obligation"))) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "refIsValue" ((PVar "env") (PVar "goals") (PVar "e")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "goalsAt") (ELam ((PVar "ev")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "evOrdinal") (EVar "ev"))) (EVar "goals"))))) (DoExpr (EMatch (EVar "e") (arm (PCon "ENumLit" PWild (PVar "ev") PWild) () (EApp (EApp (EVar "allList") (EApp (EVar "literalGoalIsValue") (EVar "mctx"))) (EApp (EVar "goalsAt") (EVar "ev")))) (arm (PCon "EWideLit" PWild PWild (PVar "ev") PWild) () (EApp (EApp (EVar "allList") (EApp (EVar "literalGoalIsValue") (EVar "mctx"))) (EApp (EVar "goalsAt") (EVar "ev")))) (arm (PCon "EMethodAt" (PVar "name") PWild (PVar "ev")) () (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "methodGoalIsValue") (EVar "mctx")) (EVar "name"))) (EApp (EVar "goalsAt") (EVar "ev")))) (arm (PCon "EDictAt" (PVar "name") (PVar "ref") (PVar "ev")) () (EApp (EApp (EVar "allList") (EApp (EApp (EApp (EVar "dictGoalIsValue") (EVar "env")) (EVar "name")) (EVar "ref"))) (EApp (EVar "goalsAt") (EVar "ev")))) (arm PWild () (EVar "False"))))))
(DTypeSig false "goalIsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "goalIsOpen" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EApp (EVar "allList") (ELam ((PVar "arg")) (EBinOp "&&" (EApp (EVar "isBareTyvarMono") (EVar "arg")) (EApp (EVar "not") (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EVar "arg")))))) (EVar "args"))) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "literalGoalIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Obligation") (TyCon "Bool"))))
(DFunDef false "literalGoalIsValue" ((PVar "mctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" PWild PWild (PCon "SKNumReturn" (PVar "predicate") PWild)) () (EBlock (DoLet false false (PVar "args") (EFieldAccess (EVar "predicate") "predicateArguments")) (DoExpr (EBinOp "||" (EApp (EApp (EVar "allList") (EApp (EVar "quantifiesNothing") (EVar "mctx"))) (EVar "args")) (EApp (EApp (EApp (EVar "goalIsOpen") (EVar "mctx")) (EFieldAccess (EVar "predicate") "predicateInterface")) (EVar "args")))))) (arm PWild () (EVar "True"))))
(DTypeSig false "methodGoalIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Obligation") (TyCon "Bool")))))
(DFunDef false "methodGoalIsValue" ((PVar "mctx") (PVar "name") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" PWild PWild (PCon "SKReturn" PWild (PVar "occurrence"))) () (EApp (EApp (EApp (EApp (EVar "methodAtIsValue") (EVar "mctx")) (EVar "name")) (EVar "occurrence")) (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "occurrence")) (EListLit)))) (arm (PCon "GPSite" PWild PWild (PCon "SKArg" PWild (PVar "occurrence") (PVar "omitted"))) () (EApp (EApp (EApp (EApp (EVar "methodAtIsValue") (EVar "mctx")) (EVar "name")) (EVar "occurrence")) (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "occurrence")) (EVar "omitted")))) (arm (PCon "GPSite" PWild PWild (PCon "SKExactReturn" PWild (PVar "request"))) () (EApp (EApp (EApp (EApp (EVar "methodAtIsValue") (EVar "mctx")) (EVar "name")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EApp (EApp (EVar "methodReturnArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "request")))) (arm (PCon "GPSite" PWild PWild (PCon "SKAdmittedReturn" PWild PWild (PVar "occurrence"))) () (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EVar "occurrence"))) (arm PWild () (EVar "False"))))
(DTypeSig false "methodAtIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Bool"))))))
(DFunDef false "methodAtIsValue" ((PVar "mctx") (PVar "name") (PVar "occurrence") (PVar "args")) (EBinOp "||" (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EVar "occurrence")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "iface")) (EApp (EApp (EVar "$core.andThen") (EVar "args")) (ELam ((PVar "goal")) (EApp (EVar "Some") (EBinOp "||" (EApp (EApp (EApp (EVar "goalIsOpen") (EVar "mctx")) (EVar "iface")) (EVar "goal")) (EApp (EApp (EApp (EApp (EVar "instanceMethodIsValue") (EVar "mctx")) (EVar "name")) (EVar "iface")) (EVar "goal")))))))))))
(DTypeSig false "instanceMethodIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "instanceMethodIsValue" ((PVar "mctx") (PVar "name") (PVar "iface") (PVar "goal")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "matchedInstance") (EVar "mctx")) (EVar "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "goal")))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "instanceMethodClauses") (EVar "mctx")) (EVar "row")) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "name")))) (ELam ((PVar "clauses")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "clausesDenoteValue") (EVar "mctx")) (EVar "omEmpty")) (EApp (EVar "fst") (EVar "clauses"))) (EApp (EVar "snd") (EVar "clauses"))))))))))
(DTypeSig false "matchedInstance" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow"))))))
(DFunDef false "matchedInstance" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rigidIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "omEmpty"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EVar "goalReach") (EVar "args")) (EVar "candidates")) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EVar "rowHeadMatches") (EVar "args")) (EVar "row")))) (EApp (EVar "Some") (EVar "row"))) (arm PWild () (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))))))
(DTypeSig false "instanceMethodClauses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "instanceMethodClauses" ((PVar "mctx") (PVar "row") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "declaringModule") (EVar "mctx")) (EApp (EVar "ieRowOrd") (EVar "row")))) (ELam ((PVar "home")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "implRowMethods") (EVar "mctx")) (EVar "home")) (EVar "row"))) (ELam ((PVar "methods")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "implMethodNameTc") (EVar "m")) (EVar "name")))) (EVar "methods")) (arm (PList) () (EApp (EApp (EApp (EVar "defaultMethodClauses") (EVar "mctx")) (EVar "row")) (EVar "name"))) (arm (PVar "own") () (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "home") "demId") (EApp (EApp (EVar "map") (ELam ((PCon "ImplMethod" PWild (PVar "pats") (PVar "e"))) (ETuple (EVar "pats") (EVar "e")))) (EVar "own")))))))))))
(DTypeSig false "declaringModule" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "DeclEnvModule")))))
(DFunDef false "declaringModule" ((PVar "mctx") (PVar "ord")) (EApp (EApp (EVar "find") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "demOrd") (EVar "ord")))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deModules")))
(DTypeSig false "implRowMethods" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvModule") (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplMethod")))))))
(DFunDef false "implRowMethods" ((PVar "mctx") (PVar "home") (PVar "row")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "ieRowsOwnedBy") (EFieldAccess (EVar "home") "demOrd")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deImpls"))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "find") (ELam ((PVar "p")) (EApp (EApp (EVar "sameInstance") (EApp (EVar "ieRowInst") (EApp (EVar "fst") (EVar "p")))) (EApp (EVar "ieRowInst") (EVar "row"))))) (EApp (EApp (EVar "zip") (EVar "rows")) (EApp (EApp (EVar "flatMap") (EVar "implDeclMethods")) (EApp (EApp (EVar "map") (EVar "bareDecl")) (EFieldAccess (EVar "home") "demDecls")))))))))
(DTypeSig false "sameInstance" (TyFun (TyCon "InstRef") (TyFun (TyCon "InstRef") (TyCon "Bool"))))
(DFunDef false "sameInstance" ((PCon "InstRef" PWild PWild (PVar "seqA")) (PCon "InstRef" PWild PWild (PVar "seqB"))) (EBinOp "==" (EVar "seqA") (EVar "seqB")))
(DTypeSig false "implDeclMethods" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ImplMethod")))))
(DFunDef false "implDeclMethods" ((PRec "DImpl" ((rf "methods" None) (rf "reqs" PWild)) true)) (EListLit (EVar "methods")))
(DFunDef false "implDeclMethods" (PWild) (EListLit))
(DTypeSig false "defaultMethodClauses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "defaultMethodClauses" ((PVar "mctx") (PVar "row") (PVar "name")) (ELet false (PVar "iface") (EApp (EVar "ieRowIface") (EVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EApp (EVar "ieRowOrd") (EVar "row"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deIfaces"))) (ELam ((PVar "declared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "declaringModule") (EVar "mctx")) (EApp (EVar "ceRowOrd") (EVar "declared")))) (ELam ((PVar "home")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findMap") (EApp (EApp (EVar "ifaceDefault") (EFieldAccess (EVar "iface") "irName")) (EVar "name"))) (EApp (EApp (EVar "map") (EVar "bareDecl")) (EFieldAccess (EVar "home") "demDecls")))) (ELam ((PVar "clauses")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "home") "demId") (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses"))))))))))))
(DTypeSig false "bareDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "bareDecl") (EVar "d")))
(DFunDef false "bareDecl" ((PVar "d")) (EVar "d"))
(DTypeSig false "ifaceDefault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "FunClause")))))))
(DFunDef false "ifaceDefault" ((PVar "iface") (PVar "name") (PRec "DInterface" ((rf "name" (PVar "n")) (rf "methods" None)) true)) (EIf (EBinOp "==" (EVar "n") (EVar "iface")) (EApp (EApp (EVar "findMap") (EApp (EVar "methodDefault") (EVar "name"))) (EVar "methods")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "ifaceDefault" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "methodDefault" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "FunClause"))))))
(DFunDef false "methodDefault" ((PVar "name") (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "clauses")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "methodDefault" (PWild PWild) (EVar "None"))
(DTypeSig false "clausesDenoteValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyCon "Bool"))))))
(DFunDef false "clausesDenoteValue" ((PVar "mctx") (PVar "seen") (PVar "mid") (PVar "clauses")) (ELetGroup ((lgb "denotes" (clause ((PTuple (PList) (PVar "rhs"))) (EBinOp "&&" (EApp (EApp (EVar "isSyntacticValue") (ELam (PWild) (EApp (EApp (EVar "declaredCtorIn") (EVar "mctx")) (EVar "mid")))) (EVar "rhs")) (EApp (EApp (EVar "allList") (EApp (EApp (EApp (EVar "declaredRefIsValue") (EVar "mctx")) (EVar "seen")) (EVar "mid"))) (EApp (EVar "valueReferences") (EVar "rhs"))))) (clause (PWild) (EVar "True")))) (EApp (EApp (EVar "allList") (EVar "denotes")) (EVar "clauses"))))
(DTypeSig false "declaredCtorIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "declaredCtorIn" ((PVar "mctx") (PVar "mid") (PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "Ref"))) (EApp (EVar "ctorHeadShaped") (EVar "name"))) (EApp (EApp (EVar "any") (ELam ((PVar "ms")) (EApp (EVar "isSome") (EApp (EApp (EApp (EFieldAccess (EVar "ms") "msNamespace") (EVar "mid")) (EVar "NsCtor")) (EVar "name"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value"))))
(DTypeSig false "declaredRefIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))))
(DFunDef false "declaredRefIsValue" ((PVar "mctx") (PVar "seen") PWild (PCon "ERef" PWild (PCon "Global" (PVar "i")))) (EApp (EApp (EApp (EVar "identIsValue") (EVar "mctx")) (EVar "seen")) (EVar "i")))
(DFunDef false "declaredRefIsValue" ((PVar "mctx") (PVar "seen") (PVar "mid") (PCon "EVar" (PVar "name"))) (EBlock (DoLet false false (PVar "ref") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value")) (ELam ((PVar "ms")) (EApp (EApp (EFieldAccess (EVar "ms") "msReference") (EVar "mid")) (EVar "name"))))) (DoExpr (EMatch (EVar "ref") (arm (PCon "Some" (PCon "Global" (PVar "i"))) () (EApp (EApp (EApp (EVar "identIsValue") (EVar "mctx")) (EVar "seen")) (EVar "i"))) (arm PWild () (EVar "False"))))))
(DFunDef false "declaredRefIsValue" ((PVar "mctx") PWild PWild (PCon "ENumLit" PWild PWild PWild)) (EApp (EVar "literalsHaveClosedTypes") (EVar "mctx")))
(DFunDef false "declaredRefIsValue" ((PVar "mctx") PWild PWild (PCon "EWideLit" PWild PWild PWild PWild)) (EApp (EVar "literalsHaveClosedTypes") (EVar "mctx")))
(DFunDef false "declaredRefIsValue" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "literalsHaveClosedTypes" (TyFun (TyCon "ModuleCtx") (TyCon "Bool")))
(DFunDef false "literalsHaveClosedTypes" ((PVar "mctx")) (EApp (EApp (EVar "allList") (ELam ((PVar "row")) (EApp (EApp (EVar "allList") (EVar "isTypeName")) (EApp (EVar "ieRowTys") (EVar "row"))))) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EApp (EApp (EVar "builtinIfaceRef") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum"))) (EListLit))))
(DTypeSig false "isTypeName" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isTypeName" ((PRec "TyCon" ((rf "tyConName" PWild)) false)) (EVar "True"))
(DFunDef false "isTypeName" (PWild) (EVar "False"))
(DTypeSig false "identIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Ident") (TyCon "Bool")))))
(DFunDef false "identIsValue" ((PVar "_mctx") PWild (PCon "Ident" (PCon "NsCtor") PWild PWild)) (EVar "True"))
(DFunDef false "identIsValue" ((PVar "mctx") (PVar "seen") (PAs "i" (PCon "Ident" (PCon "NsValue") PWild (PVar "name")))) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "identModule") (EVar "i"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "home") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deOrdIndex"))) (ELam ((PVar "ord")) (EApp (EApp (EVar "declaringModule") (EVar "mctx")) (EVar "ord"))))) (DoExpr (EMatch (EVar "home") (arm (PCon "None") () (EBinOp "==" (EVar "mid") (ELit (LString "runtime")))) (arm (PCon "Some" (PVar "m")) ((GBool (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EVar "declaresUnconstrained") (EVar "name")) (EApp (EVar "bareDecl") (EVar "d"))))) (EFieldAccess (EVar "m") "demDecls")))) (EVar "True")) (arm (PCon "Some" (PVar "m")) () (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "clausesNamed") (EVar "name")) (EFieldAccess (EVar "m") "demDecls"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen"))) (EApp (EVar "isNonEmptyL") (EVar "clauses"))) (EApp (EApp (EApp (EApp (EVar "clausesDenoteValue") (EVar "mctx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (EFieldAccess (EVar "m") "demId")) (EVar "clauses"))))))))))
(DFunDef false "identIsValue" ((PVar "_mctx") PWild PWild) (EVar "False"))
(DTypeSig false "clausesNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesNamed" ((PVar "name") (PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") (PVar "pats") (PVar "body") (PVar "rest")) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "::" (ETuple (EVar "pats") (EVar "body")) (EVar "rest")) (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig false "declaresUnconstrained" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declaresUnconstrained" ((PVar "name") (PCon "DTypeSig" PWild (PVar "n") (PVar "ty") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "isEmptyL") (EApp (EVar "sigConstraintsOf") (EVar "ty")))))
(DFunDef false "declaresUnconstrained" ((PVar "name") (PCon "DExtern" (PVar "d"))) (EBinOp "==" (EFieldAccess (EVar "d") "edName") (EVar "name")))
(DFunDef false "declaresUnconstrained" (PWild PWild) (EVar "False"))
(DTypeSig false "dictGoalIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyFun (TyCon "Obligation") (TyCon "Bool"))))))
(DFunDef false "dictGoalIsValue" ((PVar "env") (PVar "name") (PVar "ref") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPDictApp" (PVar "app")) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "app") "pdaMonos")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "app") "pdaIfaces")) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "iface") (PVar "args"))) (EApp (EApp (EApp (EVar "goalIsOpen") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "app") "pdaIfaces")) (EFieldAccess (EVar "app") "pdaArgVecs"))))) (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EFieldAccess (EVar "app") "pdaOccurrence"))) (EApp (EApp (EApp (EVar "calleeIsValue") (EVar "env")) (EVar "name")) (EVar "ref")))))) (arm PWild () (EVar "True"))))
(DTypeSig false "calleeIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Bool")))))
(DFunDef false "calleeIsValue" ((PVar "env") (PVar "name") (PVar "ref")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EApp (EVar "envAlphaLets") (EVar "env"))) (arm (PCon "Some" (PCon "ALet" (PVar "rhs"))) () (EBinOp "&&" (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "takesEvidence")) (EApp (EVar "valueReferences") (EVar "rhs")))))) (arm (PCon "Some" (PCon "AParam")) () (EVar "True")) (arm PWild () (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EVar "ref") (arm (PCon "Global" (PVar "i")) () (EApp (EApp (EApp (EVar "identIsValue") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "omEmpty")) (EVar "i"))) (arm (PCon "Local" PWild) () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "genBindingRestricted" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))))
(DFunDef false "genBindingRestricted" ((PVar "dyn") (PVar "declared") (PVar "residual") (PVar "isValue") (PVar "force") (PVar "t")) (EIf (EVar "isValue") (EApp (EApp (EApp (EApp (EApp (EVar "generalizeBindingDeclared") (EVar "dyn")) (EVar "declared")) (EVar "residual")) (EVar "force")) (EVar "t")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "keepOneType") (EVar "dyn")) (EVar "force")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EFieldAccess (EVar "r") "arLower"))) (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EFieldAccess (EVar "r") "arUpper"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wantAuthorityWith") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EVar "r") "arExact")) (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper")))))) (EVar "residual"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EListLit)) (EListLit)) (EListLit)) (EListLit)) (EVar "force")) (EVar "t")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "genLocalBinding" (TyFun (TyCon "DynCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyCon "Scheme")))))))
(DFunDef false "genLocalBinding" ((PVar "dyn") (PVar "marks") (PVar "residual") (PVar "isValue") (PVar "t")) (EBlock (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EVar "dyn")) (EVar "IdMap.empty")) (EVar "residual")) (EVar "isValue")) (EVar "pureRow")) (EVar "t"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "quantifyGoalVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "marks")) (EListLit (EVar "sch"))) (arm (PList (PVar "quantified")) () (EVar "quantified")) (arm PWild () (EVar "sch"))))))
(DTypeSig true "quantifyGoalVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "quantifyGoalVars" ((PVar "mctx") (PVar "marks") (PVar "schemes")) (EMatch (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "schemeIds")) (EVar "schemes"))) (arm (PList) () (EVar "schemes")) (arm (PVar "typedIds") () (EMatch (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "marks") "gmCalls"))) (arm (PList) () (EVar "schemes")) (arm (PVar "goals") () (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EVar "idSetInsertAll") (EVar "typedIds")) (EVar "IdMap.empty"))) (DoLet false false (PVar "shared") (EApp (EApp (EVar "idSetInsertAll") (EApp (EVar "sharedSchemeIds") (EVar "schemes"))) (EVar "IdMap.empty"))) (DoLet false false (PVar "own") (EMatch (EApp (EApp (EApp (EApp (EVar "openGoals") (EVar "mctx")) (EVar "typed")) (EVar "shared")) (EVar "goals")) (arm (PList) () (EListLit)) (arm (PVar "found") () (EApp (EApp (EVar "mergeAlike") (EVar "mctx")) (EApp (EVar "anchoredComponents") (EVar "found")))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "schemes") (EApp (EVar "quantifyingPartners") (EApp (EApp (EApp (EApp (EVar "partnerGoals") (EVar "mctx")) (EVar "typed")) (EVar "shared")) (EVar "goals")))) (EApp (EVar "map") (EApp (EVar "quantifyingToo") (EVar "own")))) (EApp (EApp (EVar "quantifyCarriedIndices") (EVar "mctx")) (EVar "goals"))))))))))
(DTypeSig false "partnerGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "partnerGoals" ((PVar "mctx") (PVar "typed") (PVar "shared") (PVar "goals")) (EBlock (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false true (PVar "varsOf") (ELam ((PVar "o")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "flatMap") (EVar "monoUnboundVarLevels")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EApp (EVar "filterList") (ELam ((PVar "v")) (EBinOp ">" (EApp (EVar "snd") (EVar "v")) (EVar "level"))))) (EApp (EVar "map") (EVar "fst"))) (EVar "dedupI")))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "ids")) (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "typed")))) (EVar "ids")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "shared"))))) (EVar "ids"))))) (EApp (EApp (EVar "map") (EVar "varsOf")) (EVar "goals"))))))
(DTypeSig false "quantifyingPartners" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Scheme")))))
(DFunDef false "quantifyingPartners" ((PList) (PVar "schemes")) (EVar "schemes"))
(DFunDef false "quantifyingPartners" ((PVar "goals") (PVar "schemes")) (EBlock (DoLet false false (PVar "goalsAt") (EApp (EApp (EApp (EVar "fold") (EVar "fileGoalVars")) (EVar "IdMap.empty")) (EVar "goals"))) (DoLet false true (PVar "joinedTo") (ELam ((PVar "i")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "goalsAt")))))) (DoLet false true (PVar "joined") (ELam ((PVar "sch")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "joinedVars") (EVar "joinedTo")) (EApp (EApp (EVar "idSetInsertAll") (EVar "own")) (EVar "IdMap.empty"))) (EVar "own"))) (DoExpr (EApp (EApp (EVar "quantifyingToo") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "own"))))) (EVar "reached"))) (EVar "sch")))))) (DoExpr (EApp (EApp (EVar "map") (EVar "joined")) (EVar "schemes")))))
(DTypeSig false "fileGoalVars" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "fileGoalVars" ((PVar "at") (PVar "ids")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EBinOp "::" (EVar "ids") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "m"))))) (EVar "m")))) (EVar "at")) (EVar "ids")))
(DTypeSig false "quantifyingToo" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Scheme") (TyCon "Scheme"))))
(DFunDef false "quantifyingToo" ((PVar "own") (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "kept") (PVar "force") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EBinOp "++" (EVar "ids") (EVar "own"))) (EVar "rows")) (EVar "auths")) (EVar "kept")) (EVar "force")) (EVar "body")))
(DTypeSig false "sharedSchemeIds" (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "sharedSchemeIds" ((PList)) (EListLit))
(DFunDef false "sharedSchemeIds" ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "sch")) (EMatch (ETuple (EVar "ids") (EApp (EVar "schemeIds") (EVar "sch"))) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple PWild (PVar "own")) () (EBlock (DoLet false false (PVar "quantified") (EApp (EApp (EVar "idSetInsertAll") (EVar "own")) (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "quantified")))) (EVar "ids")))))))) (EApp (EVar "schemeIds") (EVar "first"))) (EVar "rest")))
(DData Private "OpenVar" () ((variant "OpenType" (ConPos (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (variant "OpenRow" (ConPos (TyApp (TyCon "Ref") (TyCon "Effvar")))) (variant "OpenAuth" (ConPos (TyApp (TyCon "Ref") (TyCon "Authvar"))))) ())
(DTypeSig false "openMono" (TyFun (TyCon "OpenVar") (TyCon "Mono")))
(DFunDef false "openMono" ((PCon "OpenType" (PVar "c"))) (EApp (EVar "TVar") (EVar "c")))
(DFunDef false "openMono" ((PCon "OpenRow" (PVar "c"))) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "c")))))
(DFunDef false "openMono" ((PCon "OpenAuth" (PVar "c"))) (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "c"))))
(DTypeSig false "openVarKey" (TyFun (TyCon "OpenVar") (TyCon "Int")))
(DFunDef false "openVarKey" ((PCon "OpenType" (PVar "c"))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "tyvarId") (EVar "c"))))
(DFunDef false "openVarKey" ((PCon "OpenRow" (PVar "c"))) (EApp (EVar "indexVarKey") (EApp (EVar "effvarId") (EVar "c"))))
(DFunDef false "openVarKey" ((PCon "OpenAuth" (PVar "c"))) (EApp (EVar "indexVarKey") (EApp (EVar "authvarId") (EVar "c"))))
(DTypeSig false "indexVarKey" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "indexVarKey" ((PVar "id")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "id")) (ELit (LInt 1))))
(DData Private "OpenGoal" () ((variant "OpenGoal" (ConNamed (field "ogIface" (TyCon "IfaceRef")) (field "ogArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "ogOpen" (TyApp (TyCon "List") (TyCon "OpenVar"))) (field "ogAnchored" (TyCon "Bool")) (field "ogPartial" (TyCon "Bool"))))) ())
(DTypeSig false "openGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "OpenGoal")))))))
(DFunDef false "openGoals" ((PVar "mctx") (PVar "typed") (PVar "shared") (PVar "goals")) (EBlock (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "taken") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (DoLet false true (PVar "isOpen") (ELam ((PVar "c")) (EMatch (EUnOp "!" (EVar "c")) (arm (PCon "Unbound" (PVar "id") (PVar "owner")) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "owner") (EVar "level")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "typed")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "taken"))))) (arm (PCon "Link" PWild) () (EVar "False"))))) (DoLet false true (PVar "openGoal") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false true (PVar "isPartial") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "c"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "typed")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "shared")))))))) (DoLet false false (PVar "indices") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "level")) (EVar "args"))) (DoExpr (EMatch (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "OpenType")) (EApp (EApp (EVar "filterList") (EVar "isOpen")) (EVar "cells"))) (EApp (EApp (EVar "map") (EVar "OpenRow")) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "indices") "liRows")))) (EApp (EApp (EVar "map") (EVar "OpenAuth")) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "indices") "liAuths")))) (arm (PList) () (EListLit)) (arm (PVar "open") () (EListLit (ERecordCreate "OpenGoal" ((fa "ogIface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "ogArgs" (EVar "args")) (fa "ogOpen" (EVar "open")) (fa "ogAnchored" (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "c"))) (EVar "shared")))) (EVar "cells"))) (fa "ogPartial" (EApp (EApp (EVar "anyList") (EVar "isPartial")) (EVar "cells")))))))))))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EVar "openGoal")) (EVar "goals")) (arm (PList) () (EListLit)) (arm (PVar "found") () (EBlock (DoLet false false (PVar "judgedHere") (EApp (EApp (EVar "idSetInsertAll") (EApp (EApp (EVar "flatMap") (ELam ((PVar "h")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "h") "hwGoal")) (EApp (EVar "flatMap") (EVar "monoUnboundIds"))) (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s"))))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef") "value"))) (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "openVarKey") (EVar "c"))) (EVar "judgedHere"))))) (EFieldAccess (EVar "g") "ogOpen")) (arm (PList) () (EListLit)) (arm (PVar "open") () (EListLit (ERecordUpdate (EVar "g") ((fa "ogOpen" (EVar "open"))))))))) (EVar "found")))))))))
(DData Private "OpenGoalGraph" () ((variant "OpenGoalGraph" (ConNamed (field "ggGoals" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "OpenGoal"))) (field "ggAt" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))) ())
(DTypeSig false "anchoredComponents" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenGoal")))))
(DFunDef false "anchoredComponents" ((PVar "goals")) (EBlock (DoLet false false (PVar "placed") (EApp (EVar "indexed") (EVar "goals"))) (DoLet false false (PVar "graph") (ERecordCreate "OpenGoalGraph" ((fa "ggGoals" (EApp (EVar "IdMap.fromList") (EVar "placed"))) (fa "ggAt" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "at") (PTuple (PVar "i") (PVar "g"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "openVarKey") (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m"))))) (EVar "m")))))) (EVar "at")) (EFieldAccess (EVar "g") "ogOpen")))) (EVar "IdMap.empty")) (EVar "placed")))))) (DoLet false true (PVar "componentAt") (ELam ((PTuple (PVar "seen") (PVar "found"))) (ELam ((PTuple (PVar "i") PWild)) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "seen")) (ETuple (EVar "seen") (EVar "found")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EVar "IdMap.empty")) (EVar "IdMap.empty")) (EListLit (EVar "i")))) (DoLet false false (PVar "component") (EApp (EApp (EVar "filterMap") (ELam ((PVar "j")) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EFieldAccess (EVar "graph") "ggGoals")))) (EApp (EVar "IdMap.keys") (EVar "reached")))) (DoExpr (ETuple (EApp (EApp (EVar "idSetInsertAll") (EApp (EVar "IdMap.keys") (EVar "reached"))) (EVar "seen")) (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogAnchored"))) (EVar "component")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogPartial"))) (EVar "component")))) (EBinOp "::" (EVar "component") (EVar "found")) (EVar "found"))))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "componentAt")) (ETuple (EVar "IdMap.empty") (EListLit))) (EVar "placed")))))))
(DTypeSig false "reachedGoals" (TyFun (TyCon "OpenGoalGraph") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "reachedGoals" (PWild (PVar "goals") PWild (PList)) (EVar "goals"))
(DFunDef false "reachedGoals" ((PVar "graph") (PVar "goals") (PVar "vars") (PCons (PVar "i") (PVar "rest"))) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EVar "goals")) (EVar "vars")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "optionOr") (EListLit)) (EBinOp "|>" (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "graph") "ggGoals")) (EApp (EVar "map") (ELam ((PVar "g")) (EApp (EApp (EVar "map") (EVar "openVarKey")) (EFieldAccess (EVar "g") "ogOpen"))))))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "v")) (EVar "vars"))))) (EApp (EVar "dedupI") (EVar "ids")))) (DoLet false false (PVar "next") (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "v")) (EFieldAccess (EVar "graph") "ggAt"))))) (EVar "fresh"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "goals"))) (EApp (EApp (EVar "idSetInsertAll") (EVar "fresh")) (EVar "vars"))) (EBinOp "++" (EVar "next") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergeAlike" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenGoal"))) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "mergeAlike" ((PVar "mctx") (PVar "components")) (EBlock (DoLet false true (PVar "keep") (ELam ((PTuple (PVar "seen") (PVar "kept"))) (ELam ((PVar "component")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "openCellsOf") (EVar "component"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "componentKey") (EVar "component")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")) (arm (PCon "Some" (PVar "same")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EApp (EVar "openMono") (EVar "a"))) (EApp (EVar "openMono") (EVar "b"))))) (EApp (EApp (EVar "zip") (EVar "cells")) (EVar "same")))) (DoExpr (ETuple (EVar "seen") (EVar "kept"))))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "cells")) (EVar "seen")) (EBinOp "::" (EVar "cells") (EVar "kept")))))))))) (DoLet false false (PTuple PWild (PVar "kept")) (EApp (EApp (EApp (EVar "fold") (EVar "keep")) (ETuple (EVar "omEmpty") (EListLit))) (EVar "components"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "flatMap") (EBinOp "<<" (EVar "monoUnboundIds") (EVar "openMono")))) (EApp (EVar "reverse") (EVar "kept"))))))
(DTypeSig false "openCellsOf" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyApp (TyCon "List") (TyCon "OpenVar"))))
(DFunDef false "openCellsOf" ((PVar "component")) (EBlock (DoLet false true (PVar "add") (ELam ((PTuple (PVar "seen") (PVar "cells"))) (ELam ((PVar "c")) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "openVarKey") (EVar "c"))) (EVar "seen")) (ETuple (EVar "seen") (EVar "cells")) (ETuple (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "openVarKey") (EVar "c"))) (ELit LUnit)) (EVar "seen")) (EBinOp "::" (EVar "c") (EVar "cells"))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "add")) (ETuple (EVar "IdMap.empty") (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogOpen"))) (EVar "component"))))))))
(DTypeSig false "componentKey" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyFun (TyApp (TyCon "List") (TyCon "OpenVar")) (TyCon "String"))))
(DFunDef false "componentKey" ((PVar "component") (PVar "cells")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "c"))) (ETuple (EApp (EVar "openVarKey") (EVar "c")) (EVar "i")))) (EApp (EVar "indexed") (EVar "cells"))))) (DoLet false true (PVar "nameAt") (ELam ((PVar "keyOf")) (ELam ((PVar "id")) (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "keyOf") (EVar "id"))) (EVar "places")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (ELit (LString "o")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "intToString") (EVar "id"))))))) (DoLet false false (PVar "argKey") (EApp (EApp (EVar "oblArgKeyNaming") (EApp (EVar "nameAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s"))))) (EApp (EVar "nameAt") (EVar "indexVarKey")))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EFieldAccess (EVar "g") "ogIface") "irOrigin")) (EFieldAccess (EFieldAccess (EVar "g") "ogIface") "irName"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "argKey")) (EFieldAccess (EVar "g") "ogArgs"))))) (ELit (LString ""))))) (EVar "component"))))))
(DTypeSig false "keepOneType" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "keepOneType" ((PVar "dyn") (PVar "force") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EVar "force")))))
(DTypeSig true "exprLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "exprLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "exprLoc" ((PCon "EDoOrigin" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "exprLoc" (PWild) (EVar "None"))
(DTypeSig false "constraintArgVarName" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "constraintArgVarName" ((PCon "TyVar" (PVar "v"))) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "constraintArgVarName" (PWild) (EVar "None"))
(DTypeSig true "checkRecursiveValue" (TyFun (TyCon "DynCtx") (TyFun (TyCon "BindingSummary") (TyCon "Unit"))))
(DFunDef false "checkRecursiveValue" ((PVar "dyn") (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EFieldAccess (EVar "owned") "bsRecursiveValue")) (EFieldAccess (EVar "owned") "bsValue")))
(DTypeSig true "checkAnnotTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "checkAnnotTooGeneral" ((PVar "mctx") (PVar "ty") (PVar "resolved")) (EBlock (DoLet false false (PVar "ids") (EApp (EVar "sigTvarIds") (EVar "resolved"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "listLen") (EVar "ids")) (EApp (EVar "listLen") (EVar "resolved"))) (EApp (EVar "hasDupI") (EVar "ids"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "annotTooGeneralMsg") (EVar "ty"))) (ELit LUnit)))))
(DTypeSig true "letGroupComponents" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "LetBind")))))
(DFunDef false "letGroupComponents" ((PVar "binds")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (DoLet false false (PTuple PWild (PVar "indexed")) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "i") (PVar "rows")) (PVar "b")) (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "letBindName") (EVar "b"))) (ETuple (EVar "i") (EVar "b"))) (EVar "rows"))))) (ETuple (ELit (LInt 0)) (EVar "omEmpty"))) (EVar "binds"))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "indexed")) (EApp (EVar "listLen") (EVar "names"))) (EListLit (EVar "binds")) (EBlock (DoLet false false (PVar "grouped") (EApp (EApp (EVar "omMapValues") (ELam ((PTuple PWild (PCon "LetBind" PWild (PVar "clauses") PWild PWild))) (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses")))) (EVar "indexed"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "component")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "indexed")) (arm (PCon "Some" (PVar "row")) () (EListLit (EVar "row"))) (arm (PCon "None") () (EListLit))))) (EVar "component"))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EVar "rows"))))))) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EApp (EApp (EVar "depGraphMap") (EVar "names")) (EVar "grouped"))))))))))
(DTypeSig true "isSyntacticLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSyntacticLambda" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "checkLetRecDecls" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkLetRecDecls" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkLetRecDecls" ((PVar "mctx") (PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "checkLetBinds") (EVar "mctx")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "checkLetRecDecls") (EVar "mctx")) (EVar "rest")))))
(DFunDef false "checkLetRecDecls" ((PVar "mctx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "checkLetRecDecls") (EVar "mctx")) (EVar "rest")))
(DTypeSig false "checkLetBinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit"))))
(DFunDef false "checkLetBinds" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkLetBinds" ((PVar "mctx") (PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkLetBind") (EVar "mctx")) (EVar "name")) (EVar "clauses"))) (DoExpr (EApp (EApp (EVar "checkLetBinds") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkLetBind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit")))))
(DFunDef false "checkLetBind" ((PVar "mctx") (PVar "name") (PVar "clauses")) (EIf (EApp (EApp (EVar "allList") (EVar "clauseIsNonFunction")) (EVar "clauses")) (EApp (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "clausesSpanLoc") (EVar "clauses"))) (EVar "mctx"))) (EVar "TNonrecValueLet")) (EApp (EVar "letRecNonFunctionMsg") (EVar "name"))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "clauseIsNonFunction" (TyFun (TyCon "FunClause") (TyCon "Bool")))
(DFunDef false "clauseIsNonFunction" ((PCon "FunClause" (PList) (PVar "rhs"))) (EApp (EVar "not") (EApp (EVar "isSyntacticLambda") (EVar "rhs"))))
(DFunDef false "clauseIsNonFunction" ((PCon "FunClause" PWild PWild)) (EVar "False"))
(DTypeSig true "checkRecBindNonFunction" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "checkRecBindNonFunction" ((PVar "mctx") (PVar "name") (PVar "e")) (EIf (EApp (EVar "isSyntacticLambda") (EVar "e")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TNonrecValueLet")) (EApp (EVar "exprLoc") (EVar "e"))) (EApp (EVar "letRecNonFunctionMsg") (EVar "name"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "checkLetGroupCycles" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit"))))
(DFunDef false "checkLetGroupCycles" ((PVar "mctx") (PVar "binds")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "letBindIsValue")) (EVar "binds"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "localCycles") (EVar "binds")) (arm (PList) () (ELit LUnit)) (arm (PVar "violations") () (EBlock (DoLet false false (PVar "locs") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "letBindLoc")) (EVar "binds"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "reportLocalCycle") (EVar "mctx")) (EVar "locs"))) (EVar "violations")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "letBindIsValue" (TyFun (TyCon "LetBind") (TyCon "Bool")))
(DFunDef false "letBindIsValue" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (EVar "clauseIsNonFunction")) (EVar "clauses")))
(DTypeSig false "letBindLoc" (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "letBindLoc" ((PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild)) (ETuple (EVar "name") (EApp (EVar "clausesSpanLoc") (EVar "clauses"))))
(DTypeSig false "reportLocalCycle" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "InitViolation") (TyCon "Unit")))))
(DFunDef false "reportLocalCycle" ((PVar "mctx") (PVar "locs") (PCon "CyclicValue" (PVar "name") (PVar "path") PWild)) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TNonrecValueLet")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "locs")))) (EApp (EApp (EVar "localCyclicValueMsg") (EVar "name")) (EVar "path"))))
(DFunDef false "reportLocalCycle" (PWild PWild (PCon "ImpureValue" PWild PWild PWild)) (ELit LUnit))
(DTypeSig false "clausesSpanLoc" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "clausesSpanLoc" ((PList)) (EVar "None"))
(DFunDef false "clausesSpanLoc" ((PCons (PCon "FunClause" PWild (PVar "rhs")) PWild)) (EApp (EVar "exprSpanLoc") (EVar "rhs")))
(DTypeSig true "groupNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "groupNames" ((PList) PWild) (EListLit))
(DFunDef false "groupNames" ((PCons (PTuple (PVar "n") PWild) (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "groupNames") (EVar "rest")) (EVar "seen"))) (arm (PCon "None") () (EBinOp "::" (EVar "n") (EApp (EApp (EVar "groupNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))))))
(DTypeSig true "letBindGeneralizes" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary"))) (TyTuple (TyCon "Bool") (TyCon "Mono")))))
(DFunDef false "letBindGeneralizes" ((PVar "env") (PTuple (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PTuple PWild (PVar "summary")))) (ETuple (EApp (EApp (EVar "clausesAreValue") (EVar "env")) (EVar "clauses")) (EFieldAccess (EVar "summary") "bsValue")))
(DTypeSig true "generalizeGroup" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Scheme")))) (TyCon "TcEnv")))))))
(DFunDef false "generalizeGroup" ((PVar "env") (PVar "marks") (PVar "residuals") (PVar "evaluated") (PVar "members")) (EBlock (DoLet false false (PVar "judged") (EApp (EApp (EVar "map") (EApp (EApp (EVar "judgeLetBind") (EVar "env")) (EVar "marks"))) (EApp (EApp (EVar "zip") (EVar "evaluated")) (EVar "members")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "mono") (PVar "isVal"))) (EIf (EApp (EVar "not") (EVar "isVal")) (EApp (EApp (EApp (EVar "keepOneType") (EFieldAccess (EVar "env") "teDyn")) (EVar "pureRow")) (EVar "mono")) (ELit LUnit)))) (EVar "judged"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild PWild (PVar "isVal"))) (EApp (EVar "not") (EVar "isVal")))) (EVar "judged")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffPartialVars") (EVar "mctx")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "mono") PWild)) (EVar "mono"))) (EVar "judged"))) (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "marks") "gmCalls")))))) (ELit LUnit))) (DoLet false false (PVar "schemes") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "index") (PTuple PWild (PVar "mono") (PVar "isVal"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EFieldAccess (EVar "env") "teDyn")) (EVar "IdMap.empty")) (EApp (EApp (EVar "residualsOf") (EVar "index")) (EVar "residuals"))) (EVar "isVal")) (EVar "pureRow")) (EVar "mono")))) (EVar "judged"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "bind") (PVar "sch"))) (EApp (EApp (EApp (EVar "bindGeneralized") (EVar "acc")) (EVar "bind")) (EVar "sch")))) (EVar "env")) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "members"))) (EApp (EApp (EApp (EVar "quantifyGoalVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EVar "schemes")))))))
(DTypeSig false "judgeLetBind" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyTuple (TyCon "EffRow") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Scheme")))) (TyTuple (TyCon "LetBind") (TyCon "Mono") (TyCon "Bool"))))))
(DFunDef false "judgeLetBind" ((PVar "env") (PVar "marks") (PTuple (PVar "evaluated") (PTuple (PAs "bind" (PCon "LetBind" (PVar "name") (PVar "clauses") PWild (PVar "bid"))) (PTuple PWild (PVar "sch"))))) (EBlock (DoLet false false (PVar "mono") (EApp (EVar "schemeMono") (EVar "sch"))) (DoExpr (ETuple (EVar "bind") (EVar "mono") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EVar "marks")) (EVar "name")) (EVar "bid")) (EVar "mono")) (EListLit (EVar "evaluated"))) (EApp (EVar "zeroParamBodies") (EVar "clauses")))))))
(DTypeSig false "bindGeneralized" (TyFun (TyCon "TcEnv") (TyFun (TyCon "LetBind") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "bindGeneralized" ((PVar "env") (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "sch")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "name")) (EVar "sch"))) (DoExpr (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PList) (PVar "rhs"))) () (EApp (EApp (EApp (EVar "seedAlphaLets") (EVar "bound")) (EVar "name")) (EVar "rhs"))) (arm PWild () (EVar "bound"))))))
(DTypeSig false "zeroParamBodies" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "zeroParamBodies" ((PVar "clauses")) (EApp (EVar "memberBodies") (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses"))))
(DTypeSig false "memberBodies" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "memberBodies" ((PVar "clauses")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "fst") (EVar "c"))) (EListLit (EApp (EVar "snd") (EVar "c"))) (EListLit)))) (EVar "clauses")))
(DTypeSig false "clausesAreValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Bool"))))
(DFunDef false "clausesAreValue" ((PVar "env") (PVar "clauses")) (EApp (EApp (EVar "allList") (EApp (EVar "clauseIsValue") (EVar "env"))) (EVar "clauses")))
(DTypeSig false "clauseIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "FunClause") (TyCon "Bool"))))
(DFunDef false "clauseIsValue" ((PVar "env") (PCon "FunClause" (PList) (PVar "rhs"))) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")))
(DFunDef false "clauseIsValue" ((PVar "_env") (PCon "FunClause" PWild PWild)) (EVar "True"))
(DData Private "RequireWalk" () ((variant "RequireWalk" (ConNamed (field "rwRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rwLive" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rwUnselected" (TyCon "Bool")) (field "rwEnter" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))))) ())
(DTypeSig false "requireGoalsBelow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RequireWalk") (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "requireGoalsBelow" ((PVar "mctx") (PRec "RequireWalk" ((rf "rwRigid" (PVar "rigidIds")) (rf "rwLive" (PVar "liveIds")) (rf "rwUnselected" None) (rf "rwEnter" None)) false) (PTuple (PVar "o") (PVar "walk"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "parentIds") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "goalVarsAllHeld") (EVar "rigidIds")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (EVar "parentIds")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))))) (EListLit) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "reach") (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "ReachMany") (EApp (EApp (EVar "goalReach") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "rows"))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "ReachOne" (PVar "row")) () (EBlock (DoLet false false (PVar "goalsOf") (ELam ((PVar "ids") (PVar "subst") (PVar "reqs")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "req")) (EApp (EApp (EVar "flatMap") (EApp (EVar "rwEnter") (EVar "walk"))) (EApp (EApp (EApp (EVar "requireGoalAt") (EVar "o")) (EVar "ids")) (EApp (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst")) (EVar "req")))))) (EVar "reqs")))) (DoLet false false (PVar "selected") (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "openRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row"))) (arm (PVar "found") () (EVar "found")))) (DoExpr (EMatch (EVar "selected") (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EApp (EVar "goalsOf") (EVar "parentIds")) (EVar "subst")) (EVar "reqs"))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EVar "rwUnselected")))) (EListLit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "unifiedRowReqs") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "fresh") (PVar "reqs"))) () (EApp (EApp (EApp (EVar "goalsOf") (EBinOp "++" (EVar "parentIds") (EVar "fresh"))) (EVar "subst")) (EVar "reqs"))) (arm (PCon "None") () (EListLit)))))))) (arm PWild () (EListLit)))))))))
(DTypeSig false "unifiedRowReqs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Require")))))))))
(DFunDef false "unifiedRowReqs" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PAs "row" (PCon "ImplRow" PWild PWild PWild PWild (PVar "reqs") PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "tvs") (PVar "heads")) (EApp (EApp (EVar "freshRowHeadsTvs") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "goalIds") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EVar "args")) (EVar "heads"))) (ELam ((PVar "scratch")) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "b")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "b"))) (EVar "goalIds"))) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EApp (EVar "fst") (EVar "b")))))) (EUnOp "!" (EVar "scratch"))) (EBlock (DoLet false false (PVar "sigCells") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "map") (ELam ((PVar "nv")) (ETuple (EApp (EVar "fst") (EVar "nv")) (EApp (EApp (EVar "unrigidSig") (EVar "sigCells")) (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "snd") (EVar "nv"))))))) (EVar "tvs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "bound") (EApp (EApp (EVar "flatMap") (ELam ((PVar "nv")) (EApp (EVar "monoUnboundIds") (EApp (EVar "snd") (EVar "nv"))))) (EVar "bound")) (EVar "reqs"))))) (EVar "None")))))))
(DTypeSig false "requireGoalAt" (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "requireGoalAt" ((PVar "o") (PVar "parentIds") (PTuple (PVar "iface") (PVar "args"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "parentIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EIf (EVar "otherwise") (EListLit (ERecordCreate "UObligation" ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EVar "args"))))) (fa "originId" (EFieldAccess (EVar "o") "originId")) (fa "prov" (EFieldAccess (EVar "o") "prov")) (fa "loc" (EFieldAccess (EVar "o") "loc")) (fa "uoScope" (EFieldAccess (EVar "o") "uoScope")) (fa "oblProj" (EVar "OpProjected"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "groupCallGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "groupCallGoals" ((PVar "mctx") (PVar "spanOf") (PVar "o")) (EApp (EApp (EVar "flatMap") (ELam ((PCon "RecDictApp" PWild (PVar "callee") (PVar "encl") PWild (PVar "scope") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (ERecordCreate "UObligation" ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EVar "slot") "psIface")) (fa "args" (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "slot") "psArgs")))))) (fa "originId" (ELit (LInt 0))) (fa "prov" (EVar "PCallSlot")) (fa "loc" (EApp (EVar "spanOf") (EVar "encl"))) (fa "uoScope" (EVar "scope")) (fa "oblProj" (EVar "OpProjected")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupPredicateSlots") (EVar "callee")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")))))) (EApp (EVar "recDictAppEntry") (EVar "o"))))
(DTypeSig true "nestedRequireGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "nestedRequireGoals" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "obls")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "goalsBelow") (EVar "mctx")) (ERecordCreate "RequireWalk" ((fa "rwRigid" (EVar "rigidIds")) (fa "rwLive" (EVar "liveIds")) (fa "rwUnselected" (EVar "True")) (fa "rwEnter" (EApp (EVar "prerequisiteOnWalk") (EVar "mctx")))))) (EVar "obls"))))
(DTypeSig false "goalsBelow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RequireWalk") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "goalsBelow" ((PVar "mctx") (PVar "how") (PVar "obls")) (ELetGroup ((lgb "levelsBelowSeed" (clause ((PVar "o")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EApp (EVar "levelsBelow") (ETuple (EVar "o") (EVar "walk"))))))) (lgb "levelsBelow" (clause ((PVar "goal")) (EApp (EApp (EApp (EVar "foldRight") (EVar "mergeLevels")) (EListLit)) (EApp (EApp (EVar "map") (EVar "levelsFrom")) (EApp (EApp (EApp (EVar "followRequireGoal") (EVar "mctx")) (EVar "how")) (EVar "goal")))))) (lgb "levelsFrom" (clause ((PTuple (PVar "o") (PVar "walk"))) (EIf (EApp (EApp (EApp (EVar "walkGoalFollowed") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EListLit (ETuple (EVar "o") (EVar "walk"))) (EApp (EVar "levelsBelow") (ETuple (EVar "o") (EVar "walk")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EApp (EApp (EVar "foldRight") (EVar "mergeLevels")) (EListLit)) (EApp (EApp (EVar "map") (EVar "levelsBelowSeed")) (EVar "obls"))))))
(DTypeSig true "determineGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "determineGoals" ((PVar "mctx") (PVar "unownedIds") (PVar "quantified") (PVar "obls")) (ELetGroup ((lgb "sweep" (clause ((PLit LUnit)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "determineByUniqueInstance") (EVar "mctx")) (EVar "unownedIds")) (EVar "obls"))) (DoLet false false (PVar "owner") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "uncarried") (EApp (EApp (EApp (EApp (EVar "uncarriedVars") (EVar "mctx")) (EVar "owner")) (EVar "quantified")) (EVar "obls"))) (DoLet false false (PVar "typedIds") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "uncarried"))))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "quantified")))) (DoLet false false (PVar "rigidIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "typedIds"))) (EVar "unownedIds"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "openPrerequisites") (EVar "mctx")) (EVar "rigidIds")) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "below") () (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EBinOp "++" (EVar "obls") (EVar "below")))) (DoLet false false (PVar "ends") (EApp (EApp (EVar "requiresEnd") (EVar "mctx")) (EVar "rigidIds"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "determineBelow") (EVar "mctx")) (EVar "rigidIds")) (EListLit (EVar "window"))) (EVar "ends")) (EVar "below")) (EApp (EVar "sweep") (ELit LUnit)) (ELit LUnit))))))))))) (EBlock (DoExpr (EApp (EVar "sweep") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "equateGoalIndices") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "obls"))))))
(DTypeSig false "determineBelow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyFun (TyCon "UObligation") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Bool")))))))
(DFunDef false "determineBelow" ((PVar "mctx") (PVar "rigidIds") (PVar "outer") (PVar "endsBelow")) (ELetGroup ((lgb "level" (clause (PWild PWild (PVar "changed") (PList)) (EVar "changed")) (clause ((PVar "windows") (PVar "ends") (PVar "changed") (PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "now") (EApp (EApp (EApp (EApp (EApp (EVar "determinePrerequisite") (EVar "mctx")) (EVar "rigidIds")) (EVar "windows")) (ELam (PWild) (EApp (EVar "ends") (EVar "o")))) (EVar "o"))) (DoExpr (EIf (EVar "now") (EApp (EApp (EVar "descend") (EVar "windows")) (EApp (EApp (EApp (EVar "openPrerequisites") (EVar "mctx")) (EVar "rigidIds")) (EListLit (EVar "o")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "level") (EVar "windows")) (EVar "ends")) (EBinOp "||" (EVar "now") (EVar "changed"))) (EVar "rest")))))) (lgb "descend" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "windows") (PVar "below")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "below"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "level") (EBinOp "::" (EVar "window") (EVar "windows"))) (ELam (PWild) (EVar "True"))) (EVar "False")) (EVar "below"))) (DoExpr (ELit LUnit)))))) (EApp (EApp (EApp (EVar "level") (EVar "outer")) (EVar "endsBelow")) (EVar "False"))))
(DTypeSig false "openPrerequisites" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "openPrerequisites" ((PVar "mctx") (PVar "rigidIds") (PVar "obls")) (EBlock (DoLet false true (PVar "argsOf") (ELam ((PVar "o")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false true (PVar "isOpen") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EVar "argsOf") (EVar "o"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "goalVarsAllHeld") (EVar "rigidIds")) (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EVar "isOpen")) (EVar "obls")) (arm (PList) () (EListLit)) (arm (PVar "open") () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "goalsBelow") (EVar "mctx")) (ERecordCreate "RequireWalk" ((fa "rwRigid" (EVar "rigidIds")) (fa "rwLive" (EVar "omEmpty")) (fa "rwUnselected" (EVar "False")) (fa "rwEnter" (ELam ((PVar "walk") (PVar "g")) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EVar "argsOf") (EVar "g"))) (arm (PCon "ReqOn" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm PWild () (EListLit)))))))) (EVar "open")) (EApp (EVar "map") (EVar "fst"))) (EApp (EVar "filterList") (EVar "isOpen"))))))))
(DTypeSig false "requiresEnd" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyCon "Bool")))))
(DFunDef false "requiresEnd" ((PVar "mctx") (PVar "rigidIds") (PVar "o")) (EBlock (DoLet false false (PVar "cut") (EApp (EVar "Ref") (EVar "False"))) (DoLet false true (PVar "enter") (ELam ((PVar "walk")) (ELam ((PVar "g")) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "g"))) (arm (PCon "ReqOn" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cut")) (EVar "True"))) (DoExpr (EListLit)))))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "goalsBelow") (EVar "mctx")) (ERecordCreate "RequireWalk" ((fa "rwRigid" (EVar "rigidIds")) (fa "rwLive" (EVar "omEmpty")) (fa "rwUnselected" (EVar "True")) (fa "rwEnter" (EVar "enter"))))) (EListLit (EVar "o")))) (DoExpr (EApp (EVar "not") (EUnOp "!" (EVar "cut"))))))
(DTypeSig false "mergeLevels" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "mergeLevels" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeLevels" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeLevels" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "::" (EBinOp "++" (EVar "x") (EVar "y")) (EApp (EApp (EVar "mergeLevels") (EVar "xs")) (EVar "ys"))))
(DTypeSig false "followRequireGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RequireWalk") (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "followRequireGoal" ((PVar "mctx") (PVar "how") (PTuple (PVar "o") (PVar "walk"))) (EBlock (DoLet false false (PTuple (PVar "reusable") (PVar "below")) (EApp (EApp (EApp (EVar "solvedReusably") (EVar "mctx")) (ELam ((PVar "goals")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EVar "g"))))) (EVar "goals")))) (ELam (PWild) (EApp (EApp (EApp (EVar "requireGoalsBelow") (EVar "mctx")) (EVar "how")) (ETuple (EVar "o") (EVar "walk")))))) (DoExpr (EIf (EVar "reusable") (EApp (EApp (EApp (EVar "noteWalkGoalFollowed") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (ELit LUnit))) (DoExpr (EVar "below"))))
(DTypeSig false "uOblGoalArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "uOblGoalArgs" ((PVar "gctx") (PVar "o")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))
(DTypeSig true "allEVars" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allEVars" ((PCon "EVar" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "allEVars" ((PCon "ERef" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "allEVars" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "allEVars" ((PCon "EDictAt" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "allEVars" ((PCon "ELit" PWild)) (EListLit))
(DFunDef false "allEVars" ((PCon "EApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "f")) (EApp (EVar "allEVars") (EVar "x"))))
(DFunDef false "allEVars" ((PCon "ELam" PWild (PVar "b"))) (EApp (EVar "allEVars") (EVar "b")))
(DFunDef false "allEVars" ((PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e1")) (EApp (EVar "allEVars") (EVar "e2"))))
(DFunDef false "allEVars" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "letBindEVars")) (EVar "binds")) (EApp (EVar "allEVars") (EVar "body"))))
(DFunDef false "allEVars" ((PCon "EMatch" (PVar "e") (PVar "arms"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EApp (EVar "flatMap") (EVar "armEVars")) (EVar "arms"))))
(DFunDef false "allEVars" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "allEVars") (EVar "c")) (EApp (EVar "allEVars") (EVar "t"))) (EApp (EVar "allEVars") (EVar "e"))))
(DFunDef false "allEVars" ((PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild)) (EBinOp "++" (EApp (EVar "allEVars") (EVar "l")) (EApp (EVar "allEVars") (EVar "r"))))
(DFunDef false "allEVars" ((PCon "EUnOp" PWild (PVar "e") PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EBinOp "::" (EVar "op") (EBinOp "++" (EApp (EVar "allEVars") (EVar "l")) (EApp (EVar "allEVars") (EVar "r")))))
(DFunDef false "allEVars" ((PCon "EFieldAccess" (PVar "e") PWild PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "ERangeList" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "allEVars") (EVar "a")) (EApp (EVar "allEVars") (EVar "b"))))
(DFunDef false "allEVars" ((PCon "ERangeArray" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "allEVars") (EVar "a")) (EApp (EVar "allEVars") (EVar "b"))))
(DFunDef false "allEVars" ((PCon "ESlice" (PVar "e") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EVar "allEVars") (EVar "a"))) (EApp (EVar "allEVars") (EVar "b"))))
(DFunDef false "allEVars" ((PCon "EIndex" (PVar "e") (PVar "i"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EVar "allEVars") (EVar "i"))))
(DFunDef false "allEVars" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "doStmtEVars")) (EVar "stmts")))
(DFunDef false "allEVars" ((PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignEVars")) (EVar "fs")))
(DFunDef false "allEVars" ((PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignEVars")) (EVar "fs"))))
(DFunDef false "allEVars" ((PCon "EVariantUpdate" PWild PWild (PVar "e") (PVar "fs"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EApp (EVar "flatMap") (EVar "fieldAssignEVars")) (EVar "fs"))))
(DFunDef false "allEVars" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EAsPat" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EVar "flatMap") (EVar "kvEVars")) (EVar "kvs")))
(DFunDef false "allEVars" ((PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EVar "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "doStmtEVars")) (EVar "stmts")))
(DFunDef false "allEVars" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "flatMap") (EVar "interpEVars")) (EVar "parts")))
(DFunDef false "allEVars" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "flatMap") (EVar "guardArmEVars")) (EVar "arms")))
(DFunDef false "allEVars" ((PCon "ESection" (PVar "s"))) (EApp (EVar "sectionEVars") (EVar "s")))
(DFunDef false "allEVars" ((POr (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "kvEVars" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "kvEVars" ((PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "k")) (EApp (EVar "allEVars") (EVar "v"))))
(DTypeSig false "interpEVars" (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "interpEVars" ((PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "interpEVars" ((PCon "InterpExpr" (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "guardArmEVars" (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardArmEVars" ((PCon "GuardArm" (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardEVars")) (EVar "guards")) (EApp (EVar "allEVars") (EVar "body"))))
(DTypeSig false "sectionEVars" (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sectionEVars" ((PCon "SecBare" (PVar "op") PWild)) (EListLit (EVar "op")))
(DFunDef false "sectionEVars" ((PCon "SecRight" (PVar "op") (PVar "e") PWild)) (EBinOp "::" (EVar "op") (EApp (EVar "allEVars") (EVar "e"))))
(DFunDef false "sectionEVars" ((PCon "SecLeft" (PVar "e") (PVar "op") PWild)) (EBinOp "::" (EVar "op") (EApp (EVar "allEVars") (EVar "e"))))
(DTypeSig false "letBindEVars" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "letBindEVars" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (EVar "funClauseEVars")) (EVar "clauses")))
(DTypeSig false "funClauseEVars" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "funClauseEVars" ((PCon "FunClause" PWild (PVar "body"))) (EApp (EVar "allEVars") (EVar "body")))
(DTypeSig false "armEVars" (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armEVars" ((PCon "Arm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "guardEVars")) (EVar "guards")) (EApp (EVar "allEVars") (EVar "body"))))
(DTypeSig false "guardEVars" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardEVars" ((PCon "GBool" (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "guardEVars" ((PCon "GBind" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "doStmtEVars" (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doStmtEVars" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "doStmtEVars" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "doStmtEVars" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "doStmtEVars" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "fieldAssignEVars" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldAssignEVars" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "freeEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EVar" (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "x")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERef" (PVar "x") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "x")) (EVar "acc")))
(DFunDef false "freeEVars" (PWild (PCon "EMethodAt" (PVar "n") PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "n") (EVar "acc")))
(DFunDef false "freeEVars" (PWild (PCon "EDictAt" (PVar "n") PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "n") (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "f")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "x")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELam" (PVar "ps") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "b")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELet" PWild (PVar "r") (PVar "p") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "freeEVars") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e1")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "after")) (EVar "e2")) (EVar "acc"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "namesToSet") (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeLetBindEVars") (EVar "inner"))) (EVar "binds")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "inner")) (EVar "body")) (EVar "acc"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EMatch" (PVar "e") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeArmEVars") (EVar "bound"))) (EVar "arms")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "c")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "t")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "l")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "r")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EUnOp" PWild (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "l")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "r")) (EVar "acc")))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EFieldAccess" (PVar "e") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERangeList" (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERangeArray" (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESlice" (PVar "e") (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b")) (EVar "acc")))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EIndex" (PVar "e") (PVar "i")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "i")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EAnnot" (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERecordCreate" PWild PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EVariantUpdate" PWild PWild (PVar "e") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELoc" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EDoOrigin" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EHeadAnnot" (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EAsPat" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeKvEVars") (EVar "bound"))) (EVar "kvs")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeInterpEVars") (EVar "bound"))) (EVar "parts")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeGuardArmEVars") (EVar "bound"))) (EVar "arms")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecBare" (PVar "op") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecLeft" (PVar "e") (PVar "op") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DFunDef false "freeEVars" (PWild (PCon "ELit" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "ENumLit" PWild PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "EWideLit" PWild PWild PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "EDictApp" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "EMethodRef" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "EVarAt" PWild PWild) (PVar "acc")) (EVar "acc"))
(DTypeSig false "freeEach" (TyFun (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeEach" ((PVar "walk") (PVar "xs") (PVar "acc")) (EApp (EApp (EApp (EVar "foldRight") (EVar "walk")) (EVar "acc")) (EVar "xs")))
(DTypeSig false "freeKvEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeKvEVars" ((PVar "bound") (PTuple (PVar "k") (PVar "v")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "k")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "v")) (EVar "acc"))))
(DTypeSig false "freeName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeName" ((PVar "bound") (PVar "x") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound")) (EVar "acc") (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "freeInterpEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InterpPart") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeInterpEVars" (PWild (PCon "InterpStr" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeInterpEVars" ((PVar "bound") (PCon "InterpExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DTypeSig false "freeFieldEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FieldAssign") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeFieldEVars" ((PVar "bound") (PCon "FieldAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DTypeSig false "freeLetBindEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LetBind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeLetBindEVars" ((PVar "bound") (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (ELam ((PVar "c")) (EApp (EApp (EVar "clauseRefsUnder") (EVar "bound")) (EApp (EVar "funClausePair") (EVar "c"))))) (EVar "clauses")) (EVar "acc")))
(DTypeSig false "clauseRefsUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clauseRefsUnder" ((PVar "bound") (PTuple (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "body")) (EVar "acc")))
(DTypeSig false "freeArmEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Arm") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeArmEVars" ((PVar "bound") (PCon "Arm" (PVar "p") (PVar "guards") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "freeGuardsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "guards")) (EVar "body")) (EVar "acc")))
(DTypeSig false "freeGuardArmEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GuardArm") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeGuardArmEVars" ((PVar "bound") (PCon "GuardArm" (PVar "guards") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "freeGuardsEVars") (EVar "bound")) (EVar "guards")) (EVar "body")) (EVar "acc")))
(DTypeSig false "freeGuardsEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "freeGuardsEVars" ((PVar "bound0") (PVar "guards0") (PVar "body") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PVar "bound") (PList)) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "body")) (EVar "acc"))) (clause ((PVar "bound") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")))) (clause ((PVar "bound") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "guards0"))))
(DTypeSig false "freeStmtsEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeStmtsEVars" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "rest")) (EVar "acc"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoLet" PWild (PVar "r") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "freeEVars") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EVar "after")) (EVar "rest")) (EVar "acc"))))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest")) (EVar "acc"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EApp (EApp (EVar "namesToSet") (EListLit (EVar "x"))) (EVar "bound"))) (EVar "rest")) (EVar "acc"))))
(DTypeSig true "depGraphMap" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "depGraphMap" ((PVar "names") (PVar "grouped")) (EApp (EApp (EApp (EApp (EVar "buildAdj") (EVar "names")) (EApp (EApp (EVar "namesToSet") (EVar "names")) (EVar "omEmpty"))) (EVar "grouped")) (EVar "omEmpty")))
(DTypeSig true "groupClauses" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "groupClauses" ((PVar "defs")) (EApp (EApp (EVar "groupClausesGo") (EVar "defs")) (EVar "omEmpty")))
(DTypeSig false "groupClausesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "groupClausesGo" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "groupClausesGo" ((PCons (PTuple (PVar "n") (PVar "c")) (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "groupClausesGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "c") (EApp (EApp (EVar "clausesAt") (EVar "n")) (EVar "m")))) (EVar "m"))))
(DTypeSig false "buildAdj" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "buildAdj" ((PVar "xs0") (PVar "nameSet") (PVar "cbn") (PVar "m0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "m")) (EVar "m")) (clause ((PCons (PVar "n") (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EApp (EVar "depsOf") (EVar "n")) (EVar "nameSet")) (EVar "cbn"))) (EVar "m")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "m0"))))
(DTypeSig false "depsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "depsOf" ((PVar "name") (PVar "nameSet") (PVar "cbn")) (EApp (EApp (EVar "filterNonSelf") (EVar "name")) (EApp (EApp (EVar "keepGroupNames") (EVar "nameSet")) (EApp (EVar "dedup") (EApp (EVar "groupRefs") (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "cbn")))))))
(DTypeSig false "groupRefs" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "groupRefs" ((PVar "clauses")) (EApp (EApp (EVar "flatMap") (EVar "clauseRefs")) (EVar "clauses")))
(DTypeSig false "clauseRefs" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clauseRefs" ((PVar "clause")) (EApp (EApp (EApp (EVar "clauseRefsUnder") (EVar "omEmpty")) (EVar "clause")) (EListLit)))
(DTypeSig false "keepGroupNames" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepGroupNames" ((PVar "nameSet") (PVar "refs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "nameSet")))) (EVar "refs")))
(DTypeSig false "filterNonSelf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "filterNonSelf" ((PVar "name") (PVar "xs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "name")))) (EVar "xs")))
(DTypeSig true "isLetrecGroup" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isLetrecGroup" ((PList)) (EVar "False"))
(DFunDef false "isLetrecGroup" ((PList PWild)) (EVar "False"))
(DFunDef false "isLetrecGroup" (PWild) (EVar "True"))
(DTypeSig true "memberForce" (TyFun (TyCon "ScopedMember") (TyCon "EffRow")))
(DFunDef false "memberForce" ((PVar "member")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EFieldAccess (EVar "member") "smForce")))) (EFieldAccess (EFieldAccess (EVar "member") "smForceBound") "value")))
(DTypeSig false "sigTvMapUnboundIds" (TyFun (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "sigTvMapUnboundIds" ((PTuple PWild PWild (PVar "tvs"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EVar "monoUnboundIds") (EApp (EVar "snd") (EVar "p"))))) (EVar "tvs")))
(DTypeSig true "sccProtectedSignatureIds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "sccProtectedSignatureIds" ((PVar "sigTvMaps")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EVar "sigTvMapUnboundIds")) (EVar "sigTvMaps")))) (EVar "omEmpty")))
(DTypeSig true "sigConstraints" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sigConstraints" ((PVar "ty")) (EApp (EApp (EVar "map") (EVar "constraintTyVars")) (EApp (EVar "slotConstraintsOf") (EVar "ty"))))
(DTypeSig false "slotConstraintsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "slotConstraintsOf" ((PCon "TyConstrained" (PVar "cs") PWild)) (EApp (EApp (EVar "filterList") (EVar "constraintTakesSlot")) (EVar "cs")))
(DFunDef false "slotConstraintsOf" (PWild) (EListLit))
(DTypeSig false "constraintTyVars" (TyFun (TyCon "Constraint") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "constraintTyVars" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "tys")) (rf "constraintOrigin" (PVar "co"))) false)) (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "co")))) (EApp (EVar "tyVarArgNames") (EVar "tys"))))
(DTypeSig false "tyVarArgNames" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyVarArgNames" ((PVar "tys")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "tys"))))
(DTypeSig true "sigConstraintArgTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "sigConstraintArgTys" ((PVar "ty")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EApp (EVar "slotConstraintsOf") (EVar "ty"))))
(DTypeSig true "constraintVarIfaceMonos" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "constraintVarIfaceMonos" ((PVar "constraints") (PVar "tvMap")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "iface") (PVar "names"))) (ETuple (EVar "iface") (EApp (EApp (EVar "constraintNameMonos") (EVar "names")) (EVar "tvMap"))))) (EVar "constraints")))
(DTypeSig true "constraintVarArgMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "constraintVarArgMonos" ((PVar "mctx") (PVar "argLists") (PVar "sigVars") (PVar "tvMap")) (EApp (EApp (EVar "map") (ELam ((PVar "tys")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EVar "tys")))) (EVar "argLists")))
(DTypeSig true "sccSchemes" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "sccSchemes" ((PVar "env") (PVar "_sigs") (PVar "_isLetrec") (PVar "residuals") (PVar "index0") (PVar "verdicts")) (ELetGroup ((lgb "members" (clause () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "member") (PVar "obstacle"))) (ETuple (EVar "member") (EIf (EApp (EApp (EVar "any") (EApp (EVar "rejected") (EVar "member"))) (EVar "obstacle")) (EVar "None") (EVar "obstacle"))))) (EVar "verdicts")))) (lgb "rejected" (clause ((PVar "member") (PVar "obstacle")) (EApp (EApp (EVar "any") (ELam ((PVar "ty")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "overExpansiveMsg") (EVar "member")) (EVar "obstacle")) (EVar "ty"))))) (EApp (EApp (EVar "declaredTypeOf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "member") "smName"))))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "index") (PCons (PTuple (PVar "member") (PVar "obstacle")) (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "isVal") (EApp (EVar "isNone") (EVar "obstacle"))) (DoLet false false (PVar "inferred") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredAuths") "value")) (EApp (EApp (EVar "residualsOf") (EVar "index")) (EVar "residuals"))) (EVar "isVal")) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EVar "member") "smMono"))) (DoLet false false (PVar "published") (EIf (EBinOp "||" (EBinOp "&&" (EVar "isVal") (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "escapedSigVariables") (EVar "env")) (EVar "member")))) (EApp (EApp (EVar "signatureRecovers") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "member"))) (EApp (EApp (EVar "optionOr") (EVar "inferred")) (EApp (EVar "contractSchemeOf") (EVar "member"))) (EVar "inferred"))) (DoExpr (EBinOp "::" (ETuple (EVar "m") (EVar "published")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")))))))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "member") (PVar "obstacle"))) (EIf (EApp (EVar "isSome") (EVar "obstacle")) (EApp (EApp (EApp (EVar "keepOneType") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EVar "member") "smMono")) (ELit LUnit)))) (EVar "members"))) (DoExpr (EApp (EApp (EVar "go") (EVar "index0")) (EVar "members"))))))
(DTypeSig false "contractSchemeOf" (TyFun (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Scheme"))))
(DFunDef false "contractSchemeOf" ((PVar "member")) (EApp (EApp (EVar "map") (ELam ((PVar "binding")) (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsScheme"))) (EFieldAccess (EFieldAccess (EVar "member") "smRecursive") "value")))
(DTypeSig false "signatureRecovers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopedMember") (TyCon "Bool"))))
(DFunDef false "signatureRecovers" ((PVar "mctx") (PVar "member")) (EBinOp "&&" (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EApp (EVar "any") (EApp (EVar "writtenTypeRecovers") (EVar "mctx"))) (EApp (EApp (EVar "declaredTypeOf") (EVar "mctx")) (EFieldAccess (EVar "member") "smName")))))
(DTypeSig true "quantifiableAuthorities" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyCon "ScopeRoles")))))
(DFunDef false "quantifiableAuthorities" ((PVar "env") (PVar "grouped") (PVar "members")) (EApp (EVar "scopeRolesOf") (EApp (EApp (EVar "map") (ELam ((PVar "member")) (ETuple (EApp (EApp (EVar "memberRole") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "member") "smName")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "sigNameSetRef") "value"))) (EApp (EApp (EVar "allList") (EApp (EVar "memberClauseIsValue") (EVar "env"))) (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped")))) (EFieldAccess (EVar "member") "smMono")))) (EVar "members"))))
(DTypeSig false "memberRole" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "BindingRole"))))
(DFunDef false "memberRole" ((PCon "True") PWild) (EVar "RoleDeclared"))
(DFunDef false "memberRole" ((PCon "False") (PCon "True")) (EVar "RoleQuantifies"))
(DFunDef false "memberRole" ((PCon "False") (PCon "False")) (EVar "RoleMonomorphic"))
(DTypeSig true "residualsOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyApp (TyCon "List") (TyCon "AuthResidual")))))
(DFunDef false "residualsOf" ((PVar "index") (PVar "residuals")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "index")) (EVar "residuals"))))
(DTypeSig false "memberClauseIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "memberClauseIsValue" ((PVar "env") (PTuple (PList) (PVar "rhs"))) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")))
(DFunDef false "memberClauseIsValue" ((PVar "_env") (PTuple PWild PWild)) (EVar "True"))
(DTypeSig true "checkSigsOverExpansive" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyCon "Unit"))))
(DFunDef false "checkSigsOverExpansive" ((PVar "env") (PVar "members")) (ELetGroup ((lgb "check" (clause ((PTuple PWild (PCon "None"))) (ELit LUnit)) (clause ((PTuple (PVar "member") (PCon "Some" (PVar "obstacle")))) (EApp (EApp (EVar "each") (ELam ((PVar "ty")) (EApp (EApp (EVar "each") (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TSigOverExpansive"))) (EApp (EApp (EApp (EVar "overExpansiveMsg") (EVar "member")) (EVar "obstacle")) (EVar "ty"))))) (EApp (EApp (EVar "declaredTypeOf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "member") "smName")))))) (EApp (EApp (EVar "each") (EVar "check")) (EVar "members"))))
(DTypeSig false "overExpansiveMsg" (TyFun (TyCon "ScopedMember") (TyFun (TyCon "Obstacle") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "overExpansiveMsg" ((PVar "member") (PVar "obstacle") (PVar "ty")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "member") "smName") (ELit (LString "main"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "slotConstraintsOf") (EVar "ty")))) (EApp (EVar "Some") (EApp (EVar "mainContextMsg") (EVar "ty"))) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredVars") "value")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "sigOverExpansiveMsg") (EFieldAccess (EVar "member") "smName")) (EVar "ty")) (EApp (EVar "evaluatedOnce") (EVar "obstacle")))) (EIf (EApp (EVar "isNonEmptyL") (EApp (EVar "slotConstraintsOf") (EVar "ty"))) (EApp (EVar "Some") (EApp (EApp (EVar "contextOverExpansiveMsg") (EFieldAccess (EVar "member") "smName")) (EVar "ty"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "evaluatedOnce" (TyFun (TyCon "Obstacle") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "evaluatedOnce" ((PCon "EvaluatedReference" (PVar "name"))) (EApp (EVar "Some") (EVar "name")))
(DFunDef false "evaluatedOnce" ((PCon "ExpansiveForm")) (EVar "None"))
(DFunDef false "evaluatedOnce" ((PCon "RunWithoutDictionary")) (EVar "None"))
(DTypeSig true "memberVerdicts" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))))))))
(DFunDef false "memberVerdicts" ((PVar "env") (PVar "marks") (PVar "grouped") (PVar "members")) (EApp (EApp (EVar "map") (ELam ((PVar "member")) (ETuple (EVar "member") (EApp (EApp (EApp (EApp (EVar "memberObstacle") (EVar "env")) (EVar "marks")) (EVar "member")) (EApp (EVar "memberBodies") (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped"))))))) (EVar "members")))
(DTypeSig false "memberObstacle" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "ScopedMember") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Obstacle")))))))
(DFunDef false "memberObstacle" ((PVar "env") (PVar "marks") (PVar "member") (PVar "bodies")) (EBlock (DoLet false false (PVar "abstracts") (ELam (PWild) (EApp (EApp (EApp (EVar "memberAbstracts") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EVar "member")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "valueObstacle") (EVar "env")) (EVar "marks")) (EVar "abstracts")) (EFieldAccess (EVar "member") "smMono")) (EVar "bodies")) (arm (PCon "Some" (PVar "obstacle")) () (EApp (EVar "Some") (EVar "obstacle"))) (arm (PCon "None") ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "member") "smName") (ELit (LString "main"))) (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value")) (EApp (EVar "isNonEmptyL") (EVar "bodies"))) (EApp (EVar "abstracts") (ELit LUnit))))) (EApp (EVar "Some") (EVar "RunWithoutDictionary"))) (arm (PCon "None") () (EVar "None"))))))
(DTypeSig false "memberIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "ScopedMember") (TyCon "Bool")))))
(DFunDef false "memberIsValue" ((PVar "env") (PVar "grouped") (PVar "member")) (EApp (EApp (EVar "allList") (EApp (EVar "memberClauseIsValue") (EVar "env"))) (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped"))))
(DTypeSig false "declaredTypeOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ty")))))
(DFunDef false "declaredTypeOf" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")))
(DTypeSig true "checkSigsEscaped" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyCon "Unit")))))
(DFunDef false "checkSigsEscaped" ((PVar "env") (PVar "grouped") (PVar "members")) (EApp (EApp (EVar "each") (EApp (EApp (EVar "checkSigEscaped") (EVar "env")) (EVar "grouped"))) (EVar "members")))
(DTypeSig false "escapedSigVariables" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ScopedMember") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escapedSigVariables" ((PVar "env") (PVar "member")) (EApp (EApp (EVar "escapedVariables") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredVars") "value")))
(DTypeSig false "checkSigEscaped" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "ScopedMember") (TyCon "Unit")))))
(DFunDef false "checkSigEscaped" ((PVar "env") (PVar "grouped") (PVar "member")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EMatch (EApp (EApp (EVar "escapedSigVariables") (EVar "env")) (EVar "member")) (arm (PList) () (ELit LUnit)) (arm (PVar "escaped") ((GBool (EApp (EApp (EApp (EVar "memberIsValue") (EVar "env")) (EVar "grouped")) (EVar "member")))) (EApp (EApp (EVar "each") (ELam ((PVar "ty")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EVar "escapedSigVarsMsg") (EFieldAccess (EVar "member") "smName")) (EVar "escaped"))))) (EApp (EApp (EVar "declaredTypeOf") (EVar "mctx")) (EFieldAccess (EVar "member") "smName")))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "checkSigsTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "checkSigsTooGeneral" ((PVar "mctx") (PVar "sigTvMaps")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "m") (PVar "ty") (PVar "tvs"))) (EIf (EApp (EApp (EApp (EApp (EVar "signatureTooGeneral") (EVar "mctx")) (EVar "m")) (EVar "ty")) (EVar "tvs")) (EListLit (EVar "m")) (EListLit)))) (EVar "sigTvMaps")))
(DTypeSig false "signatureTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Bool"))))))
(DFunDef false "signatureTooGeneral" ((PVar "mctx") (PVar "name") (PVar "ty") (PVar "tvs")) (EMatch (EApp (EVar "groundedSignatureVariable") (EVar "tvs")) (arm (PCon "Some" (PTuple (PVar "vname") (PVar "actual"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EApp (EVar "groundedSigVarMsg") (EVar "vname")) (EVar "name")) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "actual"))))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EVar "monoUnboundIds") (EVar "actual")))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "collapsed") (EApp (EVar "hasDupI") (EApp (EVar "sigTvarIds") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "tvs"))))) (DoExpr (EIf (EVar "collapsed") (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EApp (EVar "sigTooGeneralMsg") (EVar "name")) (EVar "ty"))) (ELit LUnit))) (DoExpr (EVar "collapsed"))))))
(DTypeSig true "standingSignatures" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "standingSignatures" () (EApp (EVar "filterList") (ELam ((PTuple PWild PWild (PVar "tvs"))) (EApp (EVar "isNone") (EApp (EVar "groundedSignatureVariable") (EVar "tvs"))))))
(DTypeSig true "publishContracts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "publishContracts" ((PList) PWild (PVar "schemes")) (EVar "schemes"))
(DFunDef false "publishContracts" ((PVar "rejected") (PVar "members") (PVar "schemes")) (EBlock (DoLet false false (PVar "stated") (EApp (EApp (EVar "flatMap") (EVar "contractRow")) (EVar "members"))) (DoLet false true (PVar "publish") (ELam ((PTuple (PVar "m") (PVar "scheme"))) (ETuple (EVar "m") (EIf (EApp (EApp (EVar "contains") (EVar "m")) (EVar "rejected")) (EApp (EApp (EVar "optionOr") (EVar "scheme")) (EApp (EApp (EVar "lookupAssoc") (EVar "m")) (EVar "stated"))) (EVar "scheme"))))) (DoExpr (EApp (EApp (EVar "map") (EVar "publish")) (EVar "schemes")))))
(DTypeSig false "contractRow" (TyFun (TyCon "ScopedMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))
(DFunDef false "contractRow" ((PVar "member")) (EApp (EApp (EVar "map") (ELam ((PVar "scheme")) (ETuple (EFieldAccess (EVar "member") "smName") (EVar "scheme")))) (EApp (EVar "toList") (EApp (EVar "contractSchemeOf") (EVar "member")))))
(DTypeSig false "groundedSignatureVariable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Mono")))))
(DFunDef false "groundedSignatureVariable" ((PList)) (EVar "None"))
(DFunDef false "groundedSignatureVariable" ((PCons (PTuple (PVar "name") (PVar "mono")) (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TVar" PWild) () (EApp (EVar "groundedSignatureVariable") (EVar "rest"))) (arm (PVar "actual") () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "actual"))))))
(DTypeSig true "checkSigsFixedByExpansive" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyCon "Unit")))))
(DFunDef false "checkSigsFixedByExpansive" ((PVar "env") (PVar "members") (PVar "sigTvMaps")) (EBlock (DoLet false false (PVar "fixed") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "member") (PVar "obstacle"))) (EIf (EBinOp "||" (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EVar "isNone") (EVar "obstacle"))) (EListLit) (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EVar "id") (EFieldAccess (EVar "member") "smName")))) (EApp (EVar "monoUnboundIds") (EFieldAccess (EVar "member") "smMono")))))) (EVar "members"))) (DoExpr (EMatch (EVar "fixed") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EApp (EApp (EVar "checkSigsFixedBy") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "fixed")) (EVar "sigTvMaps")))))))
(DTypeSig false "checkSigsFixedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyCon "Unit")))))
(DFunDef false "checkSigsFixedBy" ((PVar "mctx") (PVar "fixed") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "name") (PVar "ty") (PVar "tvs")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "sigVarFixedBy") (EVar "fixed")) (EVar "tvs")) (arm (PCon "Some" (PTuple (PVar "vname") (PVar "sibling"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EApp (EVar "siblingSharedSigVarMsg") (EVar "vname")) (EVar "name")) (EVar "sibling")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "sigVarFixedBy" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "sigVarFixedBy" (PWild (PList)) (EVar "None"))
(DFunDef false "sigVarFixedBy" ((PVar "fixed") (PCons (PTuple (PVar "vname") (PVar "mono")) (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EApp (EApp (EVar "fixedSibling") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "fixed")) (arm (PCon "Some" (PVar "sibling")) () (EApp (EVar "Some") (ETuple (EVar "vname") (EVar "sibling")))) (arm (PCon "None") () (EApp (EApp (EVar "sigVarFixedBy") (EVar "fixed")) (EVar "rest"))))) (arm PWild () (EApp (EApp (EVar "sigVarFixedBy") (EVar "fixed")) (EVar "rest")))))
(DTypeSig false "fixedSibling" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fixedSibling" (PWild (PList)) (EVar "None"))
(DFunDef false "fixedSibling" ((PVar "id") (PCons (PTuple (PVar "i") (PVar "sibling")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "id")) (EApp (EVar "Some") (EVar "sibling")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fixedSibling") (EVar "id")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "registerSchemeObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "Unit")))))))))
(DFunDef false "registerSchemeObligations" ((PVar "mctx") (PVar "defIds") (PVar "regs") (PVar "sigTvMaps") (PVar "callObls") (PVar "addedObls") (PVar "schemes")) (EBlock (DoLet false false (PVar "contextOver") (EApp (EVar "oncePerVars") (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "m") (PVar "sch"))) (EBlock (DoExpr (EApp (EApp (EVar "deferQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "schemeContext") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "contextOver")) (EVar "m")) (EVar "sch"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeContext") (EVar "mctx")) (EVar "defIds")) (EVar "m")) (EVar "context")))))) (EVar "schemes")))))
(DTypeSig true "refuseOpenedContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit"))))))
(DFunDef false "refuseOpenedContext" ((PVar "mctx") (PVar "callObls") (PVar "addedObls") (PVar "context")) (EIf (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value"))) (EBlock (DoLet false true (PVar "namedBy") (ELam ((PVar "args")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "args")))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "filterList") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value"))))) (EApp (EVar "IdMap.values") (EApp (EVar "namedBy") (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context")))))) (DoLet false false (PVar "goals") (EBinOp "++" (EVar "callObls") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EFieldAccess (EVar "o") "loc")))) (EIf (EApp (EVar "isEmptyL") (EVar "opened")) (EListLit) (EVar "addedObls"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EBlock (DoLet false false (PVar "posed") (EApp (EApp (EVar "findMap") (ELam ((PTuple PWild (PVar "args") (PVar "loc"))) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "namedBy") (EVar "args"))) (EApp (EVar "Some") (EVar "loc")) (EVar "None")))) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityEscape")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EVar "posed"))) (EApp (EVar "openedGoalMsg") (EApp (EVar "authvarName") (EVar "cell")))))))) (EVar "opened")))) (ELit LUnit)))
(DTypeSig true "deferQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "deferQuantified" ((PVar "mctx") (PVar "sch")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds")) (EApp (EApp (EVar "idSetInsertAll") (EApp (EVar "schemeIds") (EVar "sch"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value"))))
(DTypeSig true "recordSchemeContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit"))))))
(DFunDef false "recordSchemeContext" (PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "recordSchemeContext" ((PVar "mctx") (PVar "defIds") (PVar "m") (PVar "context")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef")) (EBinOp "::" (ETuple (ETuple (EVar "m") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "defIds")))) (EVar "context")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value"))))
(DTypeSig false "schemeContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "schemeContext" ((PVar "mctx") (PVar "regs") (PVar "sigTvMaps") (PVar "contextOver") (PVar "m") (PVar "sch")) (EMatch (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "sigTvMaps")) (arm (PCon "Some" PWild) () (EApp (EVar "dedupVecObls") (EApp (EApp (EApp (EApp (EApp (EVar "declaredSchemeOblsFor") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "m")) (EApp (EVar "schemeIds") (EVar "sch"))))) (arm (PCon "None") () (EApp (EVar "contextOver") (EApp (EVar "schemeIds") (EVar "sch"))))))
(DTypeSig true "inferredContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "inferredContext" ((PVar "mctx") (PVar "callObls") (PVar "addedObls")) (EBlock (DoLet false false (PVar "predsOver") (EApp (EApp (EApp (EVar "goalPredsOver") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls"))) (DoExpr (ELam ((PVar "boundIds")) (EApp (EVar "dedupVecObls") (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "vecOblOfPred") (EVar "mctx")) (EVar "True")) (EVar "boundIds"))) (EApp (EVar "predsOver") (EVar "boundIds"))))))))
(DTypeSig false "declaredSchemeOblsFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "declaredSchemeOblsFor" ((PVar "mctx") (PVar "regs") (PVar "sigTvMaps") (PVar "m") (PVar "boundIds")) (EMatch (ETuple (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "sigTvMaps")) (EApp (EApp (EVar "regSigVarsFor") (EVar "m")) (EVar "regs"))) (arm (PTuple (PCon "Some" (PTuple (PVar "ty") (PVar "tvMap"))) (PCon "Some" (PVar "sigVars"))) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "declaredOblOne") (EVar "mctx")) (EVar "boundIds")) (EVar "sigVars")) (EVar "tvMap"))) (EApp (EVar "sigConstraintsOf") (EVar "ty")))) (arm PWild () (EListLit))))
(DTypeSig false "regSigVarsFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "Option") (TyCon "SigVars")))))
(DFunDef false "regSigVarsFor" (PWild (PList)) (EVar "None"))
(DFunDef false "regSigVarsFor" ((PVar "m") (PCons (PVar "reg") (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EFieldAccess (EVar "reg") "crName")) (EApp (EVar "Some") (EFieldAccess (EVar "reg") "crSigVars")) (EIf (EVar "otherwise") (EApp (EApp (EVar "regSigVarsFor") (EVar "m")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declaredOblOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "declaredOblOne" ((PVar "mctx") (PVar "boundIds") (PVar "sigVars") (PVar "tvMap") (PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args")) (rf "constraintOrigin" (PVar "co"))) false)) (EBlock (DoLet false false (PVar "ifref") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "co"))))) (DoExpr (EMatch (EApp (EApp (EVar "constraintArgMonos") (EVar "args")) (EVar "tvMap")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "declaredOblMixed") (EVar "mctx")) (EVar "boundIds")) (EVar "ifref")) (EVar "sigVars")) (EVar "tvMap")) (EVar "args"))) (arm (PCon "Some" (PVar "monos")) () (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "monos")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "ifref")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EListLit)))))) (arm (PCon "None") () (EListLit))))))))
(DTypeSig false "declaredOblMixed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "declaredOblMixed" ((PVar "mctx") (PVar "boundIds") (PVar "ifref") (PVar "sigVars") (PVar "tvMap") (PVar "args")) (EBlock (DoLet false false (PVar "monos") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EVar "args"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "monos"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))))) (EVar "monos")) (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "ifref")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EVar "monos"))))) (EListLit)))))
(DTypeSig false "constraintArgMonos" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "constraintArgMonos" ((PList) PWild) (EApp (EVar "Some") (EListLit)))
(DFunDef false "constraintArgMonos" ((PCons (PVar "a") (PVar "rest")) (PVar "tvMap")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "constraintArgMono") (EVar "a")) (EVar "tvMap"))) (ELam ((PVar "mono")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "mono") (EVar "$sec$s")))) (EApp (EApp (EVar "constraintArgMonos") (EVar "rest")) (EVar "tvMap"))))))
(DTypeSig false "constraintArgMono" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "constraintArgMono" ((PVar "a") (PVar "tvMap")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "constraintArgVarName") (EVar "a"))) (ELam ((PVar "v")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "tvMap")))))
(DTypeSig false "lookupSigTvMap" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "lookupSigTvMap" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupSigTvMap" ((PVar "m") (PCons (PTuple (PVar "n") (PVar "ty") (PVar "tvMap")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EApp (EVar "Some") (ETuple (EVar "ty") (EVar "tvMap"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dedupVecObls" (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyCon "VecObl"))))
(DFunDef false "dedupVecObls" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "vecOblKey")) (EVar "xs")))
(DTypeSig false "vecOblKey" (TyFun (TyCon "VecObl") (TyCon "String")))
(DFunDef false "vecOblKey" ((PVar "o")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EFieldAccess (EVar "o") "voIface") "irOrigin")) (EFieldAccess (EFieldAccess (EVar "o") "voIface") "irName"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "intToString")) (EFieldAccess (EVar "o") "voIds"))))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "oblArgKey")) (EFieldAccess (EVar "o") "voArgs"))))) (ELit (LString ""))))
(DTypeSig false "vecOblOfPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "vecOblOfPred" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PTuple (PVar "iface") (PVar "ds") (PVar "loc"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EListLit)))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualVecObls") (EVar "mctx")) (EVar "generalizing")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc")))))
(DTypeSig false "residualVecObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "residualVecObls" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PVar "iface") (PVar "ds") (PVar "loc")) (EApp (EApp (EVar "map") (EVar "keepBoundResidual")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualBoundPreds") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "generalizing")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc"))))
(DTypeSig false "keepBoundResidual" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "VecObl")))
(DFunDef false "keepBoundResidual" ((PTuple (PVar "iface") (PVar "ids") (PVar "args"))) (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EApp (EApp (EVar "residualOblArgs") (EVar "ids")) (EVar "args"))))))
(DTypeSig false "residualOblArgs" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "residualOblArgs" ((PVar "ids") (PVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EVar "args")) (EBinOp "==" (EApp (EVar "listLen") (EVar "ids")) (EApp (EVar "listLen") (EVar "args")))) (EListLit) (EIf (EVar "otherwise") (EVar "args") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "declRefNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declRefNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declRefNames") (EVar "d")))
(DFunDef false "declRefNames" ((PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild)) (EApp (EVar "clauseRefs") (ETuple (EVar "ps") (EVar "body"))))
(DFunDef false "declRefNames" ((PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "propParamNamesTc") (EVar "params"))) (EVar "omEmpty"))) (EVar "body")) (EListLit)))
(DFunDef false "declRefNames" ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EVar "freeEVars") (EVar "omEmpty")) (EVar "body")) (EListLit)))
(DFunDef false "declRefNames" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeLetBindEVars") (EVar "omEmpty"))) (EVar "binds")) (EListLit)))
(DFunDef false "declRefNames" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "implMethodEVars")) (EVar "methods")))
(DFunDef false "declRefNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodEVars")) (EVar "methods")))
(DFunDef false "declRefNames" (PWild) (EListLit))
(DTypeSig false "implMethodEVars" (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implMethodEVars" ((PCon "ImplMethod" PWild (PVar "ps") (PVar "body"))) (EApp (EVar "clauseRefs") (ETuple (EVar "ps") (EVar "body"))))
(DTypeSig false "ifaceMethodEVars" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodEVars" ((PCon "IfaceMethod" PWild PWild (PVar "d") PWild)) (EMatch (EVar "d") (arm (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) () (EApp (EVar "groupRefs") (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses")))) (arm (PCon "None") () (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false) (mem "mapWithIndex" false) (mem "reverse" false) (mem "sortBy" false) (mem "zip" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "dynFor" false) (mem "OblProjection" true) (mem "GoalReach" true) (mem "BindingRole" true) (mem "BuiltinClass" true) (mem "Predicate" true) (mem "Provenance" true) (mem "RecDictApp" true) (mem "UObligation" true) (mem "ConstraintReg" false) (mem "DeclEnvModule" false) (mem "DynCtx" false) (mem "GoalPayload" true) (mem "GoalWindow" false) (mem "GraphCtx" false) (mem "HeldWrittenGoal" true) (mem "ImplRow" true) (mem "InstRef" true) (mem "ModuleCtx" false) (mem "Obligation" false) (mem "ReqStep" true) (mem "ReqWalk" false) (mem "ScopedMember" false) (mem "SigVars" false) (mem "SiteKind" true) (mem "siteFor" false) (mem "TcEnv" false) (mem "ReqStep" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "oncePerVars" false) (mem "boundTyvarIds" false) (mem "cohApply" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "declaredOblArgOk" false) (mem "dedupI" false) (mem "hasDupI" false) (mem "headsUnifier" false) (mem "isBareTyvarMono" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "oblArgKey" false) (mem "oblArgKeyNaming" false) (mem "patVarsListTc" false) (mem "patVarsTc" false) (mem "propParamNamesTc" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "sigCellsOf" false) (mem "sigTvarIds" false) (mem "tyvarId" false) (mem "tyVarNames" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "annotTooGeneralMsg" false) (mem "openedGoalMsg" false) (mem "groundedSigVarMsg" false) (mem "letRecNonFunctionMsg" false) (mem "localCyclicValueMsg" false) (mem "escapedSigVarsMsg" false) (mem "contextOverExpansiveMsg" false) (mem "mainContextMsg" false) (mem "sigOverExpansiveMsg" false) (mem "sigTooGeneralMsg" false) (mem "siblingSharedSigVarMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAtIfSome" false) (mem "wLive" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "ceLookupAt" false) (mem "ceRowOrd" false) (mem "envAlphaLets" false) (mem "extendLocalVar" false) (mem "foldFunClauses" false) (mem "funClausePair" false) (mem "ieRowIface" false) (mem "ieRowInst" false) (mem "ieRowOrd" false) (mem "ieRowTys" false) (mem "ieRowsOwnedBy" false) (mem "ifaceTabKey" false) (mem "implMethodNameTc" false) (mem "lookupCtorIdent" false) (mem "namesToSet" false) (mem "originMethodName" false) (mem "seedAlphaLets" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "boundaryOwnsOpen" false) (mem "ppTypeHere" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorOnceAt" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authvarId" false) (mem "authvarLevel" false) (mem "authvarName" false) (mem "isClosedLevel" false) (mem "Authority" true) (mem "Authvar" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "escapedVariables" false) (mem "freeGenVars" false) (mem "poisonVars" false) (mem "generalizeBindingDeclared" false) (mem "lowerAuthLevels" false) (mem "monoUnboundVarLevels" false) (mem "lowerRowLevels" false) (mem "lowerToCurrent" false) (mem "quantifiesNothing" false) (mem "unify" false) (mem "unifyInto" false) (mem "wantAuthorityWith" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false) (mem "sigConstraintsOf" false) (mem "writtenTypeRecovers" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "constraintNameMonos" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "goalGivenAt" false) (mem "lookupPredicateSlots" false) (mem "predicateSlotKnownArgs" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "determinedGoalInstance" false) (mem "freshRowHeadsTvs" false) (mem "openRowReqMatch" false) (mem "goalCandidates" false) (mem "goalIsProjection" false) (mem "goalReach" false) (mem "goalRows" false) (mem "occurrenceParamMonos" false) (mem "rowHeadMatches" false) (mem "selectedRowReqMatch" false) (mem "reqWalkEnter" false) (mem "reqWalkSeed" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "determineByUniqueInstance" false) (mem "equateGoalIndices" false) (mem "determinePrerequisite" false) (mem "goalVarsAllHeld" false) (mem "goalWindowOf" false) (mem "posedByLocalUses" false) (mem "goalsSince" false) (mem "isLocalAbsName" false) (mem "localSourceName" false) (mem "methodReturnArgs" false) (mem "recDictAppEntry" false) (mem "reqToObligation" false) (mem "uOblArgs" false) (mem "noteWalkGoalFollowed" false) (mem "solvedReusably" false) (mem "walkGoalFollowed" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "goalPredsOver" false) (mem "handOffPartialVars" false) (mem "joinedVars" false) (mem "predsLeftOver" false) (mem "residualBoundPreds" false) (mem "uncarriedVars" false) (mem "undeterminedGoalExempt" false) (mem "prerequisiteOnWalk" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "ownIndices" false) (mem "quantifyCarriedIndices" false) (mem "scopeRolesOf" false) (mem "LeftIndices" true))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "clausesAt" false) (mem "clausesOf" false) (mem "evOrdinal" false))))
(DUse false (UseGroup ("types" "tc_init") ((mem "InitViolation" true) (mem "localCycles" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "ctorHeadShaped" false) (mem "isSyntacticValue" false) (mem "valueReferences" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "constraintTakesSlot" false) (mem "Arm" true) (mem "BinderId" true) (mem "Constraint" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" true) (mem "MethodDefault" true) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "Require" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "firstTyLoc" false) (mem "identModule" false) (mem "letBindName" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Tyvar" true) (mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "effvarId" false) (mem "EffRow" true) (mem "Effvar" false) (mem "effrowNorm" false) (mem "pureRow" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "ScopeRoles" true))))
(DUse false (UseGroup ("types" "superclass") ((mem "SuperNode" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lenKey" false) (mem "listLen" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig false "idSetInsertAll" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "idSetInsertAll" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "idSetInsertAll" ((PCons (PVar "i") (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "idSetInsertAll") (EVar "rest")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "m"))))
(DTypeSig true "isNonexpansive" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isNonexpansive" ((PVar "env") (PVar "e")) (EApp (EApp (EVar "isSyntacticValue") (EApp (EVar "isDeclaredCtorHead") (EVar "env"))) (EVar "e")))
(DTypeSig false "isDeclaredCtorHead" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isDeclaredCtorHead" ((PVar "env") (PVar "ident") (PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "Ref"))) (EApp (EVar "ctorHeadShaped") (EVar "name"))) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EVar "ident")) (EVar "name")))))
(DData Public "GoalMarks" () ((variant "GoalMarks" (ConNamed (field "gmGoals" (TyCon "Int")) (field "gmObls" (TyCon "Int")) (field "gmCalls" (TyCon "Int"))))) ())
(DData Public "Obstacle" () ((variant "ExpansiveForm" (ConPos)) (variant "EvaluatedReference" (ConPos (TyCon "String"))) (variant "RunWithoutDictionary" (ConPos))) ())
(DTypeSig false "valueObstacle" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Obstacle"))))))))
(DFunDef false "valueObstacle" ((PVar "env") (PVar "marks") (PVar "abstracts") (PVar "t") (PVar "bodies")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "isNonexpansive") (EVar "env"))) (EVar "bodies"))) (EApp (EVar "Some") (EVar "ExpansiveForm")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "filterList") (EVar "takesEvidence")) (EApp (EApp (EDictApp "flatMap") (EVar "valueReferences")) (EVar "bodies"))) (arm (PList) () (EVar "None")) (arm PWild ((GBool (EApp (EApp (EVar "quantifiesNothing") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "t")))) (EVar "None")) (arm (PVar "refs") () (EBlock (DoLet false false (PVar "goals") (EApp (EApp (EVar "goalsByNodeSince") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "marks") "gmGoals"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "refIsValue") (EVar "env")) (EVar "goals")) (EVar "e"))))) (EVar "refs")) (arm (PCons (PVar "e") PWild) ((GBool (EApp (EVar "not") (EApp (EVar "abstracts") (ELit LUnit))))) (EApp (EVar "Some") (EApp (EVar "EvaluatedReference") (EApp (EVar "referenceText") (EVar "e"))))) (arm PWild () (EVar "None"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "referenceText" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "referenceText" ((PCon "EMethodAt" (PVar "name") PWild PWild)) (EVar "name"))
(DFunDef false "referenceText" ((PCon "EDictAt" (PVar "name") PWild PWild)) (EApp (EVar "localSourceName") (EVar "name")))
(DFunDef false "referenceText" ((PCon "ENumLit" (PVar "n") PWild (PLit (LString "")))) (EApp (EVar "intToString") (EVar "n")))
(DFunDef false "referenceText" ((PCon "ENumLit" PWild PWild (PVar "written"))) (EVar "written"))
(DFunDef false "referenceText" ((PCon "EWideLit" PWild PWild PWild (PVar "written"))) (EVar "written"))
(DFunDef false "referenceText" (PWild) (ELit (LString "it")))
(DTypeSig false "takesEvidence" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "takesEvidence" ((PCon "EVar" PWild)) (EVar "False"))
(DFunDef false "takesEvidence" ((PCon "ERef" PWild PWild)) (EVar "False"))
(DFunDef false "takesEvidence" (PWild) (EVar "True"))
(DTypeSig true "localIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))))))
(DFunDef false "localIsValue" ((PVar "env") (PVar "marks") (PVar "name") (PVar "bid") (PVar "t") (PVar "evaluated") (PVar "bodies")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "abstracts") (ELam (PWild) (EBinOp "&&" (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EApp (EApp (EVar "abstractsOverOwn") (EVar "mctx")) (EVar "marks")) (EVar "t"))))) (DoLet false false (PVar "isValueForm") (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "valueObstacle") (EVar "env")) (EVar "marks")) (EVar "abstracts")) (EVar "t")) (EVar "bodies")))) (DoLet false false (PVar "performs") (EApp (EApp (EVar "anyList") (EVar "rowMayPerform")) (EVar "evaluated"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EVar "isValueForm") (EVar "performs")) (EApp (EVar "not") (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EVar "t")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "performingLocals")) (EBinOp "::" (ETuple (EVar "bid") (EApp (EVar "localSourceName") (EVar "name"))) (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "performingLocals")))) (ELit LUnit))) (DoExpr (EBinOp "&&" (EVar "isValueForm") (EApp (EVar "not") (EVar "performs"))))))
(DTypeSig false "rowMayPerform" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowMayPerform" ((PVar "row")) (EMatch (EApp (EVar "effrowNorm") (EVar "row")) (arm (PCon "EffRow" (PList) (PCon "None")) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "abstractsOverOwn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "abstractsOverOwn" ((PVar "mctx") (PVar "marks") (PVar "t")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "dedupI") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t")))) (DoExpr (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "predsLeftOver") (EVar "mctx")) (EVar "own")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls"))))))
(DTypeSig false "memberAbstracts" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "ScopedMember") (TyCon "Bool")))))
(DFunDef false "memberAbstracts" ((PVar "mctx") (PVar "marks") (PVar "member")) (EIf (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EApp (EDictApp "any") (ELam ((PVar "ty")) (EApp (EVar "isNonEmptyL") (EApp (EVar "slotConstraintsOf") (EVar "ty"))))) (EApp (EApp (EVar "declaredTypeOf") (EVar "mctx")) (EFieldAccess (EVar "member") "smName"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "abstractsOverOwn") (EVar "mctx")) (EVar "marks")) (EFieldAccess (EVar "member") "smMono")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "goalsByNodeSince" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Obligation"))))))
(DFunDef false "goalsByNodeSince" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "o")) (EBlock (DoLet false false (PVar "node") (EApp (EVar "evOrdinal") (EFieldAccess (EVar "o") "oNode"))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "node")) (EBinOp "::" (EVar "o") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "node")) (EVar "acc"))))) (EVar "acc")))))) (EVar "IdMap.empty")) (EApp (EApp (EVar "goalsSince") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mark"))))
(DTypeSig false "refIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Obligation"))) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "refIsValue" ((PVar "env") (PVar "goals") (PVar "e")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "goalsAt") (ELam ((PVar "ev")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "evOrdinal") (EVar "ev"))) (EVar "goals"))))) (DoExpr (EMatch (EVar "e") (arm (PCon "ENumLit" PWild (PVar "ev") PWild) () (EApp (EApp (EVar "allList") (EApp (EVar "literalGoalIsValue") (EVar "mctx"))) (EApp (EVar "goalsAt") (EVar "ev")))) (arm (PCon "EWideLit" PWild PWild (PVar "ev") PWild) () (EApp (EApp (EVar "allList") (EApp (EVar "literalGoalIsValue") (EVar "mctx"))) (EApp (EVar "goalsAt") (EVar "ev")))) (arm (PCon "EMethodAt" (PVar "name") PWild (PVar "ev")) () (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "methodGoalIsValue") (EVar "mctx")) (EVar "name"))) (EApp (EVar "goalsAt") (EVar "ev")))) (arm (PCon "EDictAt" (PVar "name") (PVar "ref") (PVar "ev")) () (EApp (EApp (EVar "allList") (EApp (EApp (EApp (EVar "dictGoalIsValue") (EVar "env")) (EVar "name")) (EVar "ref"))) (EApp (EVar "goalsAt") (EVar "ev")))) (arm PWild () (EVar "False"))))))
(DTypeSig false "goalIsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "goalIsOpen" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "args")) (EApp (EApp (EVar "allList") (ELam ((PVar "arg")) (EBinOp "&&" (EApp (EVar "isBareTyvarMono") (EVar "arg")) (EApp (EVar "not") (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EVar "arg")))))) (EVar "args"))) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))))
(DTypeSig false "literalGoalIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Obligation") (TyCon "Bool"))))
(DFunDef false "literalGoalIsValue" ((PVar "mctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" PWild PWild (PCon "SKNumReturn" (PVar "predicate") PWild)) () (EBlock (DoLet false false (PVar "args") (EFieldAccess (EVar "predicate") "predicateArguments")) (DoExpr (EBinOp "||" (EApp (EApp (EVar "allList") (EApp (EVar "quantifiesNothing") (EVar "mctx"))) (EVar "args")) (EApp (EApp (EApp (EVar "goalIsOpen") (EVar "mctx")) (EFieldAccess (EVar "predicate") "predicateInterface")) (EVar "args")))))) (arm PWild () (EVar "True"))))
(DTypeSig false "methodGoalIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Obligation") (TyCon "Bool")))))
(DFunDef false "methodGoalIsValue" ((PVar "mctx") (PVar "name") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" PWild PWild (PCon "SKReturn" PWild (PVar "occurrence"))) () (EApp (EApp (EApp (EApp (EVar "methodAtIsValue") (EVar "mctx")) (EVar "name")) (EVar "occurrence")) (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "occurrence")) (EListLit)))) (arm (PCon "GPSite" PWild PWild (PCon "SKArg" PWild (PVar "occurrence") (PVar "omitted"))) () (EApp (EApp (EApp (EApp (EVar "methodAtIsValue") (EVar "mctx")) (EVar "name")) (EVar "occurrence")) (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "occurrence")) (EVar "omitted")))) (arm (PCon "GPSite" PWild PWild (PCon "SKExactReturn" PWild (PVar "request"))) () (EApp (EApp (EApp (EApp (EVar "methodAtIsValue") (EVar "mctx")) (EVar "name")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EApp (EApp (EVar "methodReturnArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "request")))) (arm (PCon "GPSite" PWild PWild (PCon "SKAdmittedReturn" PWild PWild (PVar "occurrence"))) () (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EVar "occurrence"))) (arm PWild () (EVar "False"))))
(DTypeSig false "methodAtIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Bool"))))))
(DFunDef false "methodAtIsValue" ((PVar "mctx") (PVar "name") (PVar "occurrence") (PVar "args")) (EBinOp "||" (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EVar "occurrence")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "iface")) (EApp (EApp (EVar "$core.andThen") (EVar "args")) (ELam ((PVar "goal")) (EApp (EVar "Some") (EBinOp "||" (EApp (EApp (EApp (EVar "goalIsOpen") (EVar "mctx")) (EVar "iface")) (EVar "goal")) (EApp (EApp (EApp (EApp (EVar "instanceMethodIsValue") (EVar "mctx")) (EVar "name")) (EVar "iface")) (EVar "goal")))))))))))
(DTypeSig false "instanceMethodIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "instanceMethodIsValue" ((PVar "mctx") (PVar "name") (PVar "iface") (PVar "goal")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "matchedInstance") (EVar "mctx")) (EVar "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "goal")))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "instanceMethodClauses") (EVar "mctx")) (EVar "row")) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "name")))) (ELam ((PVar "clauses")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "clausesDenoteValue") (EVar "mctx")) (EVar "omEmpty")) (EApp (EVar "fst") (EVar "clauses"))) (EApp (EVar "snd") (EVar "clauses"))))))))))
(DTypeSig false "matchedInstance" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow"))))))
(DFunDef false "matchedInstance" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rigidIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "omEmpty"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EVar "goalReach") (EVar "args")) (EVar "candidates")) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EVar "rowHeadMatches") (EVar "args")) (EVar "row")))) (EApp (EVar "Some") (EVar "row"))) (arm PWild () (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))))))
(DTypeSig false "instanceMethodClauses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "instanceMethodClauses" ((PVar "mctx") (PVar "row") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "declaringModule") (EVar "mctx")) (EApp (EVar "ieRowOrd") (EVar "row")))) (ELam ((PVar "home")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "implRowMethods") (EVar "mctx")) (EVar "home")) (EVar "row"))) (ELam ((PVar "methods")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "implMethodNameTc") (EVar "m")) (EVar "name")))) (EVar "methods")) (arm (PList) () (EApp (EApp (EApp (EVar "defaultMethodClauses") (EVar "mctx")) (EVar "row")) (EVar "name"))) (arm (PVar "own") () (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "home") "demId") (EApp (EApp (EMethodRef "map") (ELam ((PCon "ImplMethod" PWild (PVar "pats") (PVar "e"))) (ETuple (EVar "pats") (EVar "e")))) (EVar "own")))))))))))
(DTypeSig false "declaringModule" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "DeclEnvModule")))))
(DFunDef false "declaringModule" ((PVar "mctx") (PVar "ord")) (EApp (EApp (EDictApp "find") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "demOrd") (EVar "ord")))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deModules")))
(DTypeSig false "implRowMethods" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DeclEnvModule") (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplMethod")))))))
(DFunDef false "implRowMethods" ((PVar "mctx") (PVar "home") (PVar "row")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "ieRowsOwnedBy") (EFieldAccess (EVar "home") "demOrd")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deImpls"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "find") (ELam ((PVar "p")) (EApp (EApp (EVar "sameInstance") (EApp (EVar "ieRowInst") (EApp (EVar "fst") (EVar "p")))) (EApp (EVar "ieRowInst") (EVar "row"))))) (EApp (EApp (EVar "zip") (EVar "rows")) (EApp (EApp (EDictApp "flatMap") (EVar "implDeclMethods")) (EApp (EApp (EMethodRef "map") (EVar "bareDecl")) (EFieldAccess (EVar "home") "demDecls")))))))))
(DTypeSig false "sameInstance" (TyFun (TyCon "InstRef") (TyFun (TyCon "InstRef") (TyCon "Bool"))))
(DFunDef false "sameInstance" ((PCon "InstRef" PWild PWild (PVar "seqA")) (PCon "InstRef" PWild PWild (PVar "seqB"))) (EBinOp "==" (EVar "seqA") (EVar "seqB")))
(DTypeSig false "implDeclMethods" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ImplMethod")))))
(DFunDef false "implDeclMethods" ((PRec "DImpl" ((rf "methods" None) (rf "reqs" PWild)) true)) (EListLit (EVar "methods")))
(DFunDef false "implDeclMethods" (PWild) (EListLit))
(DTypeSig false "defaultMethodClauses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "defaultMethodClauses" ((PVar "mctx") (PVar "row") (PVar "name")) (ELet false (PVar "iface") (EApp (EVar "ieRowIface") (EVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EApp (EVar "ieRowOrd") (EVar "row"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deIfaces"))) (ELam ((PVar "declared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "declaringModule") (EVar "mctx")) (EApp (EVar "ceRowOrd") (EVar "declared")))) (ELam ((PVar "home")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findMap") (EApp (EApp (EVar "ifaceDefault") (EFieldAccess (EVar "iface") "irName")) (EVar "name"))) (EApp (EApp (EMethodRef "map") (EVar "bareDecl")) (EFieldAccess (EVar "home") "demDecls")))) (ELam ((PVar "clauses")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "home") "demId") (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses"))))))))))))
(DTypeSig false "bareDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "bareDecl") (EVar "d")))
(DFunDef false "bareDecl" ((PVar "d")) (EVar "d"))
(DTypeSig false "ifaceDefault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "FunClause")))))))
(DFunDef false "ifaceDefault" ((PVar "iface") (PVar "name") (PRec "DInterface" ((rf "name" (PVar "n")) (rf "methods" None)) true)) (EIf (EBinOp "==" (EVar "n") (EVar "iface")) (EApp (EApp (EVar "findMap") (EApp (EVar "methodDefault") (EVar "name"))) (EVar "methods")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "ifaceDefault" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "methodDefault" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "FunClause"))))))
(DFunDef false "methodDefault" ((PVar "name") (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "clauses")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "methodDefault" (PWild PWild) (EVar "None"))
(DTypeSig false "clausesDenoteValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyCon "Bool"))))))
(DFunDef false "clausesDenoteValue" ((PVar "mctx") (PVar "seen") (PVar "mid") (PVar "clauses")) (ELetGroup ((lgb "denotes" (clause ((PTuple (PList) (PVar "rhs"))) (EBinOp "&&" (EApp (EApp (EVar "isSyntacticValue") (ELam (PWild) (EApp (EApp (EVar "declaredCtorIn") (EVar "mctx")) (EVar "mid")))) (EVar "rhs")) (EApp (EApp (EVar "allList") (EApp (EApp (EApp (EVar "declaredRefIsValue") (EVar "mctx")) (EVar "seen")) (EVar "mid"))) (EApp (EVar "valueReferences") (EVar "rhs"))))) (clause (PWild) (EVar "True")))) (EApp (EApp (EVar "allList") (EVar "denotes")) (EVar "clauses"))))
(DTypeSig false "declaredCtorIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "declaredCtorIn" ((PVar "mctx") (PVar "mid") (PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "Ref"))) (EApp (EVar "ctorHeadShaped") (EVar "name"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "ms")) (EApp (EVar "isSome") (EApp (EApp (EApp (EFieldAccess (EVar "ms") "msNamespace") (EVar "mid")) (EVar "NsCtor")) (EVar "name"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value"))))
(DTypeSig false "declaredRefIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))))
(DFunDef false "declaredRefIsValue" ((PVar "mctx") (PVar "seen") PWild (PCon "ERef" PWild (PCon "Global" (PVar "i")))) (EApp (EApp (EApp (EVar "identIsValue") (EVar "mctx")) (EVar "seen")) (EVar "i")))
(DFunDef false "declaredRefIsValue" ((PVar "mctx") (PVar "seen") (PVar "mid") (PCon "EVar" (PVar "name"))) (EBlock (DoLet false false (PVar "ref") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value")) (ELam ((PVar "ms")) (EApp (EApp (EFieldAccess (EVar "ms") "msReference") (EVar "mid")) (EVar "name"))))) (DoExpr (EMatch (EVar "ref") (arm (PCon "Some" (PCon "Global" (PVar "i"))) () (EApp (EApp (EApp (EVar "identIsValue") (EVar "mctx")) (EVar "seen")) (EVar "i"))) (arm PWild () (EVar "False"))))))
(DFunDef false "declaredRefIsValue" ((PVar "mctx") PWild PWild (PCon "ENumLit" PWild PWild PWild)) (EApp (EVar "literalsHaveClosedTypes") (EVar "mctx")))
(DFunDef false "declaredRefIsValue" ((PVar "mctx") PWild PWild (PCon "EWideLit" PWild PWild PWild PWild)) (EApp (EVar "literalsHaveClosedTypes") (EVar "mctx")))
(DFunDef false "declaredRefIsValue" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "literalsHaveClosedTypes" (TyFun (TyCon "ModuleCtx") (TyCon "Bool")))
(DFunDef false "literalsHaveClosedTypes" ((PVar "mctx")) (EApp (EApp (EVar "allList") (ELam ((PVar "row")) (EApp (EApp (EVar "allList") (EVar "isTypeName")) (EApp (EVar "ieRowTys") (EVar "row"))))) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EApp (EApp (EVar "builtinIfaceRef") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum"))) (EListLit))))
(DTypeSig false "isTypeName" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isTypeName" ((PRec "TyCon" ((rf "tyConName" PWild)) false)) (EVar "True"))
(DFunDef false "isTypeName" (PWild) (EVar "False"))
(DTypeSig false "identIsValue" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Ident") (TyCon "Bool")))))
(DFunDef false "identIsValue" ((PVar "_mctx") PWild (PCon "Ident" (PCon "NsCtor") PWild PWild)) (EVar "True"))
(DFunDef false "identIsValue" ((PVar "mctx") (PVar "seen") (PAs "i" (PCon "Ident" (PCon "NsValue") PWild (PVar "name")))) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "identModule") (EVar "i"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "home") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deOrdIndex"))) (ELam ((PVar "ord")) (EApp (EApp (EVar "declaringModule") (EVar "mctx")) (EVar "ord"))))) (DoExpr (EMatch (EVar "home") (arm (PCon "None") () (EBinOp "==" (EVar "mid") (ELit (LString "runtime")))) (arm (PCon "Some" (PVar "m")) ((GBool (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EApp (EApp (EVar "declaresUnconstrained") (EVar "name")) (EApp (EVar "bareDecl") (EVar "d"))))) (EFieldAccess (EVar "m") "demDecls")))) (EVar "True")) (arm (PCon "Some" (PVar "m")) () (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "clausesNamed") (EVar "name")) (EFieldAccess (EVar "m") "demDecls"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen"))) (EApp (EVar "isNonEmptyL") (EVar "clauses"))) (EApp (EApp (EApp (EApp (EVar "clausesDenoteValue") (EVar "mctx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (EFieldAccess (EVar "m") "demId")) (EVar "clauses"))))))))))
(DFunDef false "identIsValue" ((PVar "_mctx") PWild PWild) (EVar "False"))
(DTypeSig false "clausesNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesNamed" ((PVar "name") (PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") (PVar "pats") (PVar "body") (PVar "rest")) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "::" (ETuple (EVar "pats") (EVar "body")) (EVar "rest")) (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig false "declaresUnconstrained" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declaresUnconstrained" ((PVar "name") (PCon "DTypeSig" PWild (PVar "n") (PVar "ty") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "isEmptyL") (EApp (EVar "sigConstraintsOf") (EVar "ty")))))
(DFunDef false "declaresUnconstrained" ((PVar "name") (PCon "DExtern" (PVar "d"))) (EBinOp "==" (EFieldAccess (EVar "d") "edName") (EVar "name")))
(DFunDef false "declaresUnconstrained" (PWild PWild) (EVar "False"))
(DTypeSig false "dictGoalIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyFun (TyCon "Obligation") (TyCon "Bool"))))))
(DFunDef false "dictGoalIsValue" ((PVar "env") (PVar "name") (PVar "ref") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPDictApp" (PVar "app")) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "app") "pdaMonos")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "app") "pdaIfaces")) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "iface") (PVar "args"))) (EApp (EApp (EApp (EVar "goalIsOpen") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "app") "pdaIfaces")) (EFieldAccess (EVar "app") "pdaArgVecs"))))) (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EFieldAccess (EVar "app") "pdaOccurrence"))) (EApp (EApp (EApp (EVar "calleeIsValue") (EVar "env")) (EVar "name")) (EVar "ref")))))) (arm PWild () (EVar "True"))))
(DTypeSig false "calleeIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Bool")))))
(DFunDef false "calleeIsValue" ((PVar "env") (PVar "name") (PVar "ref")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EApp (EVar "envAlphaLets") (EVar "env"))) (arm (PCon "Some" (PCon "ALet" (PVar "rhs"))) () (EBinOp "&&" (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "takesEvidence")) (EApp (EVar "valueReferences") (EVar "rhs")))))) (arm (PCon "Some" (PCon "AParam")) () (EVar "True")) (arm PWild () (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EVar "ref") (arm (PCon "Global" (PVar "i")) () (EApp (EApp (EApp (EVar "identIsValue") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "omEmpty")) (EVar "i"))) (arm (PCon "Local" PWild) () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "genBindingRestricted" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))))
(DFunDef false "genBindingRestricted" ((PVar "dyn") (PVar "declared") (PVar "residual") (PVar "isValue") (PVar "force") (PVar "t")) (EIf (EVar "isValue") (EApp (EApp (EApp (EApp (EApp (EVar "generalizeBindingDeclared") (EVar "dyn")) (EVar "declared")) (EVar "residual")) (EVar "force")) (EVar "t")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "keepOneType") (EVar "dyn")) (EVar "force")) (EVar "t"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EFieldAccess (EVar "r") "arLower"))) (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EFieldAccess (EVar "r") "arUpper"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wantAuthorityWith") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EVar "r") "arExact")) (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper")))))) (EVar "residual"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EListLit)) (EListLit)) (EListLit)) (EListLit)) (EVar "force")) (EVar "t")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "genLocalBinding" (TyFun (TyCon "DynCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyCon "Scheme")))))))
(DFunDef false "genLocalBinding" ((PVar "dyn") (PVar "marks") (PVar "residual") (PVar "isValue") (PVar "t")) (EBlock (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EVar "dyn")) (EVar "IdMap.empty")) (EVar "residual")) (EVar "isValue")) (EVar "pureRow")) (EVar "t"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "quantifyGoalVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "marks")) (EListLit (EVar "sch"))) (arm (PList (PVar "quantified")) () (EVar "quantified")) (arm PWild () (EVar "sch"))))))
(DTypeSig true "quantifyGoalVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "quantifyGoalVars" ((PVar "mctx") (PVar "marks") (PVar "schemes")) (EMatch (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "schemeIds")) (EVar "schemes"))) (arm (PList) () (EVar "schemes")) (arm (PVar "typedIds") () (EMatch (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "marks") "gmCalls"))) (arm (PList) () (EVar "schemes")) (arm (PVar "goals") () (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EVar "idSetInsertAll") (EVar "typedIds")) (EVar "IdMap.empty"))) (DoLet false false (PVar "shared") (EApp (EApp (EVar "idSetInsertAll") (EApp (EVar "sharedSchemeIds") (EVar "schemes"))) (EVar "IdMap.empty"))) (DoLet false false (PVar "own") (EMatch (EApp (EApp (EApp (EApp (EVar "openGoals") (EVar "mctx")) (EVar "typed")) (EVar "shared")) (EVar "goals")) (arm (PList) () (EListLit)) (arm (PVar "found") () (EApp (EApp (EVar "mergeAlike") (EVar "mctx")) (EApp (EVar "anchoredComponents") (EVar "found")))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "schemes") (EApp (EVar "quantifyingPartners") (EApp (EApp (EApp (EApp (EVar "partnerGoals") (EVar "mctx")) (EVar "typed")) (EVar "shared")) (EVar "goals")))) (EApp (EMethodRef "map") (EApp (EVar "quantifyingToo") (EVar "own")))) (EApp (EApp (EVar "quantifyCarriedIndices") (EVar "mctx")) (EVar "goals"))))))))))
(DTypeSig false "partnerGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "partnerGoals" ((PVar "mctx") (PVar "typed") (PVar "shared") (PVar "goals")) (EBlock (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false true (PVar "varsOf") (ELam ((PVar "o")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundVarLevels")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EApp (EVar "filterList") (ELam ((PVar "v")) (EBinOp ">" (EApp (EVar "snd") (EVar "v")) (EVar "level"))))) (EApp (EMethodRef "map") (EVar "fst"))) (EVar "dedupI")))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "ids")) (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "typed")))) (EVar "ids")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "shared"))))) (EVar "ids"))))) (EApp (EApp (EMethodRef "map") (EVar "varsOf")) (EVar "goals"))))))
(DTypeSig false "quantifyingPartners" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Scheme")))))
(DFunDef false "quantifyingPartners" ((PList) (PVar "schemes")) (EVar "schemes"))
(DFunDef false "quantifyingPartners" ((PVar "goals") (PVar "schemes")) (EBlock (DoLet false false (PVar "goalsAt") (EApp (EApp (EApp (EMethodRef "fold") (EVar "fileGoalVars")) (EVar "IdMap.empty")) (EVar "goals"))) (DoLet false true (PVar "joinedTo") (ELam ((PVar "i")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "goalsAt")))))) (DoLet false true (PVar "joined") (ELam ((PVar "sch")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "reached") (EApp (EApp (EApp (EVar "joinedVars") (EVar "joinedTo")) (EApp (EApp (EVar "idSetInsertAll") (EVar "own")) (EVar "IdMap.empty"))) (EVar "own"))) (DoExpr (EApp (EApp (EVar "quantifyingToo") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "own"))))) (EVar "reached"))) (EVar "sch")))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "joined")) (EVar "schemes")))))
(DTypeSig false "fileGoalVars" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "fileGoalVars" ((PVar "at") (PVar "ids")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (EBinOp "::" (EVar "ids") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "m"))))) (EVar "m")))) (EVar "at")) (EVar "ids")))
(DTypeSig false "quantifyingToo" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Scheme") (TyCon "Scheme"))))
(DFunDef false "quantifyingToo" ((PVar "own") (PCon "Forall" (PVar "ids") (PVar "rows") (PVar "auths") (PVar "kept") (PVar "force") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EBinOp "++" (EVar "ids") (EVar "own"))) (EVar "rows")) (EVar "auths")) (EVar "kept")) (EVar "force")) (EVar "body")))
(DTypeSig false "sharedSchemeIds" (TyFun (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "sharedSchemeIds" ((PList)) (EListLit))
(DFunDef false "sharedSchemeIds" ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "sch")) (EMatch (ETuple (EVar "ids") (EApp (EVar "schemeIds") (EVar "sch"))) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple PWild (PVar "own")) () (EBlock (DoLet false false (PVar "quantified") (EApp (EApp (EVar "idSetInsertAll") (EVar "own")) (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "quantified")))) (EVar "ids")))))))) (EApp (EVar "schemeIds") (EVar "first"))) (EVar "rest")))
(DData Private "OpenVar" () ((variant "OpenType" (ConPos (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (variant "OpenRow" (ConPos (TyApp (TyCon "Ref") (TyCon "Effvar")))) (variant "OpenAuth" (ConPos (TyApp (TyCon "Ref") (TyCon "Authvar"))))) ())
(DTypeSig false "openMono" (TyFun (TyCon "OpenVar") (TyCon "Mono")))
(DFunDef false "openMono" ((PCon "OpenType" (PVar "c"))) (EApp (EVar "TVar") (EVar "c")))
(DFunDef false "openMono" ((PCon "OpenRow" (PVar "c"))) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "c")))))
(DFunDef false "openMono" ((PCon "OpenAuth" (PVar "c"))) (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "c"))))
(DTypeSig false "openVarKey" (TyFun (TyCon "OpenVar") (TyCon "Int")))
(DFunDef false "openVarKey" ((PCon "OpenType" (PVar "c"))) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "tyvarId") (EVar "c"))))
(DFunDef false "openVarKey" ((PCon "OpenRow" (PVar "c"))) (EApp (EVar "indexVarKey") (EApp (EVar "effvarId") (EVar "c"))))
(DFunDef false "openVarKey" ((PCon "OpenAuth" (PVar "c"))) (EApp (EVar "indexVarKey") (EApp (EVar "authvarId") (EVar "c"))))
(DTypeSig false "indexVarKey" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "indexVarKey" ((PVar "id")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "id")) (ELit (LInt 1))))
(DData Private "OpenGoal" () ((variant "OpenGoal" (ConNamed (field "ogIface" (TyCon "IfaceRef")) (field "ogArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "ogOpen" (TyApp (TyCon "List") (TyCon "OpenVar"))) (field "ogAnchored" (TyCon "Bool")) (field "ogPartial" (TyCon "Bool"))))) ())
(DTypeSig false "openGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "OpenGoal")))))))
(DFunDef false "openGoals" ((PVar "mctx") (PVar "typed") (PVar "shared") (PVar "goals")) (EBlock (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "taken") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasQuantified") "value")) (DoLet false true (PVar "isOpen") (ELam ((PVar "c")) (EMatch (EUnOp "!" (EVar "c")) (arm (PCon "Unbound" (PVar "id") (PVar "owner")) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "owner") (EVar "level")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "typed")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "taken"))))) (arm (PCon "Link" PWild) () (EVar "False"))))) (DoLet false true (PVar "openGoal") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args"))) (DoLet false true (PVar "isPartial") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "c"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "typed")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "shared")))))))) (DoLet false false (PVar "indices") (EApp (EApp (EApp (EVar "ownIndices") (EVar "mctx")) (EVar "level")) (EVar "args"))) (DoExpr (EMatch (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "OpenType")) (EApp (EApp (EVar "filterList") (EVar "isOpen")) (EVar "cells"))) (EApp (EApp (EMethodRef "map") (EVar "OpenRow")) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "indices") "liRows")))) (EApp (EApp (EMethodRef "map") (EVar "OpenAuth")) (EApp (EVar "IdMap.values") (EFieldAccess (EVar "indices") "liAuths")))) (arm (PList) () (EListLit)) (arm (PVar "open") () (EListLit (ERecordCreate "OpenGoal" ((fa "ogIface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "ogArgs" (EVar "args")) (fa "ogOpen" (EVar "open")) (fa "ogAnchored" (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "tyvarId") (EVar "c"))) (EVar "shared")))) (EVar "cells"))) (fa "ogPartial" (EApp (EApp (EVar "anyList") (EVar "isPartial")) (EVar "cells")))))))))))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "openGoal")) (EVar "goals")) (arm (PList) () (EListLit)) (arm (PVar "found") () (EBlock (DoLet false false (PVar "judgedHere") (EApp (EApp (EVar "idSetInsertAll") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "h")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "h") "hwGoal")) (EApp (EDictApp "flatMap") (EVar "monoUnboundIds"))) (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s"))))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "heldWrittenGoalsRef") "value"))) (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "openVarKey") (EVar "c"))) (EVar "judgedHere"))))) (EFieldAccess (EVar "g") "ogOpen")) (arm (PList) () (EListLit)) (arm (PVar "open") () (EListLit (ERecordUpdate (EVar "g") ((fa "ogOpen" (EVar "open"))))))))) (EVar "found")))))))))
(DData Private "OpenGoalGraph" () ((variant "OpenGoalGraph" (ConNamed (field "ggGoals" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "OpenGoal"))) (field "ggAt" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))) ())
(DTypeSig false "anchoredComponents" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenGoal")))))
(DFunDef false "anchoredComponents" ((PVar "goals")) (EBlock (DoLet false false (PVar "placed") (EApp (EVar "indexed") (EVar "goals"))) (DoLet false false (PVar "graph") (ERecordCreate "OpenGoalGraph" ((fa "ggGoals" (EApp (EVar "IdMap.fromList") (EVar "placed"))) (fa "ggAt" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "at") (PTuple (PVar "i") (PVar "g"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "openVarKey") (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m"))))) (EVar "m")))))) (EVar "at")) (EFieldAccess (EVar "g") "ogOpen")))) (EVar "IdMap.empty")) (EVar "placed")))))) (DoLet false true (PVar "componentAt") (ELam ((PTuple (PVar "seen") (PVar "found"))) (ELam ((PTuple (PVar "i") PWild)) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "seen")) (ETuple (EVar "seen") (EVar "found")) (EBlock (DoLet false false (PVar "reached") (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EVar "IdMap.empty")) (EVar "IdMap.empty")) (EListLit (EVar "i")))) (DoLet false false (PVar "component") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "j")) (EApp (EApp (EVar "IdMap.get") (EVar "j")) (EFieldAccess (EVar "graph") "ggGoals")))) (EApp (EVar "IdMap.keys") (EVar "reached")))) (DoExpr (ETuple (EApp (EApp (EVar "idSetInsertAll") (EApp (EVar "IdMap.keys") (EVar "reached"))) (EVar "seen")) (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogAnchored"))) (EVar "component")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogPartial"))) (EVar "component")))) (EBinOp "::" (EVar "component") (EVar "found")) (EVar "found"))))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EVar "componentAt")) (ETuple (EVar "IdMap.empty") (EListLit))) (EVar "placed")))))))
(DTypeSig false "reachedGoals" (TyFun (TyCon "OpenGoalGraph") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "reachedGoals" (PWild (PVar "goals") PWild (PList)) (EVar "goals"))
(DFunDef false "reachedGoals" ((PVar "graph") (PVar "goals") (PVar "vars") (PCons (PVar "i") (PVar "rest"))) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EVar "goals")) (EVar "vars")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "optionOr") (EListLit)) (EBinOp "|>" (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EVar "graph") "ggGoals")) (EApp (EMethodRef "map") (ELam ((PVar "g")) (EApp (EApp (EMethodRef "map") (EVar "openVarKey")) (EFieldAccess (EVar "g") "ogOpen"))))))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "v")) (EVar "vars"))))) (EApp (EVar "dedupI") (EVar "ids")))) (DoLet false false (PVar "next") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "v")) (EFieldAccess (EVar "graph") "ggAt"))))) (EVar "fresh"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reachedGoals") (EVar "graph")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "goals"))) (EApp (EApp (EVar "idSetInsertAll") (EVar "fresh")) (EVar "vars"))) (EBinOp "++" (EVar "next") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergeAlike" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "OpenGoal"))) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "mergeAlike" ((PVar "mctx") (PVar "components")) (EBlock (DoLet false true (PVar "keep") (ELam ((PTuple (PVar "seen") (PVar "kept"))) (ELam ((PVar "component")) (EBlock (DoLet false false (PVar "cells") (EApp (EVar "openCellsOf") (EVar "component"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "componentKey") (EVar "component")) (EVar "cells"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")) (arm (PCon "Some" (PVar "same")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EApp (EVar "openMono") (EVar "a"))) (EApp (EVar "openMono") (EVar "b"))))) (EApp (EApp (EVar "zip") (EVar "cells")) (EVar "same")))) (DoExpr (ETuple (EVar "seen") (EVar "kept"))))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "cells")) (EVar "seen")) (EBinOp "::" (EVar "cells") (EVar "kept")))))))))) (DoLet false false (PTuple PWild (PVar "kept")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "keep")) (ETuple (EVar "omEmpty") (EListLit))) (EVar "components"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "monoUnboundIds") (EVar "openMono")))) (EApp (EVar "reverse") (EVar "kept"))))))
(DTypeSig false "openCellsOf" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyApp (TyCon "List") (TyCon "OpenVar"))))
(DFunDef false "openCellsOf" ((PVar "component")) (EBlock (DoLet false true (PVar "add") (ELam ((PTuple (PVar "seen") (PVar "cells"))) (ELam ((PVar "c")) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "openVarKey") (EVar "c"))) (EVar "seen")) (ETuple (EVar "seen") (EVar "cells")) (ETuple (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "openVarKey") (EVar "c"))) (ELit LUnit)) (EVar "seen")) (EBinOp "::" (EVar "c") (EVar "cells"))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "add")) (ETuple (EVar "IdMap.empty") (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "ogOpen"))) (EVar "component"))))))))
(DTypeSig false "componentKey" (TyFun (TyApp (TyCon "List") (TyCon "OpenGoal")) (TyFun (TyApp (TyCon "List") (TyCon "OpenVar")) (TyCon "String"))))
(DFunDef false "componentKey" ((PVar "component") (PVar "cells")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "c"))) (ETuple (EApp (EVar "openVarKey") (EVar "c")) (EVar "i")))) (EApp (EVar "indexed") (EVar "cells"))))) (DoLet false true (PVar "nameAt") (ELam ((PVar "keyOf")) (ELam ((PVar "id")) (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "keyOf") (EVar "id"))) (EVar "places")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (ELit (LString "o")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "intToString") (EVar "id"))))))) (DoLet false false (PVar "argKey") (EApp (EApp (EVar "oblArgKeyNaming") (EApp (EVar "nameAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s"))))) (EApp (EVar "nameAt") (EVar "indexVarKey")))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString ";"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EFieldAccess (EVar "g") "ogIface") "irOrigin")) (EFieldAccess (EFieldAccess (EVar "g") "ogIface") "irName"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "argKey")) (EFieldAccess (EVar "g") "ogArgs"))))) (ELit (LString ""))))) (EVar "component"))))))
(DTypeSig false "keepOneType" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "keepOneType" ((PVar "dyn") (PVar "force") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EVar "force")))))
(DTypeSig true "exprLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "exprLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "exprLoc" ((PCon "EDoOrigin" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "exprLoc" (PWild) (EVar "None"))
(DTypeSig false "constraintArgVarName" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "constraintArgVarName" ((PCon "TyVar" (PVar "v"))) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "constraintArgVarName" (PWild) (EVar "None"))
(DTypeSig true "checkRecursiveValue" (TyFun (TyCon "DynCtx") (TyFun (TyCon "BindingSummary") (TyCon "Unit"))))
(DFunDef false "checkRecursiveValue" ((PVar "dyn") (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "unifyInto") (EVar "dyn")) (EVar "True")) (EFieldAccess (EVar "owned") "bsRecursiveValue")) (EFieldAccess (EVar "owned") "bsValue")))
(DTypeSig true "checkAnnotTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))
(DFunDef false "checkAnnotTooGeneral" ((PVar "mctx") (PVar "ty") (PVar "resolved")) (EBlock (DoLet false false (PVar "ids") (EApp (EVar "sigTvarIds") (EVar "resolved"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "listLen") (EVar "ids")) (EApp (EVar "listLen") (EVar "resolved"))) (EApp (EVar "hasDupI") (EVar "ids"))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "annotTooGeneralMsg") (EVar "ty"))) (ELit LUnit)))))
(DTypeSig true "letGroupComponents" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "LetBind")))))
(DFunDef false "letGroupComponents" ((PVar "binds")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (DoLet false false (PTuple PWild (PVar "indexed")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "i") (PVar "rows")) (PVar "b")) (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "letBindName") (EVar "b"))) (ETuple (EVar "i") (EVar "b"))) (EVar "rows"))))) (ETuple (ELit (LInt 0)) (EVar "omEmpty"))) (EVar "binds"))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "indexed")) (EApp (EVar "listLen") (EVar "names"))) (EListLit (EVar "binds")) (EBlock (DoLet false false (PVar "grouped") (EApp (EApp (EVar "omMapValues") (ELam ((PTuple PWild (PCon "LetBind" PWild (PVar "clauses") PWild PWild))) (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses")))) (EVar "indexed"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "component")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "indexed")) (arm (PCon "Some" (PVar "row")) () (EListLit (EVar "row"))) (arm (PCon "None") () (EListLit))))) (EVar "component"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EVar "rows"))))))) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EApp (EApp (EVar "depGraphMap") (EVar "names")) (EVar "grouped"))))))))))
(DTypeSig true "isSyntacticLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSyntacticLambda" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "checkLetRecDecls" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkLetRecDecls" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkLetRecDecls" ((PVar "mctx") (PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "checkLetBinds") (EVar "mctx")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "checkLetRecDecls") (EVar "mctx")) (EVar "rest")))))
(DFunDef false "checkLetRecDecls" ((PVar "mctx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "checkLetRecDecls") (EVar "mctx")) (EVar "rest")))
(DTypeSig false "checkLetBinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit"))))
(DFunDef false "checkLetBinds" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkLetBinds" ((PVar "mctx") (PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkLetBind") (EVar "mctx")) (EVar "name")) (EVar "clauses"))) (DoExpr (EApp (EApp (EVar "checkLetBinds") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkLetBind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Unit")))))
(DFunDef false "checkLetBind" ((PVar "mctx") (PVar "name") (PVar "clauses")) (EIf (EApp (EApp (EVar "allList") (EVar "clauseIsNonFunction")) (EVar "clauses")) (EApp (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "clausesSpanLoc") (EVar "clauses"))) (EVar "mctx"))) (EVar "TNonrecValueLet")) (EApp (EVar "letRecNonFunctionMsg") (EVar "name"))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "clauseIsNonFunction" (TyFun (TyCon "FunClause") (TyCon "Bool")))
(DFunDef false "clauseIsNonFunction" ((PCon "FunClause" (PList) (PVar "rhs"))) (EApp (EVar "not") (EApp (EVar "isSyntacticLambda") (EVar "rhs"))))
(DFunDef false "clauseIsNonFunction" ((PCon "FunClause" PWild PWild)) (EVar "False"))
(DTypeSig true "checkRecBindNonFunction" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "checkRecBindNonFunction" ((PVar "mctx") (PVar "name") (PVar "e")) (EIf (EApp (EVar "isSyntacticLambda") (EVar "e")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TNonrecValueLet")) (EApp (EVar "exprLoc") (EVar "e"))) (EApp (EVar "letRecNonFunctionMsg") (EVar "name"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "checkLetGroupCycles" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit"))))
(DFunDef false "checkLetGroupCycles" ((PVar "mctx") (PVar "binds")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "letBindIsValue")) (EVar "binds"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "localCycles") (EVar "binds")) (arm (PList) () (ELit LUnit)) (arm (PVar "violations") () (EBlock (DoLet false false (PVar "locs") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "letBindLoc")) (EVar "binds"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "reportLocalCycle") (EVar "mctx")) (EVar "locs"))) (EVar "violations")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "letBindIsValue" (TyFun (TyCon "LetBind") (TyCon "Bool")))
(DFunDef false "letBindIsValue" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (EVar "clauseIsNonFunction")) (EVar "clauses")))
(DTypeSig false "letBindLoc" (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "letBindLoc" ((PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild)) (ETuple (EVar "name") (EApp (EVar "clausesSpanLoc") (EVar "clauses"))))
(DTypeSig false "reportLocalCycle" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "InitViolation") (TyCon "Unit")))))
(DFunDef false "reportLocalCycle" ((PVar "mctx") (PVar "locs") (PCon "CyclicValue" (PVar "name") (PVar "path") PWild)) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TNonrecValueLet")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "locs")))) (EApp (EApp (EVar "localCyclicValueMsg") (EVar "name")) (EVar "path"))))
(DFunDef false "reportLocalCycle" (PWild PWild (PCon "ImpureValue" PWild PWild PWild)) (ELit LUnit))
(DTypeSig false "clausesSpanLoc" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "clausesSpanLoc" ((PList)) (EVar "None"))
(DFunDef false "clausesSpanLoc" ((PCons (PCon "FunClause" PWild (PVar "rhs")) PWild)) (EApp (EVar "exprSpanLoc") (EVar "rhs")))
(DTypeSig true "groupNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "groupNames" ((PList) PWild) (EListLit))
(DFunDef false "groupNames" ((PCons (PTuple (PVar "n") PWild) (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "groupNames") (EVar "rest")) (EVar "seen"))) (arm (PCon "None") () (EBinOp "::" (EVar "n") (EApp (EApp (EVar "groupNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))))))
(DTypeSig true "letBindGeneralizes" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary"))) (TyTuple (TyCon "Bool") (TyCon "Mono")))))
(DFunDef false "letBindGeneralizes" ((PVar "env") (PTuple (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PTuple PWild (PVar "summary")))) (ETuple (EApp (EApp (EVar "clausesAreValue") (EVar "env")) (EVar "clauses")) (EFieldAccess (EVar "summary") "bsValue")))
(DTypeSig true "generalizeGroup" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Scheme")))) (TyCon "TcEnv")))))))
(DFunDef false "generalizeGroup" ((PVar "env") (PVar "marks") (PVar "residuals") (PVar "evaluated") (PVar "members")) (EBlock (DoLet false false (PVar "judged") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "judgeLetBind") (EVar "env")) (EVar "marks"))) (EApp (EApp (EVar "zip") (EVar "evaluated")) (EVar "members")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "mono") (PVar "isVal"))) (EIf (EApp (EVar "not") (EVar "isVal")) (EApp (EApp (EApp (EVar "keepOneType") (EFieldAccess (EVar "env") "teDyn")) (EVar "pureRow")) (EVar "mono")) (ELit LUnit)))) (EVar "judged"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild PWild (PVar "isVal"))) (EApp (EVar "not") (EVar "isVal")))) (EVar "judged")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EApp (EApp (EVar "handOffPartialVars") (EVar "mctx")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "mono") PWild)) (EVar "mono"))) (EVar "judged"))) (EBinOp "++" (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EFieldAccess (EVar "marks") "gmCalls")))))) (ELit LUnit))) (DoLet false false (PVar "schemes") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "index") (PTuple PWild (PVar "mono") (PVar "isVal"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EFieldAccess (EVar "env") "teDyn")) (EVar "IdMap.empty")) (EApp (EApp (EVar "residualsOf") (EMethodRef "index")) (EVar "residuals"))) (EVar "isVal")) (EVar "pureRow")) (EVar "mono")))) (EVar "judged"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "bind") (PVar "sch"))) (EApp (EApp (EApp (EVar "bindGeneralized") (EVar "acc")) (EVar "bind")) (EVar "sch")))) (EVar "env")) (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "members"))) (EApp (EApp (EApp (EVar "quantifyGoalVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EVar "schemes")))))))
(DTypeSig false "judgeLetBind" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyTuple (TyCon "EffRow") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Scheme")))) (TyTuple (TyCon "LetBind") (TyCon "Mono") (TyCon "Bool"))))))
(DFunDef false "judgeLetBind" ((PVar "env") (PVar "marks") (PTuple (PVar "evaluated") (PTuple (PAs "bind" (PCon "LetBind" (PVar "name") (PVar "clauses") PWild (PVar "bid"))) (PTuple PWild (PVar "sch"))))) (EBlock (DoLet false false (PVar "mono") (EApp (EVar "schemeMono") (EVar "sch"))) (DoExpr (ETuple (EVar "bind") (EVar "mono") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EVar "marks")) (EVar "name")) (EVar "bid")) (EVar "mono")) (EListLit (EVar "evaluated"))) (EApp (EVar "zeroParamBodies") (EVar "clauses")))))))
(DTypeSig false "bindGeneralized" (TyFun (TyCon "TcEnv") (TyFun (TyCon "LetBind") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "bindGeneralized" ((PVar "env") (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "sch")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "name")) (EVar "sch"))) (DoExpr (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PList) (PVar "rhs"))) () (EApp (EApp (EApp (EVar "seedAlphaLets") (EVar "bound")) (EVar "name")) (EVar "rhs"))) (arm PWild () (EVar "bound"))))))
(DTypeSig false "zeroParamBodies" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "zeroParamBodies" ((PVar "clauses")) (EApp (EVar "memberBodies") (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses"))))
(DTypeSig false "memberBodies" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "memberBodies" ((PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "fst") (EVar "c"))) (EListLit (EApp (EVar "snd") (EVar "c"))) (EListLit)))) (EVar "clauses")))
(DTypeSig false "clausesAreValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Bool"))))
(DFunDef false "clausesAreValue" ((PVar "env") (PVar "clauses")) (EApp (EApp (EVar "allList") (EApp (EVar "clauseIsValue") (EVar "env"))) (EVar "clauses")))
(DTypeSig false "clauseIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "FunClause") (TyCon "Bool"))))
(DFunDef false "clauseIsValue" ((PVar "env") (PCon "FunClause" (PList) (PVar "rhs"))) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")))
(DFunDef false "clauseIsValue" ((PVar "_env") (PCon "FunClause" PWild PWild)) (EVar "True"))
(DData Private "RequireWalk" () ((variant "RequireWalk" (ConNamed (field "rwRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rwLive" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rwUnselected" (TyCon "Bool")) (field "rwEnter" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))))) ())
(DTypeSig false "requireGoalsBelow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RequireWalk") (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "requireGoalsBelow" ((PVar "mctx") (PRec "RequireWalk" ((rf "rwRigid" (PVar "rigidIds")) (rf "rwLive" (PVar "liveIds")) (rf "rwUnselected" None) (rf "rwEnter" None)) false) (PTuple (PVar "o") (PVar "walk"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "parentIds") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "goalVarsAllHeld") (EVar "rigidIds")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (EVar "parentIds")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))))) (EListLit) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "reach") (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "ReachMany") (EApp (EApp (EVar "goalReach") (EVar "args")) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "rows"))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "ReachOne" (PVar "row")) () (EBlock (DoLet false false (PVar "goalsOf") (ELam ((PVar "ids") (PVar "subst") (PVar "reqs")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "req")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "rwEnter") (EVar "walk"))) (EApp (EApp (EApp (EVar "requireGoalAt") (EVar "o")) (EVar "ids")) (EApp (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst")) (EVar "req")))))) (EVar "reqs")))) (DoLet false false (PVar "selected") (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "openRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row"))) (arm (PVar "found") () (EVar "found")))) (DoExpr (EMatch (EVar "selected") (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EApp (EVar "goalsOf") (EVar "parentIds")) (EVar "subst")) (EVar "reqs"))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EVar "rwUnselected")))) (EListLit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "unifiedRowReqs") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "fresh") (PVar "reqs"))) () (EApp (EApp (EApp (EVar "goalsOf") (EBinOp "++" (EVar "parentIds") (EVar "fresh"))) (EVar "subst")) (EVar "reqs"))) (arm (PCon "None") () (EListLit)))))))) (arm PWild () (EListLit)))))))))
(DTypeSig false "unifiedRowReqs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Require")))))))))
(DFunDef false "unifiedRowReqs" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PAs "row" (PCon "ImplRow" PWild PWild PWild PWild (PVar "reqs") PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "tvs") (PVar "heads")) (EApp (EApp (EVar "freshRowHeadsTvs") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "goalIds") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EVar "args")) (EVar "heads"))) (ELam ((PVar "scratch")) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "b")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "b"))) (EVar "goalIds"))) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EApp (EVar "fst") (EVar "b")))))) (EUnOp "!" (EVar "scratch"))) (EBlock (DoLet false false (PVar "sigCells") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "map") (ELam ((PVar "nv")) (ETuple (EApp (EVar "fst") (EVar "nv")) (EApp (EApp (EVar "unrigidSig") (EVar "sigCells")) (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "snd") (EVar "nv"))))))) (EVar "tvs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "bound") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "nv")) (EApp (EVar "monoUnboundIds") (EApp (EVar "snd") (EVar "nv"))))) (EVar "bound")) (EVar "reqs"))))) (EVar "None")))))))
(DTypeSig false "requireGoalAt" (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "requireGoalAt" ((PVar "o") (PVar "parentIds") (PTuple (PVar "iface") (PVar "args"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "parentIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EIf (EVar "otherwise") (EListLit (ERecordCreate "UObligation" ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EVar "args"))))) (fa "originId" (EFieldAccess (EVar "o") "originId")) (fa "prov" (EFieldAccess (EVar "o") "prov")) (fa "loc" (EFieldAccess (EVar "o") "loc")) (fa "uoScope" (EFieldAccess (EVar "o") "uoScope")) (fa "oblProj" (EVar "OpProjected"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "groupCallGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "groupCallGoals" ((PVar "mctx") (PVar "spanOf") (PVar "o")) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "RecDictApp" PWild (PVar "callee") (PVar "encl") PWild (PVar "scope") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (ERecordCreate "UObligation" ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EVar "slot") "psIface")) (fa "args" (EApp (EVar "predicateSlotKnownArgs") (EFieldAccess (EVar "slot") "psArgs")))))) (fa "originId" (ELit (LInt 0))) (fa "prov" (EVar "PCallSlot")) (fa "loc" (EApp (EVar "spanOf") (EVar "encl"))) (fa "uoScope" (EVar "scope")) (fa "oblProj" (EVar "OpProjected")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupPredicateSlots") (EVar "callee")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")))))) (EApp (EVar "recDictAppEntry") (EVar "o"))))
(DTypeSig true "nestedRequireGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "nestedRequireGoals" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "obls")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "goalsBelow") (EVar "mctx")) (ERecordCreate "RequireWalk" ((fa "rwRigid" (EVar "rigidIds")) (fa "rwLive" (EVar "liveIds")) (fa "rwUnselected" (EVar "True")) (fa "rwEnter" (EApp (EVar "prerequisiteOnWalk") (EVar "mctx")))))) (EVar "obls"))))
(DTypeSig false "goalsBelow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RequireWalk") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "goalsBelow" ((PVar "mctx") (PVar "how") (PVar "obls")) (ELetGroup ((lgb "levelsBelowSeed" (clause ((PVar "o")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoExpr (EApp (EVar "levelsBelow") (ETuple (EVar "o") (EVar "walk"))))))) (lgb "levelsBelow" (clause ((PVar "goal")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "mergeLevels")) (EListLit)) (EApp (EApp (EMethodRef "map") (EVar "levelsFrom")) (EApp (EApp (EApp (EVar "followRequireGoal") (EVar "mctx")) (EVar "how")) (EVar "goal")))))) (lgb "levelsFrom" (clause ((PTuple (PVar "o") (PVar "walk"))) (EIf (EApp (EApp (EApp (EVar "walkGoalFollowed") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EListLit (ETuple (EVar "o") (EVar "walk"))) (EApp (EVar "levelsBelow") (ETuple (EVar "o") (EVar "walk")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "mergeLevels")) (EListLit)) (EApp (EApp (EMethodRef "map") (EVar "levelsBelowSeed")) (EVar "obls"))))))
(DTypeSig true "determineGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit"))))))
(DFunDef false "determineGoals" ((PVar "mctx") (PVar "unownedIds") (PVar "quantified") (PVar "obls")) (ELetGroup ((lgb "sweep" (clause ((PLit LUnit)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "determineByUniqueInstance") (EVar "mctx")) (EVar "unownedIds")) (EVar "obls"))) (DoLet false false (PVar "owner") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))) (DoLet false false (PVar "uncarried") (EApp (EApp (EApp (EApp (EVar "uncarriedVars") (EVar "mctx")) (EVar "owner")) (EVar "quantified")) (EVar "obls"))) (DoLet false false (PVar "typedIds") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EVar "uncarried"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "quantified")))) (DoLet false false (PVar "rigidIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "typedIds"))) (EVar "unownedIds"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "openPrerequisites") (EVar "mctx")) (EVar "rigidIds")) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "below") () (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EBinOp "++" (EVar "obls") (EVar "below")))) (DoLet false false (PVar "ends") (EApp (EApp (EVar "requiresEnd") (EVar "mctx")) (EVar "rigidIds"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "determineBelow") (EVar "mctx")) (EVar "rigidIds")) (EListLit (EVar "window"))) (EVar "ends")) (EVar "below")) (EApp (EVar "sweep") (ELit LUnit)) (ELit LUnit))))))))))) (EBlock (DoExpr (EApp (EVar "sweep") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "equateGoalIndices") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "obls"))))))
(DTypeSig false "determineBelow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GoalWindow")) (TyFun (TyFun (TyCon "UObligation") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Bool")))))))
(DFunDef false "determineBelow" ((PVar "mctx") (PVar "rigidIds") (PVar "outer") (PVar "endsBelow")) (ELetGroup ((lgb "level" (clause (PWild PWild (PVar "changed") (PList)) (EVar "changed")) (clause ((PVar "windows") (PVar "ends") (PVar "changed") (PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "now") (EApp (EApp (EApp (EApp (EApp (EVar "determinePrerequisite") (EVar "mctx")) (EVar "rigidIds")) (EVar "windows")) (ELam (PWild) (EApp (EVar "ends") (EVar "o")))) (EVar "o"))) (DoExpr (EIf (EVar "now") (EApp (EApp (EVar "descend") (EVar "windows")) (EApp (EApp (EApp (EVar "openPrerequisites") (EVar "mctx")) (EVar "rigidIds")) (EListLit (EVar "o")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "level") (EVar "windows")) (EVar "ends")) (EBinOp "||" (EVar "now") (EVar "changed"))) (EVar "rest")))))) (lgb "descend" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "windows") (PVar "below")) (EBlock (DoLet false false (PVar "window") (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "below"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "level") (EBinOp "::" (EVar "window") (EVar "windows"))) (ELam (PWild) (EVar "True"))) (EVar "False")) (EVar "below"))) (DoExpr (ELit LUnit)))))) (EApp (EApp (EApp (EVar "level") (EVar "outer")) (EVar "endsBelow")) (EVar "False"))))
(DTypeSig false "openPrerequisites" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "openPrerequisites" ((PVar "mctx") (PVar "rigidIds") (PVar "obls")) (EBlock (DoLet false true (PVar "argsOf") (ELam ((PVar "o")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false true (PVar "isOpen") (ELam ((PVar "o")) (EBlock (DoLet false false (PVar "args") (EApp (EVar "argsOf") (EVar "o"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "goalVarsAllHeld") (EVar "rigidIds")) (EVar "args")))) (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))))))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EVar "isOpen")) (EVar "obls")) (arm (PList) () (EListLit)) (arm (PVar "open") () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "goalsBelow") (EVar "mctx")) (ERecordCreate "RequireWalk" ((fa "rwRigid" (EVar "rigidIds")) (fa "rwLive" (EVar "omEmpty")) (fa "rwUnselected" (EVar "False")) (fa "rwEnter" (ELam ((PVar "walk") (PVar "g")) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EVar "argsOf") (EVar "g"))) (arm (PCon "ReqOn" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm PWild () (EListLit)))))))) (EVar "open")) (EApp (EMethodRef "map") (EVar "fst"))) (EApp (EVar "filterList") (EVar "isOpen"))))))))
(DTypeSig false "requiresEnd" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UObligation") (TyCon "Bool")))))
(DFunDef false "requiresEnd" ((PVar "mctx") (PVar "rigidIds") (PVar "o")) (EBlock (DoLet false false (PVar "cut") (EApp (EVar "Ref") (EVar "False"))) (DoLet false true (PVar "enter") (ELam ((PVar "walk")) (ELam ((PVar "g")) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "g"))) (arm (PCon "ReqOn" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cut")) (EVar "True"))) (DoExpr (EListLit)))))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "goalsBelow") (EVar "mctx")) (ERecordCreate "RequireWalk" ((fa "rwRigid" (EVar "rigidIds")) (fa "rwLive" (EVar "omEmpty")) (fa "rwUnselected" (EVar "True")) (fa "rwEnter" (EVar "enter"))))) (EListLit (EVar "o")))) (DoExpr (EApp (EVar "not") (EUnOp "!" (EVar "cut"))))))
(DTypeSig false "mergeLevels" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "mergeLevels" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeLevels" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeLevels" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "::" (EBinOp "++" (EVar "x") (EVar "y")) (EApp (EApp (EVar "mergeLevels") (EVar "xs")) (EVar "ys"))))
(DTypeSig false "followRequireGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RequireWalk") (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))
(DFunDef false "followRequireGoal" ((PVar "mctx") (PVar "how") (PTuple (PVar "o") (PVar "walk"))) (EBlock (DoLet false false (PTuple (PVar "reusable") (PVar "below")) (EApp (EApp (EApp (EVar "solvedReusably") (EVar "mctx")) (ELam ((PVar "goals")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EVar "g"))))) (EVar "goals")))) (ELam (PWild) (EApp (EApp (EApp (EVar "requireGoalsBelow") (EVar "mctx")) (EVar "how")) (ETuple (EVar "o") (EVar "walk")))))) (DoExpr (EIf (EVar "reusable") (EApp (EApp (EApp (EVar "noteWalkGoalFollowed") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (ELit LUnit))) (DoExpr (EVar "below"))))
(DTypeSig false "uOblGoalArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "uOblGoalArgs" ((PVar "gctx") (PVar "o")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))
(DTypeSig true "allEVars" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allEVars" ((PCon "EVar" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "allEVars" ((PCon "ERef" (PVar "x") PWild)) (EListLit (EVar "x")))
(DFunDef false "allEVars" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "allEVars" ((PCon "EDictAt" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "allEVars" ((PCon "ELit" PWild)) (EListLit))
(DFunDef false "allEVars" ((PCon "EApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "f")) (EApp (EVar "allEVars") (EVar "x"))))
(DFunDef false "allEVars" ((PCon "ELam" PWild (PVar "b"))) (EApp (EVar "allEVars") (EVar "b")))
(DFunDef false "allEVars" ((PCon "ELet" PWild PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e1")) (EApp (EVar "allEVars") (EVar "e2"))))
(DFunDef false "allEVars" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "letBindEVars")) (EVar "binds")) (EApp (EVar "allEVars") (EVar "body"))))
(DFunDef false "allEVars" ((PCon "EMatch" (PVar "e") (PVar "arms"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EVar "armEVars")) (EVar "arms"))))
(DFunDef false "allEVars" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "allEVars") (EVar "c")) (EApp (EVar "allEVars") (EVar "t"))) (EApp (EVar "allEVars") (EVar "e"))))
(DFunDef false "allEVars" ((PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild)) (EBinOp "++" (EApp (EVar "allEVars") (EVar "l")) (EApp (EVar "allEVars") (EVar "r"))))
(DFunDef false "allEVars" ((PCon "EUnOp" PWild (PVar "e") PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EBinOp "::" (EVar "op") (EBinOp "++" (EApp (EVar "allEVars") (EVar "l")) (EApp (EVar "allEVars") (EVar "r")))))
(DFunDef false "allEVars" ((PCon "EFieldAccess" (PVar "e") PWild PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "ERangeList" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "allEVars") (EVar "a")) (EApp (EVar "allEVars") (EVar "b"))))
(DFunDef false "allEVars" ((PCon "ERangeArray" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "allEVars") (EVar "a")) (EApp (EVar "allEVars") (EVar "b"))))
(DFunDef false "allEVars" ((PCon "ESlice" (PVar "e") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EVar "allEVars") (EVar "a"))) (EApp (EVar "allEVars") (EVar "b"))))
(DFunDef false "allEVars" ((PCon "EIndex" (PVar "e") (PVar "i"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EVar "allEVars") (EVar "i"))))
(DFunDef false "allEVars" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "doStmtEVars")) (EVar "stmts")))
(DFunDef false "allEVars" ((PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignEVars")) (EVar "fs")))
(DFunDef false "allEVars" ((PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignEVars")) (EVar "fs"))))
(DFunDef false "allEVars" ((PCon "EVariantUpdate" PWild PWild (PVar "e") (PVar "fs"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EVar "fieldAssignEVars")) (EVar "fs"))))
(DFunDef false "allEVars" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EAsPat" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "allEVars" ((PCon "EOrPat" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EDictApp "flatMap") (EVar "kvEVars")) (EVar "kvs")))
(DFunDef false "allEVars" ((PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EVar "allEVars")) (EVar "es")))
(DFunDef false "allEVars" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "doStmtEVars")) (EVar "stmts")))
(DFunDef false "allEVars" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EDictApp "flatMap") (EVar "interpEVars")) (EVar "parts")))
(DFunDef false "allEVars" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EDictApp "flatMap") (EVar "guardArmEVars")) (EVar "arms")))
(DFunDef false "allEVars" ((PCon "ESection" (PVar "s"))) (EApp (EVar "sectionEVars") (EVar "s")))
(DFunDef false "allEVars" ((POr (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "kvEVars" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "kvEVars" ((PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EApp (EVar "allEVars") (EVar "k")) (EApp (EVar "allEVars") (EVar "v"))))
(DTypeSig false "interpEVars" (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "interpEVars" ((PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "interpEVars" ((PCon "InterpExpr" (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "guardArmEVars" (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardArmEVars" ((PCon "GuardArm" (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardEVars")) (EVar "guards")) (EApp (EVar "allEVars") (EVar "body"))))
(DTypeSig false "sectionEVars" (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sectionEVars" ((PCon "SecBare" (PVar "op") PWild)) (EListLit (EVar "op")))
(DFunDef false "sectionEVars" ((PCon "SecRight" (PVar "op") (PVar "e") PWild)) (EBinOp "::" (EVar "op") (EApp (EVar "allEVars") (EVar "e"))))
(DFunDef false "sectionEVars" ((PCon "SecLeft" (PVar "e") (PVar "op") PWild)) (EBinOp "::" (EVar "op") (EApp (EVar "allEVars") (EVar "e"))))
(DTypeSig false "letBindEVars" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "letBindEVars" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "funClauseEVars")) (EVar "clauses")))
(DTypeSig false "funClauseEVars" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "funClauseEVars" ((PCon "FunClause" PWild (PVar "body"))) (EApp (EVar "allEVars") (EVar "body")))
(DTypeSig false "armEVars" (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armEVars" ((PCon "Arm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "guardEVars")) (EVar "guards")) (EApp (EVar "allEVars") (EVar "body"))))
(DTypeSig false "guardEVars" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardEVars" ((PCon "GBool" (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "guardEVars" ((PCon "GBind" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "doStmtEVars" (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doStmtEVars" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "doStmtEVars" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "doStmtEVars" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DFunDef false "doStmtEVars" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "fieldAssignEVars" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldAssignEVars" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "freeEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EVar" (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "x")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERef" (PVar "x") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "x")) (EVar "acc")))
(DFunDef false "freeEVars" (PWild (PCon "EMethodAt" (PVar "n") PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "n") (EVar "acc")))
(DFunDef false "freeEVars" (PWild (PCon "EDictAt" (PVar "n") PWild PWild) (PVar "acc")) (EBinOp "::" (EVar "n") (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EApp" (PVar "f") (PVar "x")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "f")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "x")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELam" (PVar "ps") (PVar "b")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "b")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELet" PWild (PVar "r") (PVar "p") (PVar "e1") (PVar "e2")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "freeEVars") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e1")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "after")) (EVar "e2")) (EVar "acc"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELetGroup" (PVar "binds") (PVar "body")) (PVar "acc")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "namesToSet") (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeLetBindEVars") (EVar "inner"))) (EVar "binds")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "inner")) (EVar "body")) (EVar "acc"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EMatch" (PVar "e") (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeArmEVars") (EVar "bound"))) (EVar "arms")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "c")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "t")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "l")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "r")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EUnOp" PWild (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "l")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "r")) (EVar "acc")))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EFieldAccess" (PVar "e") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ETuple" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EListLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EArrayLit" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERangeList" (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERangeArray" (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESlice" (PVar "e") (PVar "a") (PVar "b") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b")) (EVar "acc")))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EIndex" (PVar "e") (PVar "i")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "i")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EAnnot" (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EBlock" (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERecordCreate" PWild PWild (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EVariantUpdate" PWild PWild (PVar "e") (PVar "fs")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELoc" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EDoOrigin" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EHeadAnnot" (PVar "e") PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EAsPat" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EOrPat" (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EMapLit" PWild (PVar "kvs")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeKvEVars") (EVar "bound"))) (EVar "kvs")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESetLit" PWild (PVar "es")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EDo" PWild (PVar "stmts")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "stmts")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EStringInterp" (PVar "parts")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeInterpEVars") (EVar "bound"))) (EVar "parts")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EGuards" (PVar "arms")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeGuardArmEVars") (EVar "bound"))) (EVar "arms")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecBare" (PVar "op") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EVar "acc")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecLeft" (PVar "e") (PVar "op") PWild)) (PVar "acc")) (EApp (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc"))))
(DFunDef false "freeEVars" (PWild (PCon "ELit" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "ENumLit" PWild PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "EWideLit" PWild PWild PWild PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "EDictApp" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "EMethodRef" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeEVars" (PWild (PCon "EVarAt" PWild PWild) (PVar "acc")) (EVar "acc"))
(DTypeSig false "freeEach" (TyFun (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeEach" ((PVar "walk") (PVar "xs") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "walk")) (EVar "acc")) (EVar "xs")))
(DTypeSig false "freeKvEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeKvEVars" ((PVar "bound") (PTuple (PVar "k") (PVar "v")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "k")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "v")) (EVar "acc"))))
(DTypeSig false "freeName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeName" ((PVar "bound") (PVar "x") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound")) (EVar "acc") (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "freeInterpEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InterpPart") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeInterpEVars" (PWild (PCon "InterpStr" PWild) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeInterpEVars" ((PVar "bound") (PCon "InterpExpr" (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DTypeSig false "freeFieldEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FieldAssign") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeFieldEVars" ((PVar "bound") (PCon "FieldAssign" PWild (PVar "e")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EVar "acc")))
(DTypeSig false "freeLetBindEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LetBind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeLetBindEVars" ((PVar "bound") (PCon "LetBind" PWild (PVar "clauses") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEach") (ELam ((PVar "c")) (EApp (EApp (EVar "clauseRefsUnder") (EVar "bound")) (EApp (EVar "funClausePair") (EVar "c"))))) (EVar "clauses")) (EVar "acc")))
(DTypeSig false "clauseRefsUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clauseRefsUnder" ((PVar "bound") (PTuple (PVar "ps") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "body")) (EVar "acc")))
(DTypeSig false "freeArmEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Arm") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeArmEVars" ((PVar "bound") (PCon "Arm" (PVar "p") (PVar "guards") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "freeGuardsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "guards")) (EVar "body")) (EVar "acc")))
(DTypeSig false "freeGuardArmEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GuardArm") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeGuardArmEVars" ((PVar "bound") (PCon "GuardArm" (PVar "guards") (PVar "body")) (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "freeGuardsEVars") (EVar "bound")) (EVar "guards")) (EVar "body")) (EVar "acc")))
(DTypeSig false "freeGuardsEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "freeGuardsEVars" ((PVar "bound0") (PVar "guards0") (PVar "body") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PVar "bound") (PList)) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "body")) (EVar "acc"))) (clause ((PVar "bound") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")))) (clause ((PVar "bound") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "guards0"))))
(DTypeSig false "freeStmtsEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeStmtsEVars" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "rest")) (EVar "acc"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoLet" PWild (PVar "r") (PVar "p") (PVar "e") PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EVar "freeEVars") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EVar "after")) (EVar "rest")) (EVar "acc"))))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest")) (EVar "acc"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeStmtsEVars") (EApp (EApp (EVar "namesToSet") (EListLit (EVar "x"))) (EVar "bound"))) (EVar "rest")) (EVar "acc"))))
(DTypeSig true "depGraphMap" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "depGraphMap" ((PVar "names") (PVar "grouped")) (EApp (EApp (EApp (EApp (EVar "buildAdj") (EVar "names")) (EApp (EApp (EVar "namesToSet") (EVar "names")) (EVar "omEmpty"))) (EVar "grouped")) (EVar "omEmpty")))
(DTypeSig true "groupClauses" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "groupClauses" ((PVar "defs")) (EApp (EApp (EVar "groupClausesGo") (EVar "defs")) (EVar "omEmpty")))
(DTypeSig false "groupClausesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "groupClausesGo" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "groupClausesGo" ((PCons (PTuple (PVar "n") (PVar "c")) (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "groupClausesGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "c") (EApp (EApp (EVar "clausesAt") (EVar "n")) (EVar "m")))) (EVar "m"))))
(DTypeSig false "buildAdj" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "buildAdj" ((PVar "xs0") (PVar "nameSet") (PVar "cbn") (PVar "m0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "m")) (EVar "m")) (clause ((PCons (PVar "n") (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EApp (EVar "depsOf") (EVar "n")) (EVar "nameSet")) (EVar "cbn"))) (EVar "m")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "m0"))))
(DTypeSig false "depsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "depsOf" ((PVar "name") (PVar "nameSet") (PVar "cbn")) (EApp (EApp (EVar "filterNonSelf") (EVar "name")) (EApp (EApp (EVar "keepGroupNames") (EVar "nameSet")) (EApp (EVar "dedup") (EApp (EVar "groupRefs") (EApp (EApp (EVar "clausesOf") (EVar "name")) (EVar "cbn")))))))
(DTypeSig false "groupRefs" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "groupRefs" ((PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (EVar "clauseRefs")) (EVar "clauses")))
(DTypeSig false "clauseRefs" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clauseRefs" ((PVar "clause")) (EApp (EApp (EApp (EVar "clauseRefsUnder") (EVar "omEmpty")) (EVar "clause")) (EListLit)))
(DTypeSig false "keepGroupNames" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepGroupNames" ((PVar "nameSet") (PVar "refs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "nameSet")))) (EVar "refs")))
(DTypeSig false "filterNonSelf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "filterNonSelf" ((PVar "name") (PVar "xs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "name")))) (EVar "xs")))
(DTypeSig true "isLetrecGroup" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isLetrecGroup" ((PList)) (EVar "False"))
(DFunDef false "isLetrecGroup" ((PList PWild)) (EVar "False"))
(DFunDef false "isLetrecGroup" (PWild) (EVar "True"))
(DTypeSig true "memberForce" (TyFun (TyCon "ScopedMember") (TyCon "EffRow")))
(DFunDef false "memberForce" ((PVar "member")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EFieldAccess (EVar "member") "smForce")))) (EFieldAccess (EFieldAccess (EVar "member") "smForceBound") "value")))
(DTypeSig false "sigTvMapUnboundIds" (TyFun (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "sigTvMapUnboundIds" ((PTuple PWild PWild (PVar "tvs"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EVar "monoUnboundIds") (EApp (EVar "snd") (EVar "p"))))) (EVar "tvs")))
(DTypeSig true "sccProtectedSignatureIds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "sccProtectedSignatureIds" ((PVar "sigTvMaps")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EVar "sigTvMapUnboundIds")) (EVar "sigTvMaps")))) (EVar "omEmpty")))
(DTypeSig true "sigConstraints" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sigConstraints" ((PVar "ty")) (EApp (EApp (EMethodRef "map") (EVar "constraintTyVars")) (EApp (EVar "slotConstraintsOf") (EVar "ty"))))
(DTypeSig false "slotConstraintsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "slotConstraintsOf" ((PCon "TyConstrained" (PVar "cs") PWild)) (EApp (EApp (EVar "filterList") (EVar "constraintTakesSlot")) (EVar "cs")))
(DFunDef false "slotConstraintsOf" (PWild) (EListLit))
(DTypeSig false "constraintTyVars" (TyFun (TyCon "Constraint") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "constraintTyVars" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "tys")) (rf "constraintOrigin" (PVar "co"))) false)) (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "co")))) (EApp (EVar "tyVarArgNames") (EVar "tys"))))
(DTypeSig false "tyVarArgNames" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyVarArgNames" ((PVar "tys")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "tys"))))
(DTypeSig true "sigConstraintArgTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "sigConstraintArgTys" ((PVar "ty")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EApp (EVar "slotConstraintsOf") (EVar "ty"))))
(DTypeSig true "constraintVarIfaceMonos" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "constraintVarIfaceMonos" ((PVar "constraints") (PVar "tvMap")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "iface") (PVar "names"))) (ETuple (EVar "iface") (EApp (EApp (EVar "constraintNameMonos") (EVar "names")) (EVar "tvMap"))))) (EVar "constraints")))
(DTypeSig true "constraintVarArgMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "constraintVarArgMonos" ((PVar "mctx") (PVar "argLists") (PVar "sigVars") (PVar "tvMap")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "tys")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EVar "tys")))) (EVar "argLists")))
(DTypeSig true "sccSchemes" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "sccSchemes" ((PVar "env") (PVar "_sigs") (PVar "_isLetrec") (PVar "residuals") (PVar "index0") (PVar "verdicts")) (ELetGroup ((lgb "members" (clause () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "member") (PVar "obstacle"))) (ETuple (EVar "member") (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "rejected") (EVar "member"))) (EVar "obstacle")) (EVar "None") (EVar "obstacle"))))) (EVar "verdicts")))) (lgb "rejected" (clause ((PVar "member") (PVar "obstacle")) (EApp (EApp (EDictApp "any") (ELam ((PVar "ty")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "overExpansiveMsg") (EVar "member")) (EVar "obstacle")) (EVar "ty"))))) (EApp (EApp (EVar "declaredTypeOf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "member") "smName"))))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "index") (PCons (PTuple (PVar "member") (PVar "obstacle")) (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "isVal") (EApp (EVar "isNone") (EVar "obstacle"))) (DoLet false false (PVar "inferred") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredAuths") "value")) (EApp (EApp (EVar "residualsOf") (EMethodRef "index")) (EVar "residuals"))) (EVar "isVal")) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EVar "member") "smMono"))) (DoLet false false (PVar "published") (EIf (EBinOp "||" (EBinOp "&&" (EVar "isVal") (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "escapedSigVariables") (EVar "env")) (EVar "member")))) (EApp (EApp (EVar "signatureRecovers") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "member"))) (EApp (EApp (EVar "optionOr") (EVar "inferred")) (EApp (EVar "contractSchemeOf") (EVar "member"))) (EVar "inferred"))) (DoExpr (EBinOp "::" (ETuple (EVar "m") (EVar "published")) (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")))))))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "member") (PVar "obstacle"))) (EIf (EApp (EVar "isSome") (EVar "obstacle")) (EApp (EApp (EApp (EVar "keepOneType") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EVar "member") "smMono")) (ELit LUnit)))) (EVar "members"))) (DoExpr (EApp (EApp (EVar "go") (EVar "index0")) (EVar "members"))))))
(DTypeSig false "contractSchemeOf" (TyFun (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Scheme"))))
(DFunDef false "contractSchemeOf" ((PVar "member")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "binding")) (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsScheme"))) (EFieldAccess (EFieldAccess (EVar "member") "smRecursive") "value")))
(DTypeSig false "signatureRecovers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopedMember") (TyCon "Bool"))))
(DFunDef false "signatureRecovers" ((PVar "mctx") (PVar "member")) (EBinOp "&&" (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EApp (EDictApp "any") (EApp (EVar "writtenTypeRecovers") (EVar "mctx"))) (EApp (EApp (EVar "declaredTypeOf") (EVar "mctx")) (EFieldAccess (EVar "member") "smName")))))
(DTypeSig true "quantifiableAuthorities" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyCon "ScopeRoles")))))
(DFunDef false "quantifiableAuthorities" ((PVar "env") (PVar "grouped") (PVar "members")) (EApp (EVar "scopeRolesOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "member")) (ETuple (EApp (EApp (EVar "memberRole") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "member") "smName")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "sigNameSetRef") "value"))) (EApp (EApp (EVar "allList") (EApp (EVar "memberClauseIsValue") (EVar "env"))) (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped")))) (EFieldAccess (EVar "member") "smMono")))) (EVar "members"))))
(DTypeSig false "memberRole" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "BindingRole"))))
(DFunDef false "memberRole" ((PCon "True") PWild) (EVar "RoleDeclared"))
(DFunDef false "memberRole" ((PCon "False") (PCon "True")) (EVar "RoleQuantifies"))
(DFunDef false "memberRole" ((PCon "False") (PCon "False")) (EVar "RoleMonomorphic"))
(DTypeSig true "residualsOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyApp (TyCon "List") (TyCon "AuthResidual")))))
(DFunDef false "residualsOf" ((PVar "index") (PVar "residuals")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EMethodRef "index")) (EVar "residuals"))))
(DTypeSig false "memberClauseIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "memberClauseIsValue" ((PVar "env") (PTuple (PList) (PVar "rhs"))) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")))
(DFunDef false "memberClauseIsValue" ((PVar "_env") (PTuple PWild PWild)) (EVar "True"))
(DTypeSig true "checkSigsOverExpansive" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyCon "Unit"))))
(DFunDef false "checkSigsOverExpansive" ((PVar "env") (PVar "members")) (ELetGroup ((lgb "check" (clause ((PTuple PWild (PCon "None"))) (ELit LUnit)) (clause ((PTuple (PVar "member") (PCon "Some" (PVar "obstacle")))) (EApp (EApp (EDictApp "each") (ELam ((PVar "ty")) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TSigOverExpansive"))) (EApp (EApp (EApp (EVar "overExpansiveMsg") (EVar "member")) (EVar "obstacle")) (EVar "ty"))))) (EApp (EApp (EVar "declaredTypeOf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "member") "smName")))))) (EApp (EApp (EDictApp "each") (EVar "check")) (EVar "members"))))
(DTypeSig false "overExpansiveMsg" (TyFun (TyCon "ScopedMember") (TyFun (TyCon "Obstacle") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "overExpansiveMsg" ((PVar "member") (PVar "obstacle") (PVar "ty")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "member") "smName") (ELit (LString "main"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "slotConstraintsOf") (EVar "ty")))) (EApp (EVar "Some") (EApp (EVar "mainContextMsg") (EVar "ty"))) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredVars") "value")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "sigOverExpansiveMsg") (EFieldAccess (EVar "member") "smName")) (EVar "ty")) (EApp (EVar "evaluatedOnce") (EVar "obstacle")))) (EIf (EApp (EVar "isNonEmptyL") (EApp (EVar "slotConstraintsOf") (EVar "ty"))) (EApp (EVar "Some") (EApp (EApp (EVar "contextOverExpansiveMsg") (EFieldAccess (EVar "member") "smName")) (EVar "ty"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "evaluatedOnce" (TyFun (TyCon "Obstacle") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "evaluatedOnce" ((PCon "EvaluatedReference" (PVar "name"))) (EApp (EVar "Some") (EVar "name")))
(DFunDef false "evaluatedOnce" ((PCon "ExpansiveForm")) (EVar "None"))
(DFunDef false "evaluatedOnce" ((PCon "RunWithoutDictionary")) (EVar "None"))
(DTypeSig true "memberVerdicts" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))))))))
(DFunDef false "memberVerdicts" ((PVar "env") (PVar "marks") (PVar "grouped") (PVar "members")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "member")) (ETuple (EVar "member") (EApp (EApp (EApp (EApp (EVar "memberObstacle") (EVar "env")) (EVar "marks")) (EVar "member")) (EApp (EVar "memberBodies") (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped"))))))) (EVar "members")))
(DTypeSig false "memberObstacle" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "ScopedMember") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Obstacle")))))))
(DFunDef false "memberObstacle" ((PVar "env") (PVar "marks") (PVar "member") (PVar "bodies")) (EBlock (DoLet false false (PVar "abstracts") (ELam (PWild) (EApp (EApp (EApp (EVar "memberAbstracts") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EVar "member")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "valueObstacle") (EVar "env")) (EVar "marks")) (EVar "abstracts")) (EFieldAccess (EVar "member") "smMono")) (EVar "bodies")) (arm (PCon "Some" (PVar "obstacle")) () (EApp (EVar "Some") (EVar "obstacle"))) (arm (PCon "None") ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "member") "smName") (ELit (LString "main"))) (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value")) (EApp (EVar "isNonEmptyL") (EVar "bodies"))) (EApp (EVar "abstracts") (ELit LUnit))))) (EApp (EVar "Some") (EVar "RunWithoutDictionary"))) (arm (PCon "None") () (EVar "None"))))))
(DTypeSig false "memberIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "ScopedMember") (TyCon "Bool")))))
(DFunDef false "memberIsValue" ((PVar "env") (PVar "grouped") (PVar "member")) (EApp (EApp (EVar "allList") (EApp (EVar "memberClauseIsValue") (EVar "env"))) (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped"))))
(DTypeSig false "declaredTypeOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ty")))))
(DFunDef false "declaredTypeOf" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")))
(DTypeSig true "checkSigsEscaped" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyCon "Unit")))))
(DFunDef false "checkSigsEscaped" ((PVar "env") (PVar "grouped") (PVar "members")) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "checkSigEscaped") (EVar "env")) (EVar "grouped"))) (EVar "members")))
(DTypeSig false "escapedSigVariables" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ScopedMember") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escapedSigVariables" ((PVar "env") (PVar "member")) (EApp (EApp (EVar "escapedVariables") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredVars") "value")))
(DTypeSig false "checkSigEscaped" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "ScopedMember") (TyCon "Unit")))))
(DFunDef false "checkSigEscaped" ((PVar "env") (PVar "grouped") (PVar "member")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EMatch (EApp (EApp (EVar "escapedSigVariables") (EVar "env")) (EVar "member")) (arm (PList) () (ELit LUnit)) (arm (PVar "escaped") ((GBool (EApp (EApp (EApp (EVar "memberIsValue") (EVar "env")) (EVar "grouped")) (EVar "member")))) (EApp (EApp (EDictApp "each") (ELam ((PVar "ty")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EVar "escapedSigVarsMsg") (EFieldAccess (EVar "member") "smName")) (EVar "escaped"))))) (EApp (EApp (EVar "declaredTypeOf") (EVar "mctx")) (EFieldAccess (EVar "member") "smName")))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "checkSigsTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "checkSigsTooGeneral" ((PVar "mctx") (PVar "sigTvMaps")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "m") (PVar "ty") (PVar "tvs"))) (EIf (EApp (EApp (EApp (EApp (EVar "signatureTooGeneral") (EVar "mctx")) (EVar "m")) (EVar "ty")) (EVar "tvs")) (EListLit (EVar "m")) (EListLit)))) (EVar "sigTvMaps")))
(DTypeSig false "signatureTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Bool"))))))
(DFunDef false "signatureTooGeneral" ((PVar "mctx") (PVar "name") (PVar "ty") (PVar "tvs")) (EMatch (EApp (EVar "groundedSignatureVariable") (EVar "tvs")) (arm (PCon "Some" (PTuple (PVar "vname") (PVar "actual"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EApp (EVar "groundedSigVarMsg") (EVar "vname")) (EVar "name")) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "actual"))))) (DoExpr (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EVar "monoUnboundIds") (EVar "actual")))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "collapsed") (EApp (EVar "hasDupI") (EApp (EVar "sigTvarIds") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "tvs"))))) (DoExpr (EIf (EVar "collapsed") (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EApp (EVar "sigTooGeneralMsg") (EVar "name")) (EVar "ty"))) (ELit LUnit))) (DoExpr (EVar "collapsed"))))))
(DTypeSig true "standingSignatures" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "standingSignatures" () (EApp (EVar "filterList") (ELam ((PTuple PWild PWild (PVar "tvs"))) (EApp (EVar "isNone") (EApp (EVar "groundedSignatureVariable") (EVar "tvs"))))))
(DTypeSig true "publishContracts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "publishContracts" ((PList) PWild (PVar "schemes")) (EVar "schemes"))
(DFunDef false "publishContracts" ((PVar "rejected") (PVar "members") (PVar "schemes")) (EBlock (DoLet false false (PVar "stated") (EApp (EApp (EDictApp "flatMap") (EVar "contractRow")) (EVar "members"))) (DoLet false true (PVar "publish") (ELam ((PTuple (PVar "m") (PVar "scheme"))) (ETuple (EVar "m") (EIf (EApp (EApp (EVar "contains") (EVar "m")) (EVar "rejected")) (EApp (EApp (EVar "optionOr") (EVar "scheme")) (EApp (EApp (EVar "lookupAssoc") (EVar "m")) (EVar "stated"))) (EVar "scheme"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "publish")) (EVar "schemes")))))
(DTypeSig false "contractRow" (TyFun (TyCon "ScopedMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))
(DFunDef false "contractRow" ((PVar "member")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "scheme")) (ETuple (EFieldAccess (EVar "member") "smName") (EVar "scheme")))) (EApp (EMethodRef "toList") (EApp (EVar "contractSchemeOf") (EVar "member")))))
(DTypeSig false "groundedSignatureVariable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Mono")))))
(DFunDef false "groundedSignatureVariable" ((PList)) (EVar "None"))
(DFunDef false "groundedSignatureVariable" ((PCons (PTuple (PVar "name") (PVar "mono")) (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TVar" PWild) () (EApp (EVar "groundedSignatureVariable") (EVar "rest"))) (arm (PVar "actual") () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "actual"))))))
(DTypeSig true "checkSigsFixedByExpansive" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyCon "Unit")))))
(DFunDef false "checkSigsFixedByExpansive" ((PVar "env") (PVar "members") (PVar "sigTvMaps")) (EBlock (DoLet false false (PVar "fixed") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "member") (PVar "obstacle"))) (EIf (EBinOp "||" (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EVar "isNone") (EVar "obstacle"))) (EListLit) (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EVar "id") (EFieldAccess (EVar "member") "smName")))) (EApp (EVar "monoUnboundIds") (EFieldAccess (EVar "member") "smMono")))))) (EVar "members"))) (DoExpr (EMatch (EVar "fixed") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EApp (EApp (EVar "checkSigsFixedBy") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "fixed")) (EVar "sigTvMaps")))))))
(DTypeSig false "checkSigsFixedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyCon "Unit")))))
(DFunDef false "checkSigsFixedBy" ((PVar "mctx") (PVar "fixed") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "name") (PVar "ty") (PVar "tvs")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "sigVarFixedBy") (EVar "fixed")) (EVar "tvs")) (arm (PCon "Some" (PTuple (PVar "vname") (PVar "sibling"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EApp (EVar "siblingSharedSigVarMsg") (EVar "vname")) (EVar "name")) (EVar "sibling")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "sigVarFixedBy" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "sigVarFixedBy" (PWild (PList)) (EVar "None"))
(DFunDef false "sigVarFixedBy" ((PVar "fixed") (PCons (PTuple (PVar "vname") (PVar "mono")) (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EApp (EApp (EVar "fixedSibling") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "fixed")) (arm (PCon "Some" (PVar "sibling")) () (EApp (EVar "Some") (ETuple (EVar "vname") (EVar "sibling")))) (arm (PCon "None") () (EApp (EApp (EVar "sigVarFixedBy") (EVar "fixed")) (EVar "rest"))))) (arm PWild () (EApp (EApp (EVar "sigVarFixedBy") (EVar "fixed")) (EVar "rest")))))
(DTypeSig false "fixedSibling" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fixedSibling" (PWild (PList)) (EVar "None"))
(DFunDef false "fixedSibling" ((PVar "id") (PCons (PTuple (PVar "i") (PVar "sibling")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "id")) (EApp (EVar "Some") (EVar "sibling")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fixedSibling") (EVar "id")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "registerSchemeObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "Unit")))))))))
(DFunDef false "registerSchemeObligations" ((PVar "mctx") (PVar "defIds") (PVar "regs") (PVar "sigTvMaps") (PVar "callObls") (PVar "addedObls") (PVar "schemes")) (EBlock (DoLet false false (PVar "contextOver") (EApp (EVar "oncePerVars") (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "m") (PVar "sch"))) (EBlock (DoExpr (EApp (EApp (EVar "deferQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "schemeContext") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "contextOver")) (EVar "m")) (EVar "sch"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeContext") (EVar "mctx")) (EVar "defIds")) (EVar "m")) (EVar "context")))))) (EVar "schemes")))))
(DTypeSig true "refuseOpenedContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit"))))))
(DFunDef false "refuseOpenedContext" ((PVar "mctx") (PVar "callObls") (PVar "addedObls") (PVar "context")) (EIf (EApp (EVar "not") (EApp (EVar "IdMap.isEmpty") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value"))) (EBlock (DoLet false true (PVar "namedBy") (ELam ((PVar "args")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "args")))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "filterList") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value"))))) (EApp (EVar "IdMap.values") (EApp (EVar "namedBy") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "context")))))) (DoLet false false (PVar "goals") (EBinOp "++" (EVar "callObls") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EFieldAccess (EVar "o") "loc")))) (EIf (EApp (EVar "isEmptyL") (EVar "opened")) (EListLit) (EVar "addedObls"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EBlock (DoLet false false (PVar "posed") (EApp (EApp (EVar "findMap") (ELam ((PTuple PWild (PVar "args") (PVar "loc"))) (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "namedBy") (EVar "args"))) (EApp (EVar "Some") (EVar "loc")) (EVar "None")))) (EVar "goals"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityEscape")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EVar "posed"))) (EApp (EVar "openedGoalMsg") (EApp (EVar "authvarName") (EVar "cell")))))))) (EVar "opened")))) (ELit LUnit)))
(DTypeSig true "deferQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "deferQuantified" ((PVar "mctx") (PVar "sch")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds")) (EApp (EApp (EVar "idSetInsertAll") (EApp (EVar "schemeIds") (EVar "sch"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value"))))
(DTypeSig true "recordSchemeContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit"))))))
(DFunDef false "recordSchemeContext" (PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "recordSchemeContext" ((PVar "mctx") (PVar "defIds") (PVar "m") (PVar "context")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef")) (EBinOp "::" (ETuple (ETuple (EVar "m") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "defIds")))) (EVar "context")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value"))))
(DTypeSig false "schemeContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "schemeContext" ((PVar "mctx") (PVar "regs") (PVar "sigTvMaps") (PVar "contextOver") (PVar "m") (PVar "sch")) (EMatch (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "sigTvMaps")) (arm (PCon "Some" PWild) () (EApp (EVar "dedupVecObls") (EApp (EApp (EApp (EApp (EApp (EVar "declaredSchemeOblsFor") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "m")) (EApp (EVar "schemeIds") (EVar "sch"))))) (arm (PCon "None") () (EApp (EVar "contextOver") (EApp (EVar "schemeIds") (EVar "sch"))))))
(DTypeSig true "inferredContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "inferredContext" ((PVar "mctx") (PVar "callObls") (PVar "addedObls")) (EBlock (DoLet false false (PVar "predsOver") (EApp (EApp (EApp (EVar "goalPredsOver") (EVar "mctx")) (EVar "callObls")) (EVar "addedObls"))) (DoExpr (ELam ((PVar "boundIds")) (EApp (EVar "dedupVecObls") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "vecOblOfPred") (EVar "mctx")) (EVar "True")) (EVar "boundIds"))) (EApp (EVar "predsOver") (EVar "boundIds"))))))))
(DTypeSig false "declaredSchemeOblsFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "declaredSchemeOblsFor" ((PVar "mctx") (PVar "regs") (PVar "sigTvMaps") (PVar "m") (PVar "boundIds")) (EMatch (ETuple (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "sigTvMaps")) (EApp (EApp (EVar "regSigVarsFor") (EVar "m")) (EVar "regs"))) (arm (PTuple (PCon "Some" (PTuple (PVar "ty") (PVar "tvMap"))) (PCon "Some" (PVar "sigVars"))) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "declaredOblOne") (EVar "mctx")) (EVar "boundIds")) (EVar "sigVars")) (EVar "tvMap"))) (EApp (EVar "sigConstraintsOf") (EVar "ty")))) (arm PWild () (EListLit))))
(DTypeSig false "regSigVarsFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "Option") (TyCon "SigVars")))))
(DFunDef false "regSigVarsFor" (PWild (PList)) (EVar "None"))
(DFunDef false "regSigVarsFor" ((PVar "m") (PCons (PVar "reg") (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EFieldAccess (EVar "reg") "crName")) (EApp (EVar "Some") (EFieldAccess (EVar "reg") "crSigVars")) (EIf (EVar "otherwise") (EApp (EApp (EVar "regSigVarsFor") (EVar "m")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declaredOblOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "declaredOblOne" ((PVar "mctx") (PVar "boundIds") (PVar "sigVars") (PVar "tvMap") (PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args")) (rf "constraintOrigin" (PVar "co"))) false)) (EBlock (DoLet false false (PVar "ifref") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "co"))))) (DoExpr (EMatch (EApp (EApp (EVar "constraintArgMonos") (EVar "args")) (EVar "tvMap")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "declaredOblMixed") (EVar "mctx")) (EVar "boundIds")) (EVar "ifref")) (EVar "sigVars")) (EVar "tvMap")) (EVar "args"))) (arm (PCon "Some" (PVar "monos")) () (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "monos")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "ifref")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EListLit)))))) (arm (PCon "None") () (EListLit))))))))
(DTypeSig false "declaredOblMixed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "declaredOblMixed" ((PVar "mctx") (PVar "boundIds") (PVar "ifref") (PVar "sigVars") (PVar "tvMap") (PVar "args")) (EBlock (DoLet false false (PVar "monos") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EVar "args"))) (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "monos"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))))) (EVar "monos")) (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "ifref")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EVar "monos"))))) (EListLit)))))
(DTypeSig false "constraintArgMonos" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "constraintArgMonos" ((PList) PWild) (EApp (EVar "Some") (EListLit)))
(DFunDef false "constraintArgMonos" ((PCons (PVar "a") (PVar "rest")) (PVar "tvMap")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "constraintArgMono") (EVar "a")) (EVar "tvMap"))) (ELam ((PVar "mono")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "mono") (EVar "$sec$s")))) (EApp (EApp (EVar "constraintArgMonos") (EVar "rest")) (EVar "tvMap"))))))
(DTypeSig false "constraintArgMono" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "constraintArgMono" ((PVar "a") (PVar "tvMap")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "constraintArgVarName") (EVar "a"))) (ELam ((PVar "v")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "tvMap")))))
(DTypeSig false "lookupSigTvMap" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "lookupSigTvMap" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupSigTvMap" ((PVar "m") (PCons (PTuple (PVar "n") (PVar "ty") (PVar "tvMap")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EApp (EVar "Some") (ETuple (EVar "ty") (EVar "tvMap"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dedupVecObls" (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyCon "VecObl"))))
(DFunDef false "dedupVecObls" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "vecOblKey")) (EVar "xs")))
(DTypeSig false "vecOblKey" (TyFun (TyCon "VecObl") (TyCon "String")))
(DFunDef false "vecOblKey" ((PVar "o")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EFieldAccess (EVar "o") "voIface") "irOrigin")) (EFieldAccess (EFieldAccess (EVar "o") "voIface") "irName"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EFieldAccess (EVar "o") "voIds"))))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "oblArgKey")) (EFieldAccess (EVar "o") "voArgs"))))) (ELit (LString ""))))
(DTypeSig false "vecOblOfPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "vecOblOfPred" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PTuple (PVar "iface") (PVar "ds") (PVar "loc"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EListLit)))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualVecObls") (EVar "mctx")) (EVar "generalizing")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc")))))
(DTypeSig false "residualVecObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "residualVecObls" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PVar "iface") (PVar "ds") (PVar "loc")) (EApp (EApp (EMethodRef "map") (EVar "keepBoundResidual")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualBoundPreds") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "generalizing")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc"))))
(DTypeSig false "keepBoundResidual" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "VecObl")))
(DFunDef false "keepBoundResidual" ((PTuple (PVar "iface") (PVar "ids") (PVar "args"))) (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EApp (EApp (EVar "residualOblArgs") (EVar "ids")) (EVar "args"))))))
(DTypeSig false "residualOblArgs" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "residualOblArgs" ((PVar "ids") (PVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EVar "args")) (EBinOp "==" (EApp (EVar "listLen") (EVar "ids")) (EApp (EVar "listLen") (EVar "args")))) (EListLit) (EIf (EVar "otherwise") (EVar "args") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "declRefNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declRefNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declRefNames") (EVar "d")))
(DFunDef false "declRefNames" ((PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild)) (EApp (EVar "clauseRefs") (ETuple (EVar "ps") (EVar "body"))))
(DFunDef false "declRefNames" ((PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "propParamNamesTc") (EVar "params"))) (EVar "omEmpty"))) (EVar "body")) (EListLit)))
(DFunDef false "declRefNames" ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EVar "freeEVars") (EVar "omEmpty")) (EVar "body")) (EListLit)))
(DFunDef false "declRefNames" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EVar "freeEach") (EApp (EVar "freeLetBindEVars") (EVar "omEmpty"))) (EVar "binds")) (EListLit)))
(DFunDef false "declRefNames" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "implMethodEVars")) (EVar "methods")))
(DFunDef false "declRefNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodEVars")) (EVar "methods")))
(DFunDef false "declRefNames" (PWild) (EListLit))
(DTypeSig false "implMethodEVars" (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implMethodEVars" ((PCon "ImplMethod" PWild (PVar "ps") (PVar "body"))) (EApp (EVar "clauseRefs") (ETuple (EVar "ps") (EVar "body"))))
(DTypeSig false "ifaceMethodEVars" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodEVars" ((PCon "IfaceMethod" PWild PWild (PVar "d") PWild)) (EMatch (EVar "d") (arm (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) () (EApp (EVar "groupRefs") (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses")))) (arm (PCon "None") () (EListLit))))
