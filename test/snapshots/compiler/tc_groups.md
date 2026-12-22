# META
source_lines=2562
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
import list.{findMap, reverse, sortBy, zip}
import types.tc_types.{
  OblProjection(..),
  GoalReach(..),
  BindingRole(..),
  BuiltinClass(..),
  Predicate(..),
  UObligation(..),
  ConstraintReg,
  DeclEnvModule,
  DynCtx,
  GoalPayload(..),
  GraphCtx,
  ImplRow(..),
  InstRef(..),
  ModuleCtx,
  Obligation,
  ReqWalk,
  ScopedMember,
  SigVars,
  SiteKind(..),
  siteFor,
  TcEnv,
  ReqStep(..),
}
import types.tc_mono.{
  abstractSlotIds,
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
  groundedSigVarMsg,
  letRecNonFunctionMsg,
  localCyclicValueMsg,
  missingConstraintMsg,
  missingConstraintVecMsg,
  escapedSigVarsMsg,
  sigOverExpansiveMsg,
  sigTooGeneralMsg,
  siblingSharedSigVarMsg,
  varNameForId,
}
import types.tc_state.{mctxAtIfSome}
import types.tc_env.{
  builtinIfaceRef,
  ceLookupAt,
  ceRowOrd,
  envAlphaLets,
  extendLocalVar,
  funClausePair,
  funDefs,
  ieRowIface,
  ieRowInst,
  ieRowOrd,
  ieRowTys,
  ieRowsOwnedBy,
  ifaceTabKey,
  implMethodNameTc,
  lookupCtor,
  namesToSet,
  oblIfaceKey,
  originMethodName,
  sameIfaceDecl,
  seedAlphaLets,
  superLookup,
}
import types.tc_diag.{
  boundaryOwnsOpen, pushTypeError, pushTypeErrorAt, pushTypeErrorOnceAt
}
import types.tc_unify.{
  escapedVariables,
  freeGenVars,
  generalizeBindingDeclared,
  lowerAuthLevels,
  lowerRowLevels,
  lowerToCurrent,
  quantifiesNothing,
  unifyInto,
  wantAuthorityWith,
}
import types.tc_decls_types.{fromAstTypeE, sigConstraintsOf}
import types.tc_decls.{constraintNameMonos}
import types.tc_solve_givens.{goalGivenAt}
import types.tc_scope.{methodIfaceHere}
import types.tc_solve_entail.{
  determinedGoalInstance,
  freshRowHeadsTvs,
  goalCandidates,
  goalIsProjection,
  goalReach,
  goalRows,
  occurrenceParamMonos,
  rowHeadMatches,
  selectedRowReqMatch,
  reqWalkEnter,
  reqWalkMemo,
  reqWalkSeed,
}
import types.tc_solve.{
  goalVarsAllHeld,
  goalsSince,
  isLocalAbsName,
  localSourceName,
  methodReturnArgs,
  reqToObligation,
  uOblArgs,
  noteWalkGoalFollowed,
  solvedCleanly,
  walkGoalFollowed,
}
import types.tc_solve_check.{
  callPredOf,
  ifaceForInferredId,
  inferredConstraintIds,
  oblPredOf,
  predsLeftOver,
  residualBoundPreds,
  undeterminedGoalExempt,
  prerequisiteOnWalk,
}
import types.tc_effects.{scopeRolesOf}
import types.tc_grants.{clausesAt, clausesOf, evOrdinal}
import types.tc_init.{InitViolation(..), localCycles}
import types.tc_occurrence.{ctorHeadShaped, isSyntacticValue, valueReferences}
import frontend.ast.{
  Arm(..),
  Constraint(..),
  Decl(..),
  DoStmt(..),
  Expr(..),
  FieldAssign(..),
  FunClause(..),
  Guard(..),
  GuardArm(..),
  Ident(..),
  IfaceMethod(..),
  ImplMethod(..),
  InterpPart(..),
  LetBind(..),
  Loc(..),
  MethodDefault(..),
  NameRef(..),
  Ns(..),
  Pat(..),
  Require(..),
  Section(..),
  Super(..),
  Ty(..),
  firstTyLoc,
  identModule,
  letBindName,
  stripLocE,
}
import types.repr.{
  AuthResidual(..),
  IfaceRef(..),
  Mono(..),
  Scheme(..),
  VecObl(..),
  normalize,
}
import types.effect_bindings.{BindingSummary(..)}
import types.effect_infer.{AlphaBinder(..)}
import types.effect_rows.{EffRow(..), pureRow}
import map.{Map}
import support.ordmap.{
  omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omLookup, omMapValues,
  omSize, OrdMap
}
import types.effect_solver.{ScopeRoles(..)}
import types.superclass.{SuperNode(..), lookupPos, mapAll, superClosure}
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
import types.registry.{regKeyOfTab, regKeyRender}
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
-- asks `lookupCtor env name`, so the predicate now answers "is this name a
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
-- constructor").  `lookupCtor` reads `TcEnv`'s 2nd `OrdMap`, and that map is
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
-- the environment via `lookupCtor` rather than guessed from its spelling (issue
-- 1150; see the head-test paragraph on `isNonexpansive` above).  `Ref` stays
-- excluded by name as defense-in-depth: it is an extern FUNCTION, never passed to
-- `addCtor`, so `lookupCtor` already rejects it on its own.
--
-- `ctorHeadShaped` is a pure FAST PATH in front of the lookup: an ordinary
-- function-application head, the overwhelmingly common `let` RHS, fails on a
-- character read instead of an `OrdMap` probe.  It accepts the emit path's mangled
-- spelling (`<mid>__<Ctor>`, `types/private_mangle.mdk`) too, so it never narrows.
isDeclaredCtorHead : TcEnv -> String -> Bool
isDeclaredCtorHead env name =
  name /= "Ref" && ctorHeadShaped name && isSome (lookupCtor env name)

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
-- right-hand side, or a reference in it, as written.  Neither case is an absence, so
-- this is not an `Option`.
-- lint-disable-next-line rule-clone-type
public export data Obstacle = ExpansiveForm | EvaluatedReference String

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
export
localIsValue : TcEnv -> GoalMarks -> String -> Mono -> List Expr -> Bool
localIsValue env marks name t bodies =
  let abstracts =
    _ => isLocalAbsName name && abstractsOverOwn env.teDyn.dcModule marks t
  isNone (valueObstacle env marks abstracts t bodies)

abstractsOverOwn : ModuleCtx -> GoalMarks -> Mono -> Bool
abstractsOverOwn mctx marks t =
  let own = dedupI (freeGenVars mctx.mcCells.currentLevel.value t)
  isNonEmptyL (predsLeftOver mctx own marks.gmObls marks.gmCalls)

-- A signed binding abstracts its written context, an unsigned one what its goals leave.
memberAbstracts : ModuleCtx -> GoalMarks -> ScopedMember -> Bool
memberAbstracts mctx marks member
  | member.smSigned.value =
    any
      (ty => anyList constraintOverVariable (sigConstraintsOf ty))
      (declaredTypeOf mctx member.smName)
  | otherwise = abstractsOverOwn mctx marks member.smMono

constraintOverVariable : Constraint -> Bool
constraintOverVariable c =
  anyList (arg => isSome (constraintArgVarName arg)) c.constraintArgs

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
-- constraint out and `checkSigConstraintCoverage` rejects it for that.  An instance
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
  match goalReach mctx args candidates
    ReachOne row if rowHeadMatches mctx args row => Some row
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
      isSyntacticValue (declaredCtorIn mctx mid) rhs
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
    Some m if anyList (declaresUnconstrained name) (map bareDecl m.demDecls) =>
      True
    Some m =>
      let clauses = clausesNamed name m.demDecls
      not (omHasKey key seen)
        && isNonEmptyL clauses
        && clausesDenoteValue mctx (omInsert key () seen) m.demId clauses
identIsValue _mctx _ _ = False

clausesNamed : String -> List Decl -> List (List Pat, Expr)
clausesNamed name decls =
  map snd (filterList (d => fst d == name) (funDefs decls))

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
        lowerAuthLevels dyn.dcModule.mcCells.currentLevel.value r.arLower
        lowerAuthLevels dyn.dcModule.mcCells.currentLevel.value r.arUpper
        wantAuthorityWith dyn.dcModule r.arExact r.arLower r.arUpper)
      residual
    Forall [] [] [] [] force t

-- Leaves every variable of [t] and [force] to the enclosing scope.  A group does this
-- for each member that is not a value before it generalizes the others: a variable such
-- a member holds has one type, so a sibling that shares it may not quantify it, whatever
-- order the two are written in.
keepOneType : DynCtx -> EffRow -> Mono -> Unit
keepOneType dyn force t =
  lowerToCurrent dyn.dcModule t
  lowerRowLevels dyn.dcModule.mcCells.currentLevel.value force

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
  List (Int, AuthResidual) ->
  List (LetBind, (String, Scheme)) ->
  TcEnv
generalizeGroup env marks residuals members =
  let judged = map (judgeLetBind env marks) members
  each
    ((_, mono, isVal) => if not isVal then keepOneType env.teDyn pureRow mono)
    judged
  generalizeJudged env residuals 0 judged

-- A where/let group member with its type and whether it is a value.
judgeLetBind : TcEnv ->
  GoalMarks ->
  (LetBind, (String, Scheme)) ->
  (LetBind, Mono, Bool)
judgeLetBind env marks (bind@(LetBind name clauses _ _), (_, sch)) =
  let mono = schemeMono sch
  (
    bind,
    mono,
    localIsValue env marks name mono (zeroParamBodies clauses),
  )

generalizeJudged : TcEnv ->
  List (Int, AuthResidual) ->
  Int ->
  List (LetBind, Mono, Bool) ->
  TcEnv
generalizeJudged env _ _ [] = env
generalizeJudged env residuals index ((LetBind name clauses _ _, mono, isVal) :: rest) =
  -- WS-2: α scope-seed — single-clause zero-param bindings only (mirror α's
  -- alphaCollectBinds rule); a multi-clause / parameterized binding is not a
  -- known prefix.
  let env1 =
    extendLocalVar
      env
      name
      (genBindingRestricted
        env.teDyn
        IdMap.empty
        (residualsOf index residuals)
        isVal
        pureRow
        mono)
  let env2 = match clauses
    [FunClause [] rhs] => seedAlphaLets env1 name rhs
    _ => env1
  generalizeJudged env2 residuals (index + 1) rest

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

-- [o]'s prerequisites, each entered on [o]'s walk by [enter].
requireGoalsBelow : ModuleCtx ->
  (ReqWalk -> UObligation -> List (UObligation, ReqWalk)) ->
  OrdMap Unit ->
  OrdMap Unit ->
  (UObligation, ReqWalk) ->
  List (UObligation, ReqWalk)
requireGoalsBelow mctx enter rigidIds liveIds (o, walk) =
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
        goalReach mctx args (goalCandidates mctx rigidIds args rows)
    match reach
      ReachOne row =>
        let goalsOf =
          ids subst reqs =>
            flatMap
              (req =>
                flatMap
                  (enter walk)
                  (requireGoalAt o ids (reqToObligation mctx subst req)))
              reqs
        match selectedRowReqMatch mctx args row
          Some (subst, reqs) => goalsOf parentIds subst reqs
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

-- The prerequisites of the instances [obls]' goals select, as goals of the same
-- boundary at their parents' sites (DICT-SEMANTICS §3).  An instance answers a goal
-- only once its `requires` is answered too, so a prerequisite left open is judged
-- like a goal the boundary posed itself.  It is not determined: an open sibling
-- refutes no candidate, so a commit through a prerequisite could choose a
-- structural instance whose open sibling no instance meets (`Num (MyList ?m)`).
-- A goal a given
-- answers whole selects no instance; a goal every variable of which is held rigid
-- leaves its prerequisites to the enclosing scope; a closed goal's are closed, and
-- the obligation gate's.  A goal whose verdict waits for quiescence, on a variable
-- of [liveIds], is walked there with it (`judgeQuiescentGoals`), after a later
-- group could ground that variable.  Each prerequisite continues its parent's walk
-- under the shared `requires` measure (`reqWalkEnter`), which bounds a chain that does
-- not shrink; a repeated or out-of-fuel prerequisite is reported at its site.
-- The goals come level by level, in the order the walk reaches them.  A goal one
-- seed's walk reaches again, at the same fuel, after following it cleanly is the same
-- goal with the same prerequisites, so it is kept and followed once (`wmFollowed`).
-- That pass reports nothing; when a step of it repeats a goal or runs out of fuel,
-- the goals come from a second pass that follows every path and reports each such
-- step, because the walk's path then decides what is reported.
export
nestedRequireGoals : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  List UObligation ->
  List UObligation
nestedRequireGoals mctx rigidIds liveIds obls =
  let seeds = requireGoalSeeds mctx.mcGraph obls
  let goals =
    nestedRequireGoalsOnce
      mctx
      rigidIds
      liveIds
      (flatMap (followRequireGoal mctx rigidIds liveIds) seeds)
  if anyList (s => (reqWalkMemo (snd s)).wmStopped.value) seeds then
    nestedRequireGoalsGo
      mctx
      rigidIds
      liveIds
      (requireGoalSeeds mctx.mcGraph obls)
  else
    goals

-- Each goal of [obls] as the seed of its own walk.
requireGoalSeeds : GraphCtx -> List UObligation -> List (UObligation, ReqWalk)
requireGoalSeeds gctx obls =
  map
    (o => (o, reqWalkSeed o.pred.iface (map normalize (uOblArgs gctx o))))
    obls

nestedRequireGoalsGo : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  List (UObligation, ReqWalk) ->
  List UObligation
nestedRequireGoalsGo mctx rigidIds liveIds walks0 = go walks0
  where
    go walks = match flatMap (selectedRequireGoals mctx rigidIds liveIds) walks
      [] => []
      derived => map fst derived ++ go derived

-- The goals from level [walks] down, each goal its walk has already followed left out.
nestedRequireGoalsOnce : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  List (UObligation, ReqWalk) ->
  List UObligation
nestedRequireGoalsOnce mctx rigidIds liveIds walks0 = go walks0
  where
    go [] = []
    go walks =
      let (kept, derived) = followRequireLevel mctx rigidIds liveIds walks [] []
      kept ++ go derived

-- One level, in order: a goal its walk has already followed is left out,
-- each other is kept and followed, and the goals it selects form the next level.
followRequireLevel : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  List (UObligation, ReqWalk) ->
  List UObligation ->
  List (List (UObligation, ReqWalk)) ->
  (List UObligation, List (UObligation, ReqWalk))
followRequireLevel mctx rigidIds liveIds xs0 k0 d0 = go xs0 k0 d0
  where
    go [] kept derived = (reverse kept, flatMap identity (reverse derived))
    go ((o, walk) :: rest) kept derived =
      if walkGoalFollowed walk o.pred.iface (uOblGoalArgs mctx.mcGraph o) then
        go rest kept derived
      else
        let below = followRequireGoal mctx rigidIds liveIds (o, walk)
        go rest (o :: kept) (below :: derived)

-- [o]'s prerequisites on the pass that reports nothing; [o] is recorded as followed
-- when selecting them detected no error and minted none of their variables
-- (`solvedCleanly`).
followRequireGoal : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  (UObligation, ReqWalk) ->
  List (UObligation, ReqWalk)
followRequireGoal mctx rigidIds liveIds (o, walk) =
  let (clean, below) =
    solvedCleanly
      mctx
      (goals => flatMap (g => uOblArgs mctx.mcGraph (fst g)) goals)
      (_ => requireGoalsBelow mctx prerequisiteUnreported rigidIds liveIds (
        o,
        walk,
      ))
  if clean then
    noteWalkGoalFollowed walk o.pred.iface (uOblGoalArgs mctx.mcGraph o)
  below

uOblGoalArgs : GraphCtx -> UObligation -> List Mono
uOblGoalArgs gctx o = map normalize (uOblArgs gctx o)

-- [o]'s prerequisites under the one instance its goal selects as it stands, each
-- with the walk that reaches it from [o]'s.
selectedRequireGoals : ModuleCtx ->
  OrdMap Unit ->
  OrdMap Unit ->
  (UObligation, ReqWalk) ->
  List (UObligation, ReqWalk)
selectedRequireGoals mctx rigidIds liveIds walk =
  requireGoalsBelow mctx (prerequisiteOnWalk mctx) rigidIds liveIds walk

-- A prerequisite entered on its parent's walk without a report: a repeated or
-- out-of-fuel one stops the walk (`wmStopped`), which `nestedRequireGoals` then runs
-- again with `prerequisiteOnWalk`.
prerequisiteUnreported : ReqWalk -> UObligation -> List (UObligation, ReqWalk)
prerequisiteUnreported walk g =
  match reqWalkEnter walk g.pred.iface (map normalize g.pred.args)
    ReqOn next => [(g, next)]
    _ =>
      let memo = reqWalkMemo walk
      memo.wmStopped := True
      []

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
doStmtEVars (DoFieldAssign _ _ e) = allEVars e

fieldAssignEVars : FieldAssign -> List String
fieldAssignEVars (FieldAssign _ e) = allEVars e

-- The names `e` reads that are not bound by a binder inside `e` or in `bound`:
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
freeEVars : OrdMap Unit -> Expr -> List String
freeEVars bound (EVar x) = freeName bound x
freeEVars bound (ERef x _) = freeName bound x
freeEVars _ (EMethodAt n _ _) = [n]
freeEVars _ (EDictAt n _ _) = [n]
freeEVars bound (EApp f x) = freeEVars bound f ++ freeEVars bound x
freeEVars bound (ELam ps b) = freeEVars (namesToSet (patVarsListTc ps) bound) b
freeEVars bound (ELet _ r p e1 e2) =
  let after = namesToSet (patVarsTc p) bound
  freeEVars (if r then after else bound) e1 ++ freeEVars after e2
freeEVars bound (ELetGroup binds body) =
  let inner = namesToSet (map letBindName binds) bound
  flatMap (freeLetBindEVars inner) binds ++ freeEVars inner body
freeEVars bound (EMatch e arms) =
  freeEVars bound e ++ flatMap (freeArmEVars bound) arms
freeEVars bound (EIf c t e) =
  freeEVars bound c ++ freeEVars bound t ++ freeEVars bound e
freeEVars bound (EBinOp _ l r _) = freeEVars bound l ++ freeEVars bound r
freeEVars bound (EUnOp _ e _) = freeEVars bound e
freeEVars bound (EInfix op l r) =
  freeName bound op ++ freeEVars bound l ++ freeEVars bound r
freeEVars bound (EFieldAccess e _ _) = freeEVars bound e
freeEVars bound (ETuple es) = flatMap (freeEVars bound) es
freeEVars bound (EListLit es) = flatMap (freeEVars bound) es
freeEVars bound (EArrayLit es) = flatMap (freeEVars bound) es
freeEVars bound (ERangeList a b _) = freeEVars bound a ++ freeEVars bound b
freeEVars bound (ERangeArray a b _) = freeEVars bound a ++ freeEVars bound b
freeEVars bound (ESlice e a b _) =
  freeEVars bound e ++ freeEVars bound a ++ freeEVars bound b
freeEVars bound (EIndex e i) = freeEVars bound e ++ freeEVars bound i
freeEVars bound (EAnnot e _) = freeEVars bound e
freeEVars bound (EBlock stmts) = freeStmtsEVars bound stmts
freeEVars bound (ERecordCreate _ _ fs) = flatMap (freeFieldEVars bound) fs
freeEVars bound (ERecordUpdate e fs _) =
  freeEVars bound e ++ flatMap (freeFieldEVars bound) fs
freeEVars bound (EVariantUpdate _ _ e fs) =
  freeEVars bound e ++ flatMap (freeFieldEVars bound) fs
freeEVars bound (ELoc _ e) = freeEVars bound e
freeEVars bound (EDoOrigin _ e) = freeEVars bound e
freeEVars bound (EHeadAnnot e _) = freeEVars bound e
freeEVars bound (EAsPat _ e) = freeEVars bound e
freeEVars bound (EOrPat es) = flatMap (freeEVars bound) es
freeEVars bound (EMapLit _ kvs) = flatMap (freeKvEVars bound) kvs
freeEVars bound (ESetLit _ es) = flatMap (freeEVars bound) es
freeEVars bound (EDo _ stmts) = freeStmtsEVars bound stmts
freeEVars bound (EStringInterp parts) = flatMap (freeInterpEVars bound) parts
freeEVars bound (EGuards arms) = flatMap (freeGuardArmEVars bound) arms
freeEVars bound (ESection (SecBare op _)) = freeName bound op
freeEVars bound (ESection (SecRight op e _)) =
  freeName bound op ++ freeEVars bound e
freeEVars bound (ESection (SecLeft e op _)) =
  freeName bound op ++ freeEVars bound e
-- Leaves.  `EMethodRef` and `EVarAt` never reach the dependency graph (see
-- `allEVars`'s catch-all), and are not counted there either.
freeEVars _ (ELit _) = []
freeEVars _ (ENumLit _ _ _) = []
freeEVars _ (EWideLit _ _ _ _) = []
freeEVars _ (EDictApp _) = []
freeEVars _ (EMethodRef _) = []
freeEVars _ (EVarAt _ _) = []

freeKvEVars : OrdMap Unit -> (Expr, Expr) -> List String
freeKvEVars bound (k, v) = freeEVars bound k ++ freeEVars bound v

freeName : OrdMap Unit -> String -> List String
freeName bound x = if omHasKey x bound then [] else [x]

freeInterpEVars : OrdMap Unit -> InterpPart -> List String
freeInterpEVars _ (InterpStr _) = []
freeInterpEVars bound (InterpExpr e) = freeEVars bound e

freeFieldEVars : OrdMap Unit -> FieldAssign -> List String
freeFieldEVars bound (FieldAssign _ e) = freeEVars bound e

freeLetBindEVars : OrdMap Unit -> LetBind -> List String
freeLetBindEVars bound (LetBind _ clauses _ _) = clausesRefsUnder bound clauses

clausesRefsUnder : OrdMap Unit -> List FunClause -> List String
clausesRefsUnder bound clauses =
  flatMap (c => clauseRefsUnder bound (funClausePair c)) clauses

clauseRefsUnder : OrdMap Unit -> (List Pat, Expr) -> List String
clauseRefsUnder bound (ps, body) =
  freeEVars (namesToSet (patVarsListTc ps) bound) body

freeArmEVars : OrdMap Unit -> Arm -> List String
freeArmEVars bound (Arm p guards body) =
  freeGuardsEVars (namesToSet (patVarsTc p) bound) guards body

freeGuardArmEVars : OrdMap Unit -> GuardArm -> List String
freeGuardArmEVars bound (GuardArm guards body) =
  freeGuardsEVars bound guards body

-- guards left to right, a `p <- e` guard binding `p` for the guards after it and
-- for the body
freeGuardsEVars : OrdMap Unit -> List Guard -> Expr -> List String
freeGuardsEVars bound [] body = freeEVars bound body
freeGuardsEVars bound ((GBool e) :: rest) body =
  freeEVars bound e ++ freeGuardsEVars bound rest body
freeGuardsEVars bound ((GBind p e) :: rest) body =
  freeEVars bound e
    ++ freeGuardsEVars (namesToSet (patVarsTc p) bound) rest body

freeStmtsEVars : OrdMap Unit -> List DoStmt -> List String
freeStmtsEVars _ [] = []
freeStmtsEVars bound ((DoExpr e) :: rest) =
  freeEVars bound e ++ freeStmtsEVars bound rest
freeStmtsEVars bound ((DoLet _ r p e _) :: rest) =
  let after = namesToSet (patVarsTc p) bound
  freeEVars (if r then after else bound) e ++ freeStmtsEVars after rest
freeStmtsEVars bound ((DoBind p e) :: rest) =
  freeEVars bound e ++ freeStmtsEVars (namesToSet (patVarsTc p) bound) rest
freeStmtsEVars bound ((DoAssign x e) :: rest) =
  freeEVars bound e ++ freeStmtsEVars (namesToSet [x] bound) rest
freeStmtsEVars bound ((DoFieldAssign _ _ e) :: rest) =
  freeEVars bound e ++ freeStmtsEVars bound rest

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
clauseRefs clause = clauseRefsUnder omEmpty clause

keepGroupNames : OrdMap Unit -> List String -> List String
keepGroupNames nameSet refs = filterList (r => omHasKey r nameSet) refs

filterNonSelf : String -> List String -> List String
filterNonSelf name xs = filterList (/= name) xs

-- #23 (two-hop forward): the impl-obligation-shaped entries for EVERY iface (not
-- just Num) a group's constrained-callee instantiations recorded on the call/dict
-- deltas.  Unlike numCallObls/numDictObls (which feed only Num-defaulting), these
-- feed registerSchemeObligations so a constraint FORWARDED from a constrained callee
-- (`useApp g = app2 g`, whose Num lives on the call/dict deltas, never on
-- pendingImplObligations) is recorded in schemeObligationsRef — so a caller of the
-- forwarder (`main = println (useApp (==))`) re-instantiates it (instantiateVarTracked),
-- surfacing the constraint on the caller's own delta where group Num-defaulting can
-- ground the shared ambiguous var.  Without this the forwarded var never grounds on
-- the check path and a downstream Eq/Ord obligation on it is falsely ambiguous.
-- #23 two-hop forward, VECTOR-PRESERVING.  A constraint forwarded from a constrained
-- callee lives on the pendingCallObligations delta, never in addedObls, so a caller of
-- this group must re-instantiate it from schemeObligationsRef.
--
-- A pendingCallObligations entry carries its joint `List Mono`, so it is mapped to bound
-- tyvar ids directly and the vector survives at every arity.  Routing it through a
-- synthetic single-Mono addedObls entry would flat-map a joint predicate per ARGUMENT, and
-- because each 1-ary shard lands on a bound tyvar, boundTyvarIds would succeed and
-- fabricate `Ix a` + `Ix i` alongside the real `Ix a i` (one violation reported three
-- times; `(Ix a, Ix a b, Ix b) =>` displayed).  Mapping directly also closes the UNSIGNED
-- forwarding hole, which the declared-context path cannot reach (lookupSigTvMap is None
-- for an unsigned binding).
-- #1549: both scheme-obligation channels project their entry to a PREDICATE
-- (`callPredOf` / `oblPredOf`) and map it through the ONE `vecOblOfPred` — so the
-- residual reduction §4 `gen` requires cannot be present on one channel and absent
-- from the other (this file's signature failure mode).
forwardedVecObls : ModuleCtx ->
  Bool ->
  List Int ->
  List (IfaceRef, List Mono, Option Loc) ->
  List VecObl
forwardedVecObls mctx generalizing boundIds callObls =
  flatMap
    (vecOblOfPred mctx generalizing boundIds)
    (flatMap callPredOf callObls)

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

-- One entry per predicate (#1318) — the (iface, bare
-- tyvar NAMES) pairs of a signature's `=>` constraints, ONE per constraint that has at
-- least one bare type variable ANYWHERE in its argument types, direct or NESTED
-- (`tyVarArgNames`'s `dedup (flatMap tyVarNames tys)` walks into `TyApp`/`TyFun`/`TyTuple`
-- spines, not just top-level `TyVar` arguments — S-structured-predicate-carry). So a
-- STRUCTURED-only constraint (`Tag (Wrap a) =>`, no bare argument, `a` only reachable by
-- descending into `Wrap a`) DOES carry a dict slot now.  Only a constraint whose
-- arguments are entirely ground/closed — no bare type variable anywhere in them, nested
-- or not — carries no dict slot and contributes nothing.
--
-- This list IS the dict-param cardinality of a `=>`-constrained top-level fn: it feeds
-- member-slot registration → the function-constraints table, which `dictArityOf` (define side) and
-- `inferDictAtFound` (call side) both size from.  It emits one entry per PREDICATE,
-- not per bare tyvar ARGUMENT: `Ix a b =>` is ONE dict param, matching the
-- METHOD-level channel (`methodLevelConstraintVarNames`/`constraintSlotDispatchVar`,
-- one slot per constraint) and the impl-`requires` channel (`registerReqSlots`, one
-- slot per ENTRY).  All three channels agree: one dict per predicate.  The names are kept
-- as a LIST, not collapsed to the first one here, because WHICH of them is still an abstract tyvar after body inference is not knowable
-- until member-slot registration normalizes the instantiated monos — and every abstract one
-- must still reach `activeDictVars`, or a body use dispatching on the predicate's SECOND
-- variable loses its route.
export
sigConstraints : Ty -> List (IfaceRef, List String)
sigConstraints (TyConstrained cs _) = flatMap constraintTyVars cs
sigConstraints _ = []

-- U1b (#1482): carries `constraintOrigin` (the #1110 interface-occurrence identity)
-- alongside the spelling, so `registerMember`'s slot-parallel iface list — and hence
-- every obligation `recordCallObligations` later mints from it — is identity-carrying.
constraintTyVars : Constraint -> List (IfaceRef, List String)
constraintTyVars (Constraint { constraintHead = iface, constraintArgs = tys, constraintOrigin = co }) =
  match tyVarArgNames tys
    [] => []
    ns => [(IfaceRef { irName = iface, irOrigin = co }, ns)]

tyVarArgNames : List Ty -> List String
tyVarArgNames tys = dedup (flatMap tyVarNames tys)

-- #1161 (F-3a-ii): slot-parallel to `sigConstraints` — the WHOLE predicate's argument
-- type list, ONE per slot.  `Ix a Char` and `Ix a b` are each ONE slot carrying their
-- full argument list (`[TyVar a, TyCon Char]` / `[TyVar a, TyVar b]`) — evidence for one
-- predicate, so one goal.
-- Length-parallel to sigConstraints by construction: both are `flatMap … cs` over the
-- SAME constraint list, and both emit one element per constraint that has at least one
-- bare tyvar argument.
-- Matches sigConstraints' TOP-LEVEL-`TyConstrained`-only shape deliberately, so the two
-- cannot desynchronize on a nested-constraint spine.
export
sigConstraintArgTys : Ty -> List (List Ty)
sigConstraintArgTys (TyConstrained cs _) = flatMap constraintTyVarArgs cs
sigConstraintArgTys _ = []

constraintTyVarArgs : Constraint -> List (List Ty)
constraintTyVarArgs (Constraint { constraintArgs = tys }) =
  match tyVarArgNames tys
    [] => []
    _ => [tys]

-- like constraintVarMonos but KEEPS the iface name paired with each constraint var's
-- mono (slot order preserved), so registerMember can register call-obligation ifaces.
-- S-dict-arity-contract: the payload is now the predicate's WHOLE bare-tyvar mono list,
-- one entry per predicate.  An entry survives when at least one of its names is in
-- [tvMap] (the drop rule `constraintVarArgMonos` mirrors exactly); the monos of the
-- names that are absent are simply not carried, which is what the per-name walk did.
export
constraintVarIfaceMonos : List (IfaceRef, List String) ->
  List (String, Mono) ->
  List (IfaceRef, List Mono)
constraintVarIfaceMonos [] _ = []
constraintVarIfaceMonos ((iface, names) :: rest) tvMap =
  match constraintNameMonos names tvMap
    [] => constraintVarIfaceMonos rest tvMap
    monos => (iface, monos) :: constraintVarIfaceMonos rest tvMap

-- #1161 (F-3a-ii): as constraintVarIfaceMonos, but yields each kept slot's predicate
-- argument vector as MONOS at the signature instantiation.  Drops exactly the slots
-- constraintVarIfaceMonos drops (same `lookupAssoc name tvMap` test, same walk), so the
-- two lists stay slot-parallel.
-- Resolves arguments under the instance's own [sigVars] and [tvMap], so a row or an
-- authority the context names is the one the signature's body names, and NOT with
-- `constraintArgMonos` — the latter
-- returns `None` for any argument that is not a bare type variable, i.e. exactly the
-- concrete `Char` in `Ix a Char` that is the whole point of recording the vector.
-- Every tyvar NAME reachable inside an argument is in [tvMap]: instantiateSigTracked
-- builds it from `tyVarNamesWithConstraints`, whose constraint half
-- (`constraintArgVarNames`) is a full structural `tyVarNames` walk of each argument —
-- so the interior `b` of `List b` is mapped, and the conversion's unmapped-var →
-- `TCon n` fallback is unreachable here.
export
constraintVarArgMonos : ModuleCtx ->
  List (IfaceRef, List String) ->
  List (List Ty) ->
  SigVars ->
  List (String, Mono) ->
  List (List Mono)
constraintVarArgMonos mctx reqs argLists sigVars tvMap = go reqs argLists
  where
    go [] _ = []
    go _ [] = []
    go ((_, names) :: rest) (args :: argsRest) =
      match constraintNameMonos names tvMap
        [] => go rest argsRest
        _ =>
          let tys : List Ty = args
          map (fromAstTypeE mctx sigVars tvMap) tys :: go rest argsRest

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
-- monomorphic whether or not it is signed.  The letrec flag argument is retained
-- for the caller signature; it does not influence the decision.
export
sccSchemes : TcEnv ->
  List (String, Ty) ->
  Bool ->
  List (Int, AuthResidual) ->
  Int ->
  List (ScopedMember, Option Obstacle) ->
  List (String, Scheme)
sccSchemes env _sigs _isLetrec residuals index0 members =
  each
    ((member, obstacle) =>
      if isSome obstacle then
        keepOneType env.teDyn (memberForce member) member.smMono)
    members
  go index0 members
  where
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
        if isVal && isNonEmptyL (escapedSigVariables env member) then
          optionOr inferred (contractSchemeOf member)
        else
          inferred
      (m, published) :: go (index + 1) rest

-- The scheme a signature states.  A member `checkSigsEscaped` rejects is
-- published at it, so its uses are not reported for the same mistake.
contractSchemeOf : ScopedMember -> Option Scheme
contractSchemeOf member =
  map (binding => binding.ebValue.vsScheme) member.smRecursive.value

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
residualsOf : Int -> List (Int, AuthResidual) -> List AuthResidual
residualsOf index residuals =
  flatMap ((owner, r) => if owner == index then [r] else []) residuals

-- a top-level clause is a value if it has params (function) or a non-expansive RHS
memberClauseIsValue : TcEnv -> (List Pat, Expr) -> Bool
memberClauseIsValue env ([], rhs) = isNonexpansive env rhs
memberClauseIsValue _env (_, _) = True

-- ── polymorphic signature over an expansive body ─────────────────────────────
-- HM-CORE-SEMANTICS §1 clause 4 / DICT-SEMANTICS §4.1 G2.  A signed member whose
-- signature declares a variable (a type, a row or an authority: the value
-- restriction keeps all three) but whose clauses are not syntactic values
-- cannot generalize to what it declares: `sccSchemes` keeps it monomorphic, and
-- the declared scheme would otherwise be exported over a body that carries no
-- dictionary parameter — `check` narrowed it silently to its first use while
-- `build` panicked on an unbound witness (the former "point-free constrained
-- CAF", `sumOf : (Foldable t, Num a) => t a -> a ; sumOf = fold (+) 0`).  Reject
-- at the definition and name the remedy.
export
checkSigsOverExpansive : TcEnv -> List (ScopedMember, Option Obstacle) -> Unit
checkSigsOverExpansive env members = each check members
  where
    check (_, None) = ()
    check (member, Some obstacle) =
      if isNonEmptyL member.smDeclaredVars.value then
        each
          (ty =>
            pushTypeError
              env.teDyn.dcModule
              TSigOverExpansive
              (sigOverExpansiveMsg member.smName ty (evaluatedOnce obstacle)))
          (declaredTypeOf env.teDyn.dcModule member.smName)

evaluatedOnce : Obstacle -> Option String
evaluatedOnce ExpansiveForm = None
evaluatedOnce (EvaluatedReference name) = Some name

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
      valueObstacle
        env
        marks
        (_ => memberAbstracts env.teDyn.dcModule marks member)
        member.smMono
        (memberBodies (clausesOf member.smName grouped)),
    ))
    members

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
export
checkSigsTooGeneral : ModuleCtx ->
  List (String, Ty, List (String, Mono)) ->
  Unit
checkSigsTooGeneral _mctx [] = ()
checkSigsTooGeneral mctx ((m, ty, tvs) :: rest) =
  checkSigTooGeneral mctx m ty tvs
  checkSigsTooGeneral mctx rest

checkSigTooGeneral : ModuleCtx -> String -> Ty -> List (String, Mono) -> Unit
checkSigTooGeneral mctx name ty tvs =
  let tvarIds = sigTvarIds (map snd tvs)
  match groundedSignatureVariable tvs
    Some (vname, actual) =>
      pushTypeErrorOnceAt
        mctx
        TTypeTooGeneral
        (firstTyLoc ty)
        (groundedSigVarMsg vname name actual)
    None =>
      if hasDupI tvarIds then
        pushTypeError mctx TTypeTooGeneral (sigTooGeneralMsg name ty)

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
--       (schemeObligationsOf / forwardedVecObls) are NOT merged in — they are
--       CHECKED as entailed by the declared context (checkSigConstraintCoverage);
--       a body that genuinely needs MORE than the signature declares is a def-site
--       type error (T-MISSING-CONSTRAINT), not a silent widening.
--   • UNSIGNED binding → no declared context exists, so the inferred principal
--       context stands: direct body dispatch (schemeObligationsOf) plus any
--       constraint forwarded from a constrained callee (forwardedVecObls).  Its
--       inferred constraints are promoted, not checked (see checkSigConstraintOne).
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
registerSchemeObligations mctx defIds regs sigTvMaps callObls addedObls xs0 = go xs0
  where
    go [] = ()
    go ((m, sch) :: rest) =
      -- Record this binding's QUANTIFIED (generalized) var ids as
      -- caller-deferrable.  A var this binding ∀-quantifies is FORWARDED to its callers
      -- (each use re-instantiates it fresh), so an end-of-run call obligation carrying
      -- that exact id is this binding's own deferred predicate — undeterminedGoalExempt
      -- defers it into the scheme instead of a spurious `Ambiguous instance` reject.
      -- CRITICAL (S0 #855-review): this uses the POST-generalization `schemeIds`, NOT the
      -- pre-generalization member monos.  A value-restricted intermediate (`let x = mk n`,
      -- `mk : Int -> a`) does NOT quantify its var (`Forall []`), so an escaped ambiguous
      -- var never enters this set and the undetermined-goal verdict rejects it (a1_greet/a1_letleak).
      mctx.mcCells.deferrableVarIds :=
        idSetInsertAll (schemeIds sch) mctx.mcCells.deferrableVarIds.value
      let obs =
        dedupVecObls
          (schemeOblsForMember mctx regs sigTvMaps callObls addedObls m sch)
      if isEmptyL obs then
        ()
      else
        let defId = optionOr 0 (omLookup m defIds)
        mctx.mcCells.schemeObligationsRef :=
          ((m, defId), obs) :: mctx.mcCells.schemeObligationsRef.value
      go rest

-- #619: a SIGNED binding's scheme context is EXACTLY its declared `=>` predicates
-- (authoritative); an UNSIGNED binding's is its inferred principal context (direct
-- dispatch + forwarded).  Signedness is `lookupSigTvMap … = Some` — true for any
-- signed member, including a signed binding with an EMPTY `=>` (whose declared
-- context is correctly empty), which is what distinguishes it from an unsigned one.
schemeOblsForMember : ModuleCtx ->
  List ConstraintReg ->
  List (String, Ty, List (String, Mono)) ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  String ->
  Scheme ->
  List VecObl
schemeOblsForMember mctx regs sigTvMaps callObls addedObls m sch =
  match lookupSigTvMap m sigTvMaps
    Some _ => declaredSchemeOblsFor mctx regs sigTvMaps m (schemeIds sch)
    None =>
      schemeObligationsOf mctx True (schemeIds sch) addedObls
        ++ forwardedVecObls mctx True (schemeIds sch) callObls

-- the DECLARED `=>` predicates of signed member [m], each as its argument vector of
-- scheme-quantified tyvar ids.  A predicate is kept only if EVERY argument is a plain
-- tyvar that instantiated to one of this scheme's quantified vars: a concrete-grounded
-- argument (`Sz Int =>`) carries no per-use obligation here, and a partial vector would
-- be a different predicate.  An unsigned member contributes nothing.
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
-- At least one bare bound tyvar is REQUIRED: a fully ground declared context (`Sz Int =>`)
-- carries no per-use obligation on this channel and stays dropped, which keeps the
-- narrowing to the shape the issue is about.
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
  if isEmptyL ids
    || not (allList (declaredOblArgOk (i => containsI i boundIds)) monos) then
    []
  else
    [VecObl { voIface = ifref, voIds = ids, voArgs = monos }]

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
-- present in [tvMap] (a concrete-grounded argument like `Sz Int =>` carries no
-- per-use obligation here).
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
-- Keyed on the SPELLING (`voIface.irName`), deliberately: this dedup decides what a
-- binding's DISPLAYED and re-instantiated scheme context is, and keying it on identity
-- would split one printed `Num a =>` into two.  U1b (#1482) carries identity through the
-- payload without changing what counts as the same entry.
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
-- before and identical on bare-tyvar vectors (the shape `dedupVecObls`' spelling caveat
-- above is about), so a printed `Num a =>` still does not split.
vecOblKey : VecObl -> String
vecOblKey o =
  "\{lenKey o.voIface.irName}\{joinWith "," (map intToString o.voIds)}|\{joinWith "," (map oblArgKey o.voArgs)}"

-- membership of ONE vector in the DECLARED set (reportUncoveredVec) — not a
-- dedup, and the declared set is a handful of entries, so it stays a scan.
containsVecObl : VecObl -> List VecObl -> Bool
containsVecObl _ [] = False
containsVecObl o (o2 :: rest) =
  sameIfaceDecl o.voIface o2.voIface && o.voIds == o2.voIds
    || containsVecObl o rest

-- the (iface, var-id VECTOR) entries of the obligations whose discriminating monos are
-- all quantified ids of this scheme.  Deduped on (iface, ids).
schemeObligationsOf : ModuleCtx ->
  Bool ->
  List Int ->
  List UObligation ->
  List VecObl
schemeObligationsOf mctx generalizing boundIds obls =
  flatMap
    (vecOblOfPred mctx generalizing boundIds)
    (flatMap (oblPredOf mctx.mcGraph) obls)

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
-- predicate; and because `pushTypeErrorOnceAt` dedups on the message, that badly-located
-- push WINS over the well-located one a later resolver drain would emit.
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
-- `dedupVecObls`, `reportUncoveredVec`) see, for each shape, precisely the shape they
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

-- shatter vector obligations into (interface declaration, id) pairs — the currency of the
-- coverage subset test.  See checkSigConstraintCoverage's header.
-- A signed body's inferred predicate is covered only by the same interface declaration;
-- same spelling from a foreign module is not evidence.
pairsOfVecObls : List VecObl -> List (IfaceRef, Int)
pairsOfVecObls [] = []
pairsOfVecObls (o :: rest) =
  map (id => (o.voIface, id)) o.voIds ++ pairsOfVecObls rest

-- ── signature-constraint soundness check ─────────────────────────────────────
-- For each SIGNED member, the interface constraints its body INFERS on the
-- member's own quantified vars must be covered by the DECLARED `=>` context,
-- closed under the interface `requires` (superclass) graph.  An uncovered
-- inferred constraint ⇒ def-site type_error (the constraint analogue of
-- checkEffectEscape).  Under #619 DECLARED-ONLY this is the SOLE enforcement of the
-- body's inferred obligations: registerSchemeObligations does not merge them into
-- the scheme, so a body needing more than its signature declares is caught HERE or
-- silently severed.  The inferred obligations are the UNION of the flat-path
-- (schemeObligationsOf over addedObls), the FORWARDED path (forwardedVecObls over the
-- constrained-callee call delta — #619: a signed forwarder that under-declares is not
-- backstopped by the union, so it must be checked here), and the marked-path
-- (inferredConstraintIds + ifaceForInferredId) sources — a return-position-method
-- constraint lands only in the last.
-- #607: the PAIR test runs in (iface, var-id) currency on both sides — a multi-param
-- predicate is shattered per argument before the subset test (pairsOfVecObls /
-- declaredPairsFor).  Shattering both sides is sound for a COVERAGE (subset) question
-- — declared `Ix a i` covers inferred `Ix a` and `Ix i` — and it makes the reject
-- direction live at n>=2.  On its own it UNDER-rejects the exotic cross-pairing
-- (declared `Ix a b, Ix c d` vs inferred `Ix a d`: all four pairs a,b,c,d are declared,
-- so pair coverage passes though the JOINT `Ix a d` is undeclared).
-- #619/#607 item 4: reportUncoveredVec closes that gap — an inferred JOINT vector
-- (arity >= 2) whose EXACT argument vector is not among the declared vectors
-- (vector-valued superclass closure, censusSuperCloseVec) is
-- uncovered, and is reported when the pair test did not already flag one of its args.
export
checkSigConstraintCoverage : ModuleCtx ->
  List ConstraintReg ->
  List (String, Ty) ->
  List (String, Ty, List (String, Mono)) ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  List (String, Scheme) ->
  Unit
checkSigConstraintCoverage mctx regs sigs tvMaps callObls added xs0 = go xs0
  where
    go [] = ()
    go ((m, sch) :: rest) =
      checkSigConstraintOne mctx regs sigs tvMaps callObls added m sch
      go rest

checkSigConstraintOne : ModuleCtx ->
  List ConstraintReg ->
  List (String, Ty) ->
  List (String, Ty, List (String, Mono)) ->
  List (IfaceRef, List Mono, Option Loc) ->
  List UObligation ->
  String ->
  Scheme ->
  Unit
checkSigConstraintOne mctx regs _sigs sigTvMaps callObls addedObls m sch =
  match omLookup m mctx.mcCells.sigTyMapRef.value
    None => ()  -- unsigned member: its inferred constraints are promoted, not checked
    Some _ =>
      let declaredPairs =
        censusSuperClose mctx.mcGraph (declaredPairsFor m regs)
      let boundIds = schemeIds sch
      let bodyVecs =
        quantifiedVecObls
          boundIds
          (schemeObligationsOf mctx False boundIds addedObls)
      let fwdVecs =
        quantifiedVecObls
          boundIds
          (forwardedVecObls mctx False boundIds callObls)
      let inferredB = inferredIfacePairs mctx m boundIds
      let inferred =
        dedupIfacePairs
          (pairsOfVecObls bodyVecs ++ pairsOfVecObls fwdVecs ++ inferredB)
      reportUncovered mctx m sigTvMaps declaredPairs inferred
      let declaredVecs =
        censusSuperCloseVec
          mctx.mcGraph
          (declaredSchemeOblsFor mctx regs sigTvMaps m boundIds)
      reportUncoveredVec
        mctx
        m
        sigTvMaps
        declaredPairs
        declaredVecs
        (bodyVecs ++ fwdVecs)

-- The vectors over [boundIds] alone.  A signature can declare no predicate on a
-- variable it does not quantify, so a residual that mentions one is never this
-- check's to cover: its verdict is the undetermined goal's, or `checkSigVarGoals`'.
quantifiedVecObls : List Int -> List VecObl -> List VecObl
quantifiedVecObls boundIds vecs =
  filterList
    (o =>
      allList (id => containsI id boundIds) (flatMap monoUnboundIds o.voArgs))
    vecs

-- inferred (iface, id) pairs from the marked path: each inferred constraint var id
-- paired with its recovered iface (skip an id whose iface can't be recovered).
inferredIfacePairs : ModuleCtx -> String -> List Int -> List (IfaceRef, Int)
inferredIfacePairs mctx m boundIds =
  flatMap (pairIface mctx m) (inferredConstraintIds mctx m boundIds)

pairIface : ModuleCtx -> String -> Int -> List (IfaceRef, Int)
pairIface mctx m id =
  let ir = ifaceForInferredId mctx m id
  match ir.irName
    "" => []
    _ => [(ir, id)]

-- the declared (iface, id) constraint pairs of member m: each declared constraint
-- mono normalized to its surviving tyvar id (single-param shape; concrete-grounded
-- constraints — no tyvar — carry no dict slot and are skipped).
declaredPairsFor : String -> List ConstraintReg -> List (IfaceRef, Int)
declaredPairsFor m regs = flatMap declaredPairOne (regIfaceMonosFor m regs)

-- #1161 (F-3a-ii): a reg is a triple, so its (iface, mono) component needs a named
-- accessor (`snd`/`lookupAssoc` do not apply).  Both spellings — first-match by name,
-- and the whole-list projection — are what the two consumers need.
regIfaceMonosFor : String -> List ConstraintReg -> List (IfaceRef, List Mono)
regIfaceMonosFor _ [] = []
regIfaceMonosFor m (reg :: rest)
  | m == reg.crName = reg.crIfaceMonos
  | otherwise = regIfaceMonosFor m rest

declaredPairOne : (IfaceRef, List Mono) -> List (IfaceRef, Int)
declaredPairOne (iface, monos) = map (id => (iface, id)) (abstractSlotIds monos)

-- Superclass closure over declared (iface, id) slots, so prelude super chains
-- (Applicative requires Mappable, Thenable requires Applicative, …) are included.  It
-- only feeds the read-only subset test; no dict slot comes from it.
censusSuperClose : GraphCtx -> List (IfaceRef, Int) -> List (IfaceRef, Int)
censusSuperClose gctx declared =
  map
    (n => (n.superIface, n.superPayload))
    (superClosure
      (superLookup gctx)
      censusSuperStep
      (iface id => ifacePairKey (iface, id))
      declared)

-- A super shares the sub-predicate's lead id (0 for a nullary super) when every one of
-- its parameters is one of the sub's type parameters.
censusSuperStep : List String -> Int -> Super -> Option Int
censusSuperStep typarams id (Super { superParams = params, ... })
  | not (all (p => contains p typarams) params) = None
  | isEmptyL params = Some 0
  | otherwise = Some id

-- #619/#607 item 4: VECTOR-valued superclass closure over declared constraint vectors.
-- Unlike censusSuperClose (which collapses each predicate to per-arg pairs), this
-- preserves the whole argument vector, so an inferred JOINT predicate can be tested for
-- membership as a unit — the exotic cross-pairing `Ix a d` is NOT a member of
-- {`Ix a b`, `Ix c d`} even though every one of its args appears in some declared
-- predicate.  Ungated, like censusSuperClose.  The interface's type parameters map
-- POSITIONALLY onto a predicate's ids, so a multi-param super carries the right per-arg
-- ids; a super's ground argument positions are not recovered.
censusSuperCloseVec : GraphCtx -> List VecObl -> List VecObl
censusSuperCloseVec gctx declared =
  map
    vecOblOfNode
    (superClosure
      (superLookup gctx)
      censusVecSuperStep
      (iface payload =>
        vecOblKey
          (vecOblOfNode SuperNode {
            superPath = [],
            superIface = iface,
            superPayload = payload,
          }))
      (map (o => (o.voIface, (o.voIds, o.voArgs))) declared))

censusVecSuperStep : List String ->
  (List Int, List Mono) ->
  Super ->
  Option (List Int, List Mono)
censusVecSuperStep typarams (ids, _) (Super { superParams = params, ... }) =
  map (mapped => (mapped, [])) (mapAll (p => lookupPos p typarams ids) params)

vecOblOfNode : SuperNode (List Int, List Mono) -> VecObl
vecOblOfNode n =
  let (ids, args) = n.superPayload
  VecObl { voIface = n.superIface, voIds = ids, voArgs = args }

-- one type_error per inferred JOINT vector (arity >= 2) whose exact vector the declared
-- (super-closed) set does not contain.  Skipped when the pair test already flagged one
-- of the vector's args (allPairsIn False) — so a genuinely absent constraint reports
-- ONCE, via reportUncovered, and only the cross-pairing (all args present, joint
-- vector absent) reports here.  Arity < 2 is fully handled by the pair test.
reportUncoveredVec : ModuleCtx ->
  String ->
  List (String, Ty, List (String, Mono)) ->
  List (IfaceRef, Int) ->
  List VecObl ->
  List VecObl ->
  Unit
reportUncoveredVec mctx m sigTvMaps declaredPairs declaredVecs xs0 = go xs0
  where
    go [] = ()
    go (o :: rest) =
      if listLen o.voIds < 2 then
        ()
      else if containsVecObl o declaredVecs then
        ()
      else if not (allPairsIn o.voIface o.voIds declaredPairs) then
        ()
      else
        pushTypeError
          mctx
          TMissingConstraint
          (missingConstraintVecMsg
            m
            o.voIface.irName
            (map (varNameForId sigTvMaps m) o.voIds))
      go rest

allPairsIn : IfaceRef -> List Int -> List (IfaceRef, Int) -> Bool
allPairsIn iface ids declaredPairs =
  allList (id => containsIfacePair (iface, id) declaredPairs) ids

-- one type_error per inferred (iface, id) not covered by the declared-closed set.
reportUncovered : ModuleCtx ->
  String ->
  List (String, Ty, List (String, Mono)) ->
  List (IfaceRef, Int) ->
  List (IfaceRef, Int) ->
  Unit
reportUncovered mctx m sigTvMaps declared xs0 = go xs0
  where
    go [] = ()
    go ((iface, id) :: rest) =
      if containsIfacePair (iface, id) declared then
        ()
      else
        pushTypeError
          mctx
          TMissingConstraint
          (missingConstraintMsg m iface.irName (varNameForId sigTvMaps m id))
      go rest

containsIfacePair : (IfaceRef, Int) -> List (IfaceRef, Int) -> Bool
containsIfacePair _ [] = False
containsIfacePair (i, d) ((i2, d2) :: rest) =
  sameIfaceDecl i i2 && d == d2 || containsIfacePair (i, d) rest

dedupIfacePairs : List (IfaceRef, Int) -> List (IfaceRef, Int)
dedupIfacePairs xs = dedupBy ifacePairKey xs

ifacePairKey : (IfaceRef, Int) -> String
ifacePairKey (iface, id) =
  regKeyRender (regKeyOfTab (oblIfaceKey iface)) ++ intToString id

-- The names a declaration's bodies read that no binder inside the declaration
-- binds: a clause's, impl method's or `prop`'s own parameters, and every `where`,
-- `let`, lambda, arm, guard and `do` binder in the body, are not references
-- (`freeEVars`).  The declaration's own name is not bound here: it is a top-level name.
export
declRefNames : Decl -> List String
declRefNames (DAttrib _ d) = declRefNames d
declRefNames (DFunDef _ _ ps body _ _) = clauseRefsUnder omEmpty (ps, body)
declRefNames (DProp _ _ params body) =
  freeEVars (namesToSet (propParamNamesTc params) omEmpty) body
declRefNames (DTest _ _ body) = freeEVars omEmpty body
declRefNames (DLetGroup _ binds) = flatMap (freeLetBindEVars omEmpty) binds
declRefNames (DImpl { methods, ... }) = flatMap implMethodEVars methods
declRefNames (DInterface { methods, ... }) = flatMap ifaceMethodEVars methods
declRefNames _ = []

implMethodEVars : ImplMethod -> List String
implMethodEVars (ImplMethod _ ps body) = clauseRefsUnder omEmpty (ps, body)

ifaceMethodEVars : IfaceMethod -> List String
ifaceMethodEVars (IfaceMethod _ _ d _) = match d
  Some (MethodDefault clauses) => clausesRefsUnder omEmpty clauses
  None => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "reverse" false) (mem "sortBy" false) (mem "zip" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "OblProjection" true) (mem "GoalReach" true) (mem "BindingRole" true) (mem "BuiltinClass" true) (mem "Predicate" true) (mem "UObligation" true) (mem "ConstraintReg" false) (mem "DeclEnvModule" false) (mem "DynCtx" false) (mem "GoalPayload" true) (mem "GraphCtx" false) (mem "ImplRow" true) (mem "InstRef" true) (mem "ModuleCtx" false) (mem "Obligation" false) (mem "ReqWalk" false) (mem "ScopedMember" false) (mem "SigVars" false) (mem "SiteKind" true) (mem "siteFor" false) (mem "TcEnv" false) (mem "ReqStep" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "abstractSlotIds" false) (mem "boundTyvarIds" false) (mem "cohApply" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "declaredOblArgOk" false) (mem "dedupI" false) (mem "hasDupI" false) (mem "headsUnifier" false) (mem "isBareTyvarMono" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "oblArgKey" false) (mem "patVarsListTc" false) (mem "patVarsTc" false) (mem "propParamNamesTc" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "sigCellsOf" false) (mem "sigTvarIds" false) (mem "tyvarId" false) (mem "tyVarNames" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "annotTooGeneralMsg" false) (mem "groundedSigVarMsg" false) (mem "letRecNonFunctionMsg" false) (mem "localCyclicValueMsg" false) (mem "missingConstraintMsg" false) (mem "missingConstraintVecMsg" false) (mem "escapedSigVarsMsg" false) (mem "sigOverExpansiveMsg" false) (mem "sigTooGeneralMsg" false) (mem "siblingSharedSigVarMsg" false) (mem "varNameForId" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "ceLookupAt" false) (mem "ceRowOrd" false) (mem "envAlphaLets" false) (mem "extendLocalVar" false) (mem "funClausePair" false) (mem "funDefs" false) (mem "ieRowIface" false) (mem "ieRowInst" false) (mem "ieRowOrd" false) (mem "ieRowTys" false) (mem "ieRowsOwnedBy" false) (mem "ifaceTabKey" false) (mem "implMethodNameTc" false) (mem "lookupCtor" false) (mem "namesToSet" false) (mem "oblIfaceKey" false) (mem "originMethodName" false) (mem "sameIfaceDecl" false) (mem "seedAlphaLets" false) (mem "superLookup" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "boundaryOwnsOpen" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorOnceAt" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "escapedVariables" false) (mem "freeGenVars" false) (mem "generalizeBindingDeclared" false) (mem "lowerAuthLevels" false) (mem "lowerRowLevels" false) (mem "lowerToCurrent" false) (mem "quantifiesNothing" false) (mem "unifyInto" false) (mem "wantAuthorityWith" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false) (mem "sigConstraintsOf" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "constraintNameMonos" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "goalGivenAt" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "determinedGoalInstance" false) (mem "freshRowHeadsTvs" false) (mem "goalCandidates" false) (mem "goalIsProjection" false) (mem "goalReach" false) (mem "goalRows" false) (mem "occurrenceParamMonos" false) (mem "rowHeadMatches" false) (mem "selectedRowReqMatch" false) (mem "reqWalkEnter" false) (mem "reqWalkMemo" false) (mem "reqWalkSeed" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalVarsAllHeld" false) (mem "goalsSince" false) (mem "isLocalAbsName" false) (mem "localSourceName" false) (mem "methodReturnArgs" false) (mem "reqToObligation" false) (mem "uOblArgs" false) (mem "noteWalkGoalFollowed" false) (mem "solvedCleanly" false) (mem "walkGoalFollowed" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "callPredOf" false) (mem "ifaceForInferredId" false) (mem "inferredConstraintIds" false) (mem "oblPredOf" false) (mem "predsLeftOver" false) (mem "residualBoundPreds" false) (mem "undeterminedGoalExempt" false) (mem "prerequisiteOnWalk" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "scopeRolesOf" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "clausesAt" false) (mem "clausesOf" false) (mem "evOrdinal" false))))
(DUse false (UseGroup ("types" "tc_init") ((mem "InitViolation" true) (mem "localCycles" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "ctorHeadShaped" false) (mem "isSyntacticValue" false) (mem "valueReferences" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "Constraint" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" true) (mem "MethodDefault" true) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "Require" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "firstTyLoc" false) (mem "identModule" false) (mem "letBindName" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "pureRow" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "ScopeRoles" true))))
(DUse false (UseGroup ("types" "superclass") ((mem "SuperNode" true) (mem "lookupPos" false) (mem "mapAll" false) (mem "superClosure" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lenKey" false) (mem "listLen" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig false "idSetInsertAll" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "idSetInsertAll" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "idSetInsertAll" ((PCons (PVar "i") (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "idSetInsertAll") (EVar "rest")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "m"))))
(DTypeSig true "isNonexpansive" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isNonexpansive" ((PVar "env") (PVar "e")) (EApp (EApp (EVar "isSyntacticValue") (EApp (EVar "isDeclaredCtorHead") (EVar "env"))) (EVar "e")))
(DTypeSig false "isDeclaredCtorHead" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isDeclaredCtorHead" ((PVar "env") (PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "Ref"))) (EApp (EVar "ctorHeadShaped") (EVar "name"))) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "name")))))
(DData Public "GoalMarks" () ((variant "GoalMarks" (ConNamed (field "gmGoals" (TyCon "Int")) (field "gmObls" (TyCon "Int")) (field "gmCalls" (TyCon "Int"))))) ())
(DData Public "Obstacle" () ((variant "ExpansiveForm" (ConPos)) (variant "EvaluatedReference" (ConPos (TyCon "String")))) ())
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
(DTypeSig true "localIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))))
(DFunDef false "localIsValue" ((PVar "env") (PVar "marks") (PVar "name") (PVar "t") (PVar "bodies")) (EBlock (DoLet false false (PVar "abstracts") (ELam (PWild) (EBinOp "&&" (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EApp (EApp (EVar "abstractsOverOwn") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EVar "t"))))) (DoExpr (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "valueObstacle") (EVar "env")) (EVar "marks")) (EVar "abstracts")) (EVar "t")) (EVar "bodies"))))))
(DTypeSig false "abstractsOverOwn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "abstractsOverOwn" ((PVar "mctx") (PVar "marks") (PVar "t")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "dedupI") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t")))) (DoExpr (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "predsLeftOver") (EVar "mctx")) (EVar "own")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls"))))))
(DTypeSig false "memberAbstracts" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "ScopedMember") (TyCon "Bool")))))
(DFunDef false "memberAbstracts" ((PVar "mctx") (PVar "marks") (PVar "member")) (EIf (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EApp (EVar "any") (ELam ((PVar "ty")) (EApp (EApp (EVar "anyList") (EVar "constraintOverVariable")) (EApp (EVar "sigConstraintsOf") (EVar "ty"))))) (EApp (EApp (EVar "declaredTypeOf") (EVar "mctx")) (EFieldAccess (EVar "member") "smName"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "abstractsOverOwn") (EVar "mctx")) (EVar "marks")) (EFieldAccess (EVar "member") "smMono")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "constraintOverVariable" (TyFun (TyCon "Constraint") (TyCon "Bool")))
(DFunDef false "constraintOverVariable" ((PVar "c")) (EApp (EApp (EVar "anyList") (ELam ((PVar "arg")) (EApp (EVar "isSome") (EApp (EVar "constraintArgVarName") (EVar "arg"))))) (EFieldAccess (EVar "c") "constraintArgs")))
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
(DFunDef false "matchedInstance" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rigidIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "omEmpty"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EVar "candidates")) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EApp (EVar "rowHeadMatches") (EVar "mctx")) (EVar "args")) (EVar "row")))) (EApp (EVar "Some") (EVar "row"))) (arm PWild () (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))))))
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
(DFunDef false "clausesDenoteValue" ((PVar "mctx") (PVar "seen") (PVar "mid") (PVar "clauses")) (ELetGroup ((lgb "denotes" (clause ((PTuple (PList) (PVar "rhs"))) (EBinOp "&&" (EApp (EApp (EVar "isSyntacticValue") (EApp (EApp (EVar "declaredCtorIn") (EVar "mctx")) (EVar "mid"))) (EVar "rhs")) (EApp (EApp (EVar "allList") (EApp (EApp (EApp (EVar "declaredRefIsValue") (EVar "mctx")) (EVar "seen")) (EVar "mid"))) (EApp (EVar "valueReferences") (EVar "rhs"))))) (clause (PWild) (EVar "True")))) (EApp (EApp (EVar "allList") (EVar "denotes")) (EVar "clauses"))))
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
(DFunDef false "identIsValue" ((PVar "mctx") (PVar "seen") (PAs "i" (PCon "Ident" (PCon "NsValue") PWild (PVar "name")))) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "identModule") (EVar "i"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "home") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deOrdIndex"))) (ELam ((PVar "ord")) (EApp (EApp (EVar "declaringModule") (EVar "mctx")) (EVar "ord"))))) (DoExpr (EMatch (EVar "home") (arm (PCon "None") () (EBinOp "==" (EVar "mid") (ELit (LString "runtime")))) (arm (PCon "Some" (PVar "m")) ((GBool (EApp (EApp (EVar "anyList") (EApp (EVar "declaresUnconstrained") (EVar "name"))) (EApp (EApp (EVar "map") (EVar "bareDecl")) (EFieldAccess (EVar "m") "demDecls"))))) (EVar "True")) (arm (PCon "Some" (PVar "m")) () (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "clausesNamed") (EVar "name")) (EFieldAccess (EVar "m") "demDecls"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen"))) (EApp (EVar "isNonEmptyL") (EVar "clauses"))) (EApp (EApp (EApp (EApp (EVar "clausesDenoteValue") (EVar "mctx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (EFieldAccess (EVar "m") "demId")) (EVar "clauses"))))))))))
(DFunDef false "identIsValue" ((PVar "_mctx") PWild PWild) (EVar "False"))
(DTypeSig false "clausesNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesNamed" ((PVar "name") (PVar "decls")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EBinOp "==" (EApp (EVar "fst") (EVar "d")) (EVar "name")))) (EApp (EVar "funDefs") (EVar "decls")))))
(DTypeSig false "declaresUnconstrained" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declaresUnconstrained" ((PVar "name") (PCon "DTypeSig" PWild (PVar "n") (PVar "ty") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "isEmptyL") (EApp (EVar "sigConstraintsOf") (EVar "ty")))))
(DFunDef false "declaresUnconstrained" ((PVar "name") (PCon "DExtern" (PVar "d"))) (EBinOp "==" (EFieldAccess (EVar "d") "edName") (EVar "name")))
(DFunDef false "declaresUnconstrained" (PWild PWild) (EVar "False"))
(DTypeSig false "dictGoalIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyFun (TyCon "Obligation") (TyCon "Bool"))))))
(DFunDef false "dictGoalIsValue" ((PVar "env") (PVar "name") (PVar "ref") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPDictApp" (PVar "app")) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "app") "pdaMonos")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "app") "pdaIfaces")) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "iface") (PVar "args"))) (EApp (EApp (EApp (EVar "goalIsOpen") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "app") "pdaIfaces")) (EFieldAccess (EVar "app") "pdaArgVecs"))))) (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EFieldAccess (EVar "app") "pdaOccurrence"))) (EApp (EApp (EApp (EVar "calleeIsValue") (EVar "env")) (EVar "name")) (EVar "ref")))))) (arm PWild () (EVar "True"))))
(DTypeSig false "calleeIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Bool")))))
(DFunDef false "calleeIsValue" ((PVar "env") (PVar "name") (PVar "ref")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EApp (EVar "envAlphaLets") (EVar "env"))) (arm (PCon "Some" (PCon "ALet" (PVar "rhs"))) () (EBinOp "&&" (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "takesEvidence")) (EApp (EVar "valueReferences") (EVar "rhs")))))) (arm (PCon "Some" (PCon "AParam")) () (EVar "True")) (arm PWild () (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EVar "ref") (arm (PCon "Global" (PVar "i")) () (EApp (EApp (EApp (EVar "identIsValue") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "omEmpty")) (EVar "i"))) (arm (PCon "Local" PWild) () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "genBindingRestricted" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))))
(DFunDef false "genBindingRestricted" ((PVar "dyn") (PVar "declared") (PVar "residual") (PVar "isValue") (PVar "force") (PVar "t")) (EIf (EVar "isValue") (EApp (EApp (EApp (EApp (EApp (EVar "generalizeBindingDeclared") (EVar "dyn")) (EVar "declared")) (EVar "residual")) (EVar "force")) (EVar "t")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "keepOneType") (EVar "dyn")) (EVar "force")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "lowerAuthLevels") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EFieldAccess (EVar "r") "arLower"))) (DoExpr (EApp (EApp (EVar "lowerAuthLevels") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EFieldAccess (EVar "r") "arUpper"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wantAuthorityWith") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EVar "r") "arExact")) (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper")))))) (EVar "residual"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EListLit)) (EListLit)) (EListLit)) (EListLit)) (EVar "force")) (EVar "t")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "keepOneType" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "keepOneType" ((PVar "dyn") (PVar "force") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "lowerRowLevels") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EVar "force")))))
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
(DTypeSig false "isSyntacticLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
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
(DTypeSig true "generalizeGroup" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "AuthResidual"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Scheme")))) (TyCon "TcEnv"))))))
(DFunDef false "generalizeGroup" ((PVar "env") (PVar "marks") (PVar "residuals") (PVar "members")) (EBlock (DoLet false false (PVar "judged") (EApp (EApp (EVar "map") (EApp (EApp (EVar "judgeLetBind") (EVar "env")) (EVar "marks"))) (EVar "members"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "mono") (PVar "isVal"))) (EIf (EApp (EVar "not") (EVar "isVal")) (EApp (EApp (EApp (EVar "keepOneType") (EFieldAccess (EVar "env") "teDyn")) (EVar "pureRow")) (EVar "mono")) (ELit LUnit)))) (EVar "judged"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "generalizeJudged") (EVar "env")) (EVar "residuals")) (ELit (LInt 0))) (EVar "judged")))))
(DTypeSig false "judgeLetBind" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyTuple (TyCon "LetBind") (TyCon "Mono") (TyCon "Bool"))))))
(DFunDef false "judgeLetBind" ((PVar "env") (PVar "marks") (PTuple (PAs "bind" (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild)) (PTuple PWild (PVar "sch")))) (EBlock (DoLet false false (PVar "mono") (EApp (EVar "schemeMono") (EVar "sch"))) (DoExpr (ETuple (EVar "bind") (EVar "mono") (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EVar "marks")) (EVar "name")) (EVar "mono")) (EApp (EVar "zeroParamBodies") (EVar "clauses")))))))
(DTypeSig false "generalizeJudged" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "AuthResidual"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyCon "Mono") (TyCon "Bool"))) (TyCon "TcEnv"))))))
(DFunDef false "generalizeJudged" ((PVar "env") PWild PWild (PList)) (EVar "env"))
(DFunDef false "generalizeJudged" ((PVar "env") (PVar "residuals") (PVar "index") (PCons (PTuple (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "mono") (PVar "isVal")) (PVar "rest"))) (EBlock (DoLet false false (PVar "env1") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EFieldAccess (EVar "env") "teDyn")) (EVar "IdMap.empty")) (EApp (EApp (EVar "residualsOf") (EVar "index")) (EVar "residuals"))) (EVar "isVal")) (EVar "pureRow")) (EVar "mono")))) (DoLet false false (PVar "env2") (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PList) (PVar "rhs"))) () (EApp (EApp (EApp (EVar "seedAlphaLets") (EVar "env1")) (EVar "name")) (EVar "rhs"))) (arm PWild () (EVar "env1")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "generalizeJudged") (EVar "env2")) (EVar "residuals")) (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")))))
(DTypeSig false "zeroParamBodies" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "zeroParamBodies" ((PVar "clauses")) (EApp (EVar "memberBodies") (EApp (EApp (EVar "map") (EVar "funClausePair")) (EVar "clauses"))))
(DTypeSig false "memberBodies" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "memberBodies" ((PVar "clauses")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "fst") (EVar "c"))) (EListLit (EApp (EVar "snd") (EVar "c"))) (EListLit)))) (EVar "clauses")))
(DTypeSig false "clausesAreValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Bool"))))
(DFunDef false "clausesAreValue" ((PVar "env") (PVar "clauses")) (EApp (EApp (EVar "allList") (EApp (EVar "clauseIsValue") (EVar "env"))) (EVar "clauses")))
(DTypeSig false "clauseIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "FunClause") (TyCon "Bool"))))
(DFunDef false "clauseIsValue" ((PVar "env") (PCon "FunClause" (PList) (PVar "rhs"))) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")))
(DFunDef false "clauseIsValue" ((PVar "_env") (PCon "FunClause" PWild PWild)) (EVar "True"))
(DTypeSig false "requireGoalsBelow" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))))
(DFunDef false "requireGoalsBelow" ((PVar "mctx") (PVar "enter") (PVar "rigidIds") (PVar "liveIds") (PTuple (PVar "o") (PVar "walk"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "parentIds") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "goalVarsAllHeld") (EVar "rigidIds")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (EVar "parentIds")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))))) (EListLit) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "reach") (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "ReachMany") (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "rows"))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "ReachOne" (PVar "row")) () (EBlock (DoLet false false (PVar "goalsOf") (ELam ((PVar "ids") (PVar "subst") (PVar "reqs")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "req")) (EApp (EApp (EVar "flatMap") (EApp (EVar "enter") (EVar "walk"))) (EApp (EApp (EApp (EVar "requireGoalAt") (EVar "o")) (EVar "ids")) (EApp (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst")) (EVar "req")))))) (EVar "reqs")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EApp (EVar "goalsOf") (EVar "parentIds")) (EVar "subst")) (EVar "reqs"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "unifiedRowReqs") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "fresh") (PVar "reqs"))) () (EApp (EApp (EApp (EVar "goalsOf") (EBinOp "++" (EVar "parentIds") (EVar "fresh"))) (EVar "subst")) (EVar "reqs"))) (arm (PCon "None") () (EListLit)))))))) (arm PWild () (EListLit)))))))))
(DTypeSig false "unifiedRowReqs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Require")))))))))
(DFunDef false "unifiedRowReqs" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PAs "row" (PCon "ImplRow" PWild PWild PWild PWild (PVar "reqs") PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "tvs") (PVar "heads")) (EApp (EApp (EVar "freshRowHeadsTvs") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "goalIds") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EVar "args")) (EVar "heads"))) (ELam ((PVar "scratch")) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "b")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "b"))) (EVar "goalIds"))) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EApp (EVar "fst") (EVar "b")))))) (EUnOp "!" (EVar "scratch"))) (EBlock (DoLet false false (PVar "sigCells") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EVar "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "map") (ELam ((PVar "nv")) (ETuple (EApp (EVar "fst") (EVar "nv")) (EApp (EApp (EVar "unrigidSig") (EVar "sigCells")) (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "snd") (EVar "nv"))))))) (EVar "tvs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "bound") (EApp (EApp (EVar "flatMap") (ELam ((PVar "nv")) (EApp (EVar "monoUnboundIds") (EApp (EVar "snd") (EVar "nv"))))) (EVar "bound")) (EVar "reqs"))))) (EVar "None")))))))
(DTypeSig false "requireGoalAt" (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "requireGoalAt" ((PVar "o") (PVar "parentIds") (PTuple (PVar "iface") (PVar "args"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "parentIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EIf (EVar "otherwise") (EListLit (ERecordCreate "UObligation" ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EVar "args"))))) (fa "originId" (EFieldAccess (EVar "o") "originId")) (fa "prov" (EFieldAccess (EVar "o") "prov")) (fa "loc" (EFieldAccess (EVar "o") "loc")) (fa "uoScope" (EFieldAccess (EVar "o") "uoScope")) (fa "oblProj" (EVar "OpProjected"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "nestedRequireGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "nestedRequireGoals" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "obls")) (EBlock (DoLet false false (PVar "seeds") (EApp (EApp (EVar "requireGoalSeeds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoLet false false (PVar "goals") (EApp (EApp (EApp (EApp (EVar "nestedRequireGoalsOnce") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "followRequireGoal") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds"))) (EVar "seeds")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EFieldAccess (EFieldAccess (EApp (EVar "reqWalkMemo") (EApp (EVar "snd") (EVar "s"))) "wmStopped") "value"))) (EVar "seeds")) (EApp (EApp (EApp (EApp (EVar "nestedRequireGoalsGo") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EApp (EApp (EVar "requireGoalSeeds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (EVar "goals")))))
(DTypeSig false "requireGoalSeeds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))
(DFunDef false "requireGoalSeeds" ((PVar "gctx") (PVar "obls")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))))) (EVar "obls")))
(DTypeSig false "nestedRequireGoalsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "nestedRequireGoalsGo" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "walks0")) (ELetGroup ((lgb "go" (clause ((PVar "walks")) (EMatch (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "selectedRequireGoals") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds"))) (EVar "walks")) (arm (PList) () (EListLit)) (arm (PVar "derived") () (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "derived")) (EApp (EVar "go") (EVar "derived")))))))) (EApp (EVar "go") (EVar "walks0"))))
(DTypeSig false "nestedRequireGoalsOnce" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "nestedRequireGoalsOnce" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "walks0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PVar "walks")) (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "derived")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "followRequireLevel") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EVar "walks")) (EListLit)) (EListLit))) (DoExpr (EBinOp "++" (EVar "kept") (EApp (EVar "go") (EVar "derived")))))))) (EApp (EVar "go") (EVar "walks0"))))
(DTypeSig false "followRequireLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))) (TyTuple (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))))))
(DFunDef false "followRequireLevel" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "xs0") (PVar "k0") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "kept") (PVar "derived")) (ETuple (EApp (EVar "reverse") (EVar "kept")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "reverse") (EVar "derived"))))) (clause ((PCons (PTuple (PVar "o") (PVar "walk")) (PVar "rest")) (PVar "kept") (PVar "derived")) (EIf (EApp (EApp (EApp (EVar "walkGoalFollowed") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "kept")) (EVar "derived")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EApp (EApp (EVar "followRequireGoal") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (ETuple (EVar "o") (EVar "walk")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "o") (EVar "kept"))) (EBinOp "::" (EVar "below") (EVar "derived"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "k0")) (EVar "d0"))))
(DTypeSig false "followRequireGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))))
(DFunDef false "followRequireGoal" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PTuple (PVar "o") (PVar "walk"))) (EBlock (DoLet false false (PTuple (PVar "clean") (PVar "below")) (EApp (EApp (EApp (EVar "solvedCleanly") (EVar "mctx")) (ELam ((PVar "goals")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EVar "g"))))) (EVar "goals")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "requireGoalsBelow") (EVar "mctx")) (EVar "prerequisiteUnreported")) (EVar "rigidIds")) (EVar "liveIds")) (ETuple (EVar "o") (EVar "walk")))))) (DoExpr (EIf (EVar "clean") (EApp (EApp (EApp (EVar "noteWalkGoalFollowed") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (ELit LUnit))) (DoExpr (EVar "below"))))
(DTypeSig false "uOblGoalArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "uOblGoalArgs" ((PVar "gctx") (PVar "o")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))
(DTypeSig false "selectedRequireGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))))
(DFunDef false "selectedRequireGoals" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "walk")) (EApp (EApp (EApp (EApp (EApp (EVar "requireGoalsBelow") (EVar "mctx")) (EApp (EVar "prerequisiteOnWalk") (EVar "mctx"))) (EVar "rigidIds")) (EVar "liveIds")) (EVar "walk")))
(DTypeSig false "prerequisiteUnreported" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))
(DFunDef false "prerequisiteUnreported" ((PVar "walk") (PVar "g")) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EVar "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "args"))) (arm (PCon "ReqOn" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm PWild () (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmStopped")) (EVar "True"))) (DoExpr (EListLit))))))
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
(DFunDef false "doStmtEVars" ((PCon "DoFieldAssign" PWild PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "fieldAssignEVars" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldAssignEVars" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "freeEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "x")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "x")))
(DFunDef false "freeEVars" (PWild (PCon "EMethodAt" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "freeEVars" (PWild (PCon "EDictAt" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "f")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "x"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELam" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "b")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELet" PWild (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e1")) (EApp (EApp (EVar "freeEVars") (EVar "after")) (EVar "e2"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "namesToSet") (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (EVar "bound"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "freeLetBindEVars") (EVar "inner"))) (EVar "binds")) (EApp (EApp (EVar "freeEVars") (EVar "inner")) (EVar "body"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EMatch" (PVar "e") (PVar "arms"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeArmEVars") (EVar "bound"))) (EVar "arms"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "c")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "t"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "l")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "r"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EUnOp" PWild (PVar "e") PWild)) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "l"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "r"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EFieldAccess" (PVar "e") PWild PWild)) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERangeList" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERangeArray" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESlice" (PVar "e") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EIndex" (PVar "e") (PVar "i"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "i"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "stmts")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EVariantUpdate" PWild PWild (PVar "e") (PVar "fs"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EAsPat" PWild (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeKvEVars") (EVar "bound"))) (EVar "kvs")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "stmts")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeInterpEVars") (EVar "bound"))) (EVar "parts")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeGuardArmEVars") (EVar "bound"))) (EVar "arms")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecBare" (PVar "op") PWild))) (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e") PWild))) (EBinOp "++" (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecLeft" (PVar "e") (PVar "op") PWild))) (EBinOp "++" (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e"))))
(DFunDef false "freeEVars" (PWild (PCon "ELit" PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "ENumLit" PWild PWild PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "EWideLit" PWild PWild PWild PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "EDictApp" PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "EMethodRef" PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "EVarAt" PWild PWild)) (EListLit))
(DTypeSig false "freeKvEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeKvEVars" ((PVar "bound") (PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "k")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "v"))))
(DTypeSig false "freeName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeName" ((PVar "bound") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound")) (EListLit) (EListLit (EVar "x"))))
(DTypeSig false "freeInterpEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeInterpEVars" (PWild (PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "freeInterpEVars" ((PVar "bound") (PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DTypeSig false "freeFieldEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeFieldEVars" ((PVar "bound") (PCon "FieldAssign" PWild (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DTypeSig false "freeLetBindEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeLetBindEVars" ((PVar "bound") (PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "clausesRefsUnder") (EVar "bound")) (EVar "clauses")))
(DTypeSig false "clausesRefsUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clausesRefsUnder" ((PVar "bound") (PVar "clauses")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "clauseRefsUnder") (EVar "bound")) (EApp (EVar "funClausePair") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "clauseRefsUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clauseRefsUnder" ((PVar "bound") (PTuple (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "body")))
(DTypeSig false "freeArmEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeArmEVars" ((PVar "bound") (PCon "Arm" (PVar "p") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "freeGuardsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "guards")) (EVar "body")))
(DTypeSig false "freeGuardArmEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeGuardArmEVars" ((PVar "bound") (PCon "GuardArm" (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "freeGuardsEVars") (EVar "bound")) (EVar "guards")) (EVar "body")))
(DTypeSig false "freeGuardsEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeGuardsEVars" ((PVar "bound") (PList) (PVar "body")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "body")))
(DFunDef false "freeGuardsEVars" ((PVar "bound") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeGuardsEVars") (EVar "bound")) (EVar "rest")) (EVar "body"))))
(DFunDef false "freeGuardsEVars" ((PVar "bound") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeGuardsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest")) (EVar "body"))))
(DTypeSig false "freeStmtsEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeStmtsEVars" (PWild (PList)) (EListLit))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "rest"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoLet" PWild (PVar "r") (PVar "p") (PVar "e") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EVar "after")) (EVar "rest"))))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EApp (EApp (EVar "namesToSet") (EListLit (EVar "x"))) (EVar "bound"))) (EVar "rest"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "rest"))))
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
(DFunDef false "clauseRefs" ((PVar "clause")) (EApp (EApp (EVar "clauseRefsUnder") (EVar "omEmpty")) (EVar "clause")))
(DTypeSig false "keepGroupNames" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepGroupNames" ((PVar "nameSet") (PVar "refs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "nameSet")))) (EVar "refs")))
(DTypeSig false "filterNonSelf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "filterNonSelf" ((PVar "name") (PVar "xs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "name")))) (EVar "xs")))
(DTypeSig false "forwardedVecObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "forwardedVecObls" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PVar "callObls")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "vecOblOfPred") (EVar "mctx")) (EVar "generalizing")) (EVar "boundIds"))) (EApp (EApp (EVar "flatMap") (EVar "callPredOf")) (EVar "callObls"))))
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
(DFunDef false "sigConstraints" ((PCon "TyConstrained" (PVar "cs") PWild)) (EApp (EApp (EVar "flatMap") (EVar "constraintTyVars")) (EVar "cs")))
(DFunDef false "sigConstraints" (PWild) (EListLit))
(DTypeSig false "constraintTyVars" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "constraintTyVars" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "tys")) (rf "constraintOrigin" (PVar "co"))) false)) (EMatch (EApp (EVar "tyVarArgNames") (EVar "tys")) (arm (PList) () (EListLit)) (arm (PVar "ns") () (EListLit (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "co")))) (EVar "ns"))))))
(DTypeSig false "tyVarArgNames" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyVarArgNames" ((PVar "tys")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "tys"))))
(DTypeSig true "sigConstraintArgTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "sigConstraintArgTys" ((PCon "TyConstrained" (PVar "cs") PWild)) (EApp (EApp (EVar "flatMap") (EVar "constraintTyVarArgs")) (EVar "cs")))
(DFunDef false "sigConstraintArgTys" (PWild) (EListLit))
(DTypeSig false "constraintTyVarArgs" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "constraintTyVarArgs" ((PRec "Constraint" ((rf "constraintArgs" (PVar "tys"))) false)) (EMatch (EApp (EVar "tyVarArgNames") (EVar "tys")) (arm (PList) () (EListLit)) (arm PWild () (EListLit (EVar "tys")))))
(DTypeSig true "constraintVarIfaceMonos" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "constraintVarIfaceMonos" ((PList) PWild) (EListLit))
(DFunDef false "constraintVarIfaceMonos" ((PCons (PTuple (PVar "iface") (PVar "names")) (PVar "rest")) (PVar "tvMap")) (EMatch (EApp (EApp (EVar "constraintNameMonos") (EVar "names")) (EVar "tvMap")) (arm (PList) () (EApp (EApp (EVar "constraintVarIfaceMonos") (EVar "rest")) (EVar "tvMap"))) (arm (PVar "monos") () (EBinOp "::" (ETuple (EVar "iface") (EVar "monos")) (EApp (EApp (EVar "constraintVarIfaceMonos") (EVar "rest")) (EVar "tvMap"))))))
(DTypeSig true "constraintVarArgMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "constraintVarArgMonos" ((PVar "mctx") (PVar "reqs") (PVar "argLists") (PVar "sigVars") (PVar "tvMap")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause (PWild (PList)) (EListLit)) (clause ((PCons (PTuple PWild (PVar "names")) (PVar "rest")) (PCons (PVar "args") (PVar "argsRest"))) (EMatch (EApp (EApp (EVar "constraintNameMonos") (EVar "names")) (EVar "tvMap")) (arm (PList) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "argsRest"))) (arm PWild () (EBlock (DoLet false false (PVar "tys") (EAnnot (EVar "args") (TyApp (TyCon "List") (TyCon "Ty")))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EVar "tys")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "argsRest")))))))))) (EApp (EApp (EVar "go") (EVar "reqs")) (EVar "argLists"))))
(DTypeSig true "sccSchemes" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "AuthResidual"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "sccSchemes" ((PVar "env") (PVar "_sigs") (PVar "_isLetrec") (PVar "residuals") (PVar "index0") (PVar "members")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "index") (PCons (PTuple (PVar "member") (PVar "obstacle")) (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "isVal") (EApp (EVar "isNone") (EVar "obstacle"))) (DoLet false false (PVar "inferred") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredAuths") "value")) (EApp (EApp (EVar "residualsOf") (EVar "index")) (EVar "residuals"))) (EVar "isVal")) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EVar "member") "smMono"))) (DoLet false false (PVar "published") (EIf (EBinOp "&&" (EVar "isVal") (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "escapedSigVariables") (EVar "env")) (EVar "member")))) (EApp (EApp (EVar "optionOr") (EVar "inferred")) (EApp (EVar "contractSchemeOf") (EVar "member"))) (EVar "inferred"))) (DoExpr (EBinOp "::" (ETuple (EVar "m") (EVar "published")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")))))))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "member") (PVar "obstacle"))) (EIf (EApp (EVar "isSome") (EVar "obstacle")) (EApp (EApp (EApp (EVar "keepOneType") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EVar "member") "smMono")) (ELit LUnit)))) (EVar "members"))) (DoExpr (EApp (EApp (EVar "go") (EVar "index0")) (EVar "members"))))))
(DTypeSig false "contractSchemeOf" (TyFun (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Scheme"))))
(DFunDef false "contractSchemeOf" ((PVar "member")) (EApp (EApp (EVar "map") (ELam ((PVar "binding")) (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsScheme"))) (EFieldAccess (EFieldAccess (EVar "member") "smRecursive") "value")))
(DTypeSig true "quantifiableAuthorities" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyCon "ScopeRoles")))))
(DFunDef false "quantifiableAuthorities" ((PVar "env") (PVar "grouped") (PVar "members")) (EApp (EVar "scopeRolesOf") (EApp (EApp (EVar "map") (ELam ((PVar "member")) (ETuple (EApp (EApp (EVar "memberRole") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "member") "smName")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "sigNameSetRef") "value"))) (EApp (EApp (EVar "allList") (EApp (EVar "memberClauseIsValue") (EVar "env"))) (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped")))) (EFieldAccess (EVar "member") "smMono")))) (EVar "members"))))
(DTypeSig false "memberRole" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "BindingRole"))))
(DFunDef false "memberRole" ((PCon "True") PWild) (EVar "RoleDeclared"))
(DFunDef false "memberRole" ((PCon "False") (PCon "True")) (EVar "RoleQuantifies"))
(DFunDef false "memberRole" ((PCon "False") (PCon "False")) (EVar "RoleMonomorphic"))
(DTypeSig true "residualsOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "AuthResidual"))) (TyApp (TyCon "List") (TyCon "AuthResidual")))))
(DFunDef false "residualsOf" ((PVar "index") (PVar "residuals")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "owner") (PVar "r"))) (EIf (EBinOp "==" (EVar "owner") (EVar "index")) (EListLit (EVar "r")) (EListLit)))) (EVar "residuals")))
(DTypeSig false "memberClauseIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "memberClauseIsValue" ((PVar "env") (PTuple (PList) (PVar "rhs"))) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")))
(DFunDef false "memberClauseIsValue" ((PVar "_env") (PTuple PWild PWild)) (EVar "True"))
(DTypeSig true "checkSigsOverExpansive" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyCon "Unit"))))
(DFunDef false "checkSigsOverExpansive" ((PVar "env") (PVar "members")) (ELetGroup ((lgb "check" (clause ((PTuple PWild (PCon "None"))) (ELit LUnit)) (clause ((PTuple (PVar "member") (PCon "Some" (PVar "obstacle")))) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredVars") "value")) (EApp (EApp (EVar "each") (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TSigOverExpansive")) (EApp (EApp (EApp (EVar "sigOverExpansiveMsg") (EFieldAccess (EVar "member") "smName")) (EVar "ty")) (EApp (EVar "evaluatedOnce") (EVar "obstacle")))))) (EApp (EApp (EVar "declaredTypeOf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "member") "smName"))) (ELit LUnit))))) (EApp (EApp (EVar "each") (EVar "check")) (EVar "members"))))
(DTypeSig false "evaluatedOnce" (TyFun (TyCon "Obstacle") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "evaluatedOnce" ((PCon "ExpansiveForm")) (EVar "None"))
(DFunDef false "evaluatedOnce" ((PCon "EvaluatedReference" (PVar "name"))) (EApp (EVar "Some") (EVar "name")))
(DTypeSig true "memberVerdicts" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))))))))
(DFunDef false "memberVerdicts" ((PVar "env") (PVar "marks") (PVar "grouped") (PVar "members")) (EApp (EApp (EVar "map") (ELam ((PVar "member")) (ETuple (EVar "member") (EApp (EApp (EApp (EApp (EApp (EVar "valueObstacle") (EVar "env")) (EVar "marks")) (ELam (PWild) (EApp (EApp (EApp (EVar "memberAbstracts") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EVar "member")))) (EFieldAccess (EVar "member") "smMono")) (EApp (EVar "memberBodies") (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped"))))))) (EVar "members")))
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
(DTypeSig true "checkSigsTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyCon "Unit"))))
(DFunDef false "checkSigsTooGeneral" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkSigsTooGeneral" ((PVar "mctx") (PCons (PTuple (PVar "m") (PVar "ty") (PVar "tvs")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkSigTooGeneral") (EVar "mctx")) (EVar "m")) (EVar "ty")) (EVar "tvs"))) (DoExpr (EApp (EApp (EVar "checkSigsTooGeneral") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkSigTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Unit"))))))
(DFunDef false "checkSigTooGeneral" ((PVar "mctx") (PVar "name") (PVar "ty") (PVar "tvs")) (EBlock (DoLet false false (PVar "tvarIds") (EApp (EVar "sigTvarIds") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "tvs")))) (DoExpr (EMatch (EApp (EVar "groundedSignatureVariable") (EVar "tvs")) (arm (PCon "Some" (PTuple (PVar "vname") (PVar "actual"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EApp (EVar "groundedSigVarMsg") (EVar "vname")) (EVar "name")) (EVar "actual")))) (arm (PCon "None") () (EIf (EApp (EVar "hasDupI") (EVar "tvarIds")) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EApp (EVar "sigTooGeneralMsg") (EVar "name")) (EVar "ty"))) (ELit LUnit)))))))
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
(DFunDef false "registerSchemeObligations" ((PVar "mctx") (PVar "defIds") (PVar "regs") (PVar "sigTvMaps") (PVar "callObls") (PVar "addedObls") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "m") (PVar "sch")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds")) (EApp (EApp (EVar "idSetInsertAll") (EApp (EVar "schemeIds") (EVar "sch"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))) (DoLet false false (PVar "obs") (EApp (EVar "dedupVecObls") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "schemeOblsForMember") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "callObls")) (EVar "addedObls")) (EVar "m")) (EVar "sch")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "obs")) (ELit LUnit) (EBlock (DoLet false false (PVar "defId") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "defIds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef")) (EBinOp "::" (ETuple (ETuple (EVar "m") (EVar "defId")) (EVar "obs")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value"))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "schemeOblsForMember" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "VecObl"))))))))))
(DFunDef false "schemeOblsForMember" ((PVar "mctx") (PVar "regs") (PVar "sigTvMaps") (PVar "callObls") (PVar "addedObls") (PVar "m") (PVar "sch")) (EMatch (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "sigTvMaps")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "declaredSchemeOblsFor") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "m")) (EApp (EVar "schemeIds") (EVar "sch")))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "schemeObligationsOf") (EVar "mctx")) (EVar "True")) (EApp (EVar "schemeIds") (EVar "sch"))) (EVar "addedObls")) (EApp (EApp (EApp (EApp (EVar "forwardedVecObls") (EVar "mctx")) (EVar "True")) (EApp (EVar "schemeIds") (EVar "sch"))) (EVar "callObls"))))))
(DTypeSig false "declaredSchemeOblsFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "declaredSchemeOblsFor" ((PVar "mctx") (PVar "regs") (PVar "sigTvMaps") (PVar "m") (PVar "boundIds")) (EMatch (ETuple (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "sigTvMaps")) (EApp (EApp (EVar "regSigVarsFor") (EVar "m")) (EVar "regs"))) (arm (PTuple (PCon "Some" (PTuple (PVar "ty") (PVar "tvMap"))) (PCon "Some" (PVar "sigVars"))) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "declaredOblOne") (EVar "mctx")) (EVar "boundIds")) (EVar "sigVars")) (EVar "tvMap"))) (EApp (EVar "sigConstraintsOf") (EVar "ty")))) (arm PWild () (EListLit))))
(DTypeSig false "regSigVarsFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "Option") (TyCon "SigVars")))))
(DFunDef false "regSigVarsFor" (PWild (PList)) (EVar "None"))
(DFunDef false "regSigVarsFor" ((PVar "m") (PCons (PVar "reg") (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EFieldAccess (EVar "reg") "crName")) (EApp (EVar "Some") (EFieldAccess (EVar "reg") "crSigVars")) (EIf (EVar "otherwise") (EApp (EApp (EVar "regSigVarsFor") (EVar "m")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declaredOblOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "declaredOblOne" ((PVar "mctx") (PVar "boundIds") (PVar "sigVars") (PVar "tvMap") (PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args")) (rf "constraintOrigin" (PVar "co"))) false)) (EBlock (DoLet false false (PVar "ifref") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "co"))))) (DoExpr (EMatch (EApp (EApp (EVar "constraintArgMonos") (EVar "args")) (EVar "tvMap")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "declaredOblMixed") (EVar "mctx")) (EVar "boundIds")) (EVar "ifref")) (EVar "sigVars")) (EVar "tvMap")) (EVar "args"))) (arm (PCon "Some" (PVar "monos")) () (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "monos")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "ifref")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EListLit)))))) (arm (PCon "None") () (EListLit))))))))
(DTypeSig false "declaredOblMixed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "declaredOblMixed" ((PVar "mctx") (PVar "boundIds") (PVar "ifref") (PVar "sigVars") (PVar "tvMap") (PVar "args")) (EBlock (DoLet false false (PVar "monos") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EVar "args"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "monos"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))))) (EVar "monos")))) (EListLit) (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "ifref")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EVar "monos")))))))))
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
(DFunDef false "vecOblKey" ((PVar "o")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EFieldAccess (EFieldAccess (EVar "o") "voIface") "irName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "intToString")) (EFieldAccess (EVar "o") "voIds"))))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "oblArgKey")) (EFieldAccess (EVar "o") "voArgs"))))) (ELit (LString ""))))
(DTypeSig false "containsVecObl" (TyFun (TyCon "VecObl") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Bool"))))
(DFunDef false "containsVecObl" (PWild (PList)) (EVar "False"))
(DFunDef false "containsVecObl" ((PVar "o") (PCons (PVar "o2") (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "o") "voIface")) (EFieldAccess (EVar "o2") "voIface")) (EBinOp "==" (EFieldAccess (EVar "o") "voIds") (EFieldAccess (EVar "o2") "voIds"))) (EApp (EApp (EVar "containsVecObl") (EVar "o")) (EVar "rest"))))
(DTypeSig false "schemeObligationsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "schemeObligationsOf" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PVar "obls")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "vecOblOfPred") (EVar "mctx")) (EVar "generalizing")) (EVar "boundIds"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "obls"))))
(DTypeSig false "vecOblOfPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "vecOblOfPred" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PTuple (PVar "iface") (PVar "ds") (PVar "loc"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EListLit)))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualVecObls") (EVar "mctx")) (EVar "generalizing")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc")))))
(DTypeSig false "residualVecObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "residualVecObls" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PVar "iface") (PVar "ds") (PVar "loc")) (EApp (EApp (EVar "map") (EVar "keepBoundResidual")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualBoundPreds") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "generalizing")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc"))))
(DTypeSig false "keepBoundResidual" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "VecObl")))
(DFunDef false "keepBoundResidual" ((PTuple (PVar "iface") (PVar "ids") (PVar "args"))) (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EApp (EApp (EVar "residualOblArgs") (EVar "ids")) (EVar "args"))))))
(DTypeSig false "residualOblArgs" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "residualOblArgs" ((PVar "ids") (PVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EVar "args")) (EBinOp "==" (EApp (EVar "listLen") (EVar "ids")) (EApp (EVar "listLen") (EVar "args")))) (EListLit) (EIf (EVar "otherwise") (EVar "args") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "pairsOfVecObls" (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))
(DFunDef false "pairsOfVecObls" ((PList)) (EListLit))
(DFunDef false "pairsOfVecObls" ((PCons (PVar "o") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EFieldAccess (EVar "o") "voIface") (EVar "id")))) (EFieldAccess (EVar "o") "voIds")) (EApp (EVar "pairsOfVecObls") (EVar "rest"))))
(DTypeSig true "checkSigConstraintCoverage" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "Unit")))))))))
(DFunDef false "checkSigConstraintCoverage" ((PVar "mctx") (PVar "regs") (PVar "sigs") (PVar "tvMaps") (PVar "callObls") (PVar "added") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "m") (PVar "sch")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSigConstraintOne") (EVar "mctx")) (EVar "regs")) (EVar "sigs")) (EVar "tvMaps")) (EVar "callObls")) (EVar "added")) (EVar "m")) (EVar "sch"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkSigConstraintOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "Unit"))))))))))
(DFunDef false "checkSigConstraintOne" ((PVar "mctx") (PVar "regs") (PVar "_sigs") (PVar "sigTvMaps") (PVar "callObls") (PVar "addedObls") (PVar "m") (PVar "sch")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "declaredPairs") (EApp (EApp (EVar "censusSuperClose") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "declaredPairsFor") (EVar "m")) (EVar "regs")))) (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "bodyVecs") (EApp (EApp (EVar "quantifiedVecObls") (EVar "boundIds")) (EApp (EApp (EApp (EApp (EVar "schemeObligationsOf") (EVar "mctx")) (EVar "False")) (EVar "boundIds")) (EVar "addedObls")))) (DoLet false false (PVar "fwdVecs") (EApp (EApp (EVar "quantifiedVecObls") (EVar "boundIds")) (EApp (EApp (EApp (EApp (EVar "forwardedVecObls") (EVar "mctx")) (EVar "False")) (EVar "boundIds")) (EVar "callObls")))) (DoLet false false (PVar "inferredB") (EApp (EApp (EApp (EVar "inferredIfacePairs") (EVar "mctx")) (EVar "m")) (EVar "boundIds"))) (DoLet false false (PVar "inferred") (EApp (EVar "dedupIfacePairs") (EBinOp "++" (EBinOp "++" (EApp (EVar "pairsOfVecObls") (EVar "bodyVecs")) (EApp (EVar "pairsOfVecObls") (EVar "fwdVecs"))) (EVar "inferredB")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportUncovered") (EVar "mctx")) (EVar "m")) (EVar "sigTvMaps")) (EVar "declaredPairs")) (EVar "inferred"))) (DoLet false false (PVar "declaredVecs") (EApp (EApp (EVar "censusSuperCloseVec") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EApp (EApp (EApp (EVar "declaredSchemeOblsFor") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "m")) (EVar "boundIds")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUncoveredVec") (EVar "mctx")) (EVar "m")) (EVar "sigTvMaps")) (EVar "declaredPairs")) (EVar "declaredVecs")) (EBinOp "++" (EVar "bodyVecs") (EVar "fwdVecs"))))))))
(DTypeSig false "quantifiedVecObls" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "quantifiedVecObls" ((PVar "boundIds") (PVar "vecs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "allList") (ELam ((PVar "id")) (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "boundIds")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EVar "o") "voArgs"))))) (EVar "vecs")))
(DTypeSig false "inferredIfacePairs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))))
(DFunDef false "inferredIfacePairs" ((PVar "mctx") (PVar "m") (PVar "boundIds")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "pairIface") (EVar "mctx")) (EVar "m"))) (EApp (EApp (EApp (EVar "inferredConstraintIds") (EVar "mctx")) (EVar "m")) (EVar "boundIds"))))
(DTypeSig false "pairIface" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))))
(DFunDef false "pairIface" ((PVar "mctx") (PVar "m") (PVar "id")) (EBlock (DoLet false false (PVar "ir") (EApp (EApp (EApp (EVar "ifaceForInferredId") (EVar "mctx")) (EVar "m")) (EVar "id"))) (DoExpr (EMatch (EFieldAccess (EVar "ir") "irName") (arm (PLit (LString "")) () (EListLit)) (arm PWild () (EListLit (ETuple (EVar "ir") (EVar "id"))))))))
(DTypeSig false "declaredPairsFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))))))
(DFunDef false "declaredPairsFor" ((PVar "m") (PVar "regs")) (EApp (EApp (EVar "flatMap") (EVar "declaredPairOne")) (EApp (EApp (EVar "regIfaceMonosFor") (EVar "m")) (EVar "regs"))))
(DTypeSig false "regIfaceMonosFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "regIfaceMonosFor" (PWild (PList)) (EListLit))
(DFunDef false "regIfaceMonosFor" ((PVar "m") (PCons (PVar "reg") (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EFieldAccess (EVar "reg") "crName")) (EFieldAccess (EVar "reg") "crIfaceMonos") (EIf (EVar "otherwise") (EApp (EApp (EVar "regIfaceMonosFor") (EVar "m")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declaredPairOne" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))
(DFunDef false "declaredPairOne" ((PTuple (PVar "iface") (PVar "monos"))) (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EVar "iface") (EVar "id")))) (EApp (EVar "abstractSlotIds") (EVar "monos"))))
(DTypeSig false "censusSuperClose" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))))))
(DFunDef false "censusSuperClose" ((PVar "gctx") (PVar "declared")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "superIface") (EFieldAccess (EVar "n") "superPayload")))) (EApp (EApp (EApp (EApp (EVar "superClosure") (EApp (EVar "superLookup") (EVar "gctx"))) (EVar "censusSuperStep")) (ELam ((PVar "iface") (PVar "id")) (EApp (EVar "ifacePairKey") (ETuple (EVar "iface") (EVar "id"))))) (EVar "declared"))))
(DTypeSig false "censusSuperStep" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Super") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "censusSuperStep" ((PVar "typarams") (PVar "id") (PRec "Super" ((rf "superParams" (PVar "params"))) true)) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EApp (EApp (EVar "contains") (EVar "p")) (EVar "typarams")))) (EVar "params"))) (EVar "None") (EIf (EApp (EVar "isEmptyL") (EVar "params")) (EApp (EVar "Some") (ELit (LInt 0))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EVar "id")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "censusSuperCloseVec" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "censusSuperCloseVec" ((PVar "gctx") (PVar "declared")) (EApp (EApp (EVar "map") (EVar "vecOblOfNode")) (EApp (EApp (EApp (EApp (EVar "superClosure") (EApp (EVar "superLookup") (EVar "gctx"))) (EVar "censusVecSuperStep")) (ELam ((PVar "iface") (PVar "payload")) (EApp (EVar "vecOblKey") (EApp (EVar "vecOblOfNode") (ERecordCreate "SuperNode" ((fa "superPath" (EListLit)) (fa "superIface" (EVar "iface")) (fa "superPayload" (EVar "payload")))))))) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EFieldAccess (EVar "o") "voIface") (ETuple (EFieldAccess (EVar "o") "voIds") (EFieldAccess (EVar "o") "voArgs"))))) (EVar "declared")))))
(DTypeSig false "censusVecSuperStep" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyCon "Super") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "censusVecSuperStep" ((PVar "typarams") (PTuple (PVar "ids") PWild) (PRec "Super" ((rf "superParams" (PVar "params"))) true)) (EApp (EApp (EVar "map") (ELam ((PVar "mapped")) (ETuple (EVar "mapped") (EListLit)))) (EApp (EApp (EVar "mapAll") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "lookupPos") (EVar "p")) (EVar "typarams")) (EVar "ids")))) (EVar "params"))))
(DTypeSig false "vecOblOfNode" (TyFun (TyApp (TyCon "SuperNode") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "VecObl")))
(DFunDef false "vecOblOfNode" ((PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ids") (PVar "args")) (EFieldAccess (EVar "n") "superPayload")) (DoExpr (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "n") "superIface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EVar "args")))))))
(DTypeSig false "reportUncoveredVec" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit"))))))))
(DFunDef false "reportUncoveredVec" ((PVar "mctx") (PVar "m") (PVar "sigTvMaps") (PVar "declaredPairs") (PVar "declaredVecs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "<" (EApp (EVar "listLen") (EFieldAccess (EVar "o") "voIds")) (ELit (LInt 2))) (ELit LUnit) (EIf (EApp (EApp (EVar "containsVecObl") (EVar "o")) (EVar "declaredVecs")) (ELit LUnit) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "allPairsIn") (EFieldAccess (EVar "o") "voIface")) (EFieldAccess (EVar "o") "voIds")) (EVar "declaredPairs"))) (ELit LUnit) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TMissingConstraint")) (EApp (EApp (EApp (EVar "missingConstraintVecMsg") (EVar "m")) (EFieldAccess (EFieldAccess (EVar "o") "voIface") "irName")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "varNameForId") (EVar "sigTvMaps")) (EVar "m"))) (EFieldAccess (EVar "o") "voIds")))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "allPairsIn" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyCon "Bool")))))
(DFunDef false "allPairsIn" ((PVar "iface") (PVar "ids") (PVar "declaredPairs")) (EApp (EApp (EVar "allList") (ELam ((PVar "id")) (EApp (EApp (EVar "containsIfacePair") (ETuple (EVar "iface") (EVar "id"))) (EVar "declaredPairs")))) (EVar "ids")))
(DTypeSig false "reportUncovered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyCon "Unit")))))))
(DFunDef false "reportUncovered" ((PVar "mctx") (PVar "m") (PVar "sigTvMaps") (PVar "declared") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "iface") (PVar "id")) (PVar "rest"))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "containsIfacePair") (ETuple (EVar "iface") (EVar "id"))) (EVar "declared")) (ELit LUnit) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TMissingConstraint")) (EApp (EApp (EApp (EVar "missingConstraintMsg") (EVar "m")) (EFieldAccess (EVar "iface") "irName")) (EApp (EApp (EApp (EVar "varNameForId") (EVar "sigTvMaps")) (EVar "m")) (EVar "id")))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "containsIfacePair" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyCon "Bool"))))
(DFunDef false "containsIfacePair" (PWild (PList)) (EVar "False"))
(DFunDef false "containsIfacePair" ((PTuple (PVar "i") (PVar "d")) (PCons (PTuple (PVar "i2") (PVar "d2")) (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EVar "i")) (EVar "i2")) (EBinOp "==" (EVar "d") (EVar "d2"))) (EApp (EApp (EVar "containsIfacePair") (ETuple (EVar "i") (EVar "d"))) (EVar "rest"))))
(DTypeSig false "dedupIfacePairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))
(DFunDef false "dedupIfacePairs" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "ifacePairKey")) (EVar "xs")))
(DTypeSig false "ifacePairKey" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int")) (TyCon "String")))
(DFunDef false "ifacePairKey" ((PTuple (PVar "iface") (PVar "id"))) (EBinOp "++" (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EVar "iface")))) (EApp (EVar "intToString") (EVar "id"))))
(DTypeSig true "declRefNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declRefNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declRefNames") (EVar "d")))
(DFunDef false "declRefNames" ((PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild)) (EApp (EApp (EVar "clauseRefsUnder") (EVar "omEmpty")) (ETuple (EVar "ps") (EVar "body"))))
(DFunDef false "declRefNames" ((PCon "DProp" PWild PWild (PVar "params") (PVar "body"))) (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "propParamNamesTc") (EVar "params"))) (EVar "omEmpty"))) (EVar "body")))
(DFunDef false "declRefNames" ((PCon "DTest" PWild PWild (PVar "body"))) (EApp (EApp (EVar "freeEVars") (EVar "omEmpty")) (EVar "body")))
(DFunDef false "declRefNames" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "freeLetBindEVars") (EVar "omEmpty"))) (EVar "binds")))
(DFunDef false "declRefNames" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "implMethodEVars")) (EVar "methods")))
(DFunDef false "declRefNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodEVars")) (EVar "methods")))
(DFunDef false "declRefNames" (PWild) (EListLit))
(DTypeSig false "implMethodEVars" (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implMethodEVars" ((PCon "ImplMethod" PWild (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "clauseRefsUnder") (EVar "omEmpty")) (ETuple (EVar "ps") (EVar "body"))))
(DTypeSig false "ifaceMethodEVars" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodEVars" ((PCon "IfaceMethod" PWild PWild (PVar "d") PWild)) (EMatch (EVar "d") (arm (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) () (EApp (EApp (EVar "clausesRefsUnder") (EVar "omEmpty")) (EVar "clauses"))) (arm (PCon "None") () (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "reverse" false) (mem "sortBy" false) (mem "zip" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "OblProjection" true) (mem "GoalReach" true) (mem "BindingRole" true) (mem "BuiltinClass" true) (mem "Predicate" true) (mem "UObligation" true) (mem "ConstraintReg" false) (mem "DeclEnvModule" false) (mem "DynCtx" false) (mem "GoalPayload" true) (mem "GraphCtx" false) (mem "ImplRow" true) (mem "InstRef" true) (mem "ModuleCtx" false) (mem "Obligation" false) (mem "ReqWalk" false) (mem "ScopedMember" false) (mem "SigVars" false) (mem "SiteKind" true) (mem "siteFor" false) (mem "TcEnv" false) (mem "ReqStep" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "abstractSlotIds" false) (mem "boundTyvarIds" false) (mem "cohApply" false) (mem "containsI" false) (mem "declaredOblArgId" false) (mem "declaredOblArgOk" false) (mem "dedupI" false) (mem "hasDupI" false) (mem "headsUnifier" false) (mem "isBareTyvarMono" false) (mem "monoUnboundIds" false) (mem "monoVarCells" false) (mem "monoVectorClosed" false) (mem "oblArgKey" false) (mem "patVarsListTc" false) (mem "patVarsTc" false) (mem "propParamNamesTc" false) (mem "schemeIds" false) (mem "schemeMono" false) (mem "sigCellsOf" false) (mem "sigTvarIds" false) (mem "tyvarId" false) (mem "tyVarNames" false) (mem "unrigidSig" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "annotTooGeneralMsg" false) (mem "groundedSigVarMsg" false) (mem "letRecNonFunctionMsg" false) (mem "localCyclicValueMsg" false) (mem "missingConstraintMsg" false) (mem "missingConstraintVecMsg" false) (mem "escapedSigVarsMsg" false) (mem "sigOverExpansiveMsg" false) (mem "sigTooGeneralMsg" false) (mem "siblingSharedSigVarMsg" false) (mem "varNameForId" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinIfaceRef" false) (mem "ceLookupAt" false) (mem "ceRowOrd" false) (mem "envAlphaLets" false) (mem "extendLocalVar" false) (mem "funClausePair" false) (mem "funDefs" false) (mem "ieRowIface" false) (mem "ieRowInst" false) (mem "ieRowOrd" false) (mem "ieRowTys" false) (mem "ieRowsOwnedBy" false) (mem "ifaceTabKey" false) (mem "implMethodNameTc" false) (mem "lookupCtor" false) (mem "namesToSet" false) (mem "oblIfaceKey" false) (mem "originMethodName" false) (mem "sameIfaceDecl" false) (mem "seedAlphaLets" false) (mem "superLookup" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "boundaryOwnsOpen" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorOnceAt" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "escapedVariables" false) (mem "freeGenVars" false) (mem "generalizeBindingDeclared" false) (mem "lowerAuthLevels" false) (mem "lowerRowLevels" false) (mem "lowerToCurrent" false) (mem "quantifiesNothing" false) (mem "unifyInto" false) (mem "wantAuthorityWith" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "fromAstTypeE" false) (mem "sigConstraintsOf" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "constraintNameMonos" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "goalGivenAt" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "determinedGoalInstance" false) (mem "freshRowHeadsTvs" false) (mem "goalCandidates" false) (mem "goalIsProjection" false) (mem "goalReach" false) (mem "goalRows" false) (mem "occurrenceParamMonos" false) (mem "rowHeadMatches" false) (mem "selectedRowReqMatch" false) (mem "reqWalkEnter" false) (mem "reqWalkMemo" false) (mem "reqWalkSeed" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalVarsAllHeld" false) (mem "goalsSince" false) (mem "isLocalAbsName" false) (mem "localSourceName" false) (mem "methodReturnArgs" false) (mem "reqToObligation" false) (mem "uOblArgs" false) (mem "noteWalkGoalFollowed" false) (mem "solvedCleanly" false) (mem "walkGoalFollowed" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "callPredOf" false) (mem "ifaceForInferredId" false) (mem "inferredConstraintIds" false) (mem "oblPredOf" false) (mem "predsLeftOver" false) (mem "residualBoundPreds" false) (mem "undeterminedGoalExempt" false) (mem "prerequisiteOnWalk" false))))
(DUse false (UseGroup ("types" "tc_effects") ((mem "scopeRolesOf" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "clausesAt" false) (mem "clausesOf" false) (mem "evOrdinal" false))))
(DUse false (UseGroup ("types" "tc_init") ((mem "InitViolation" true) (mem "localCycles" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "ctorHeadShaped" false) (mem "isSyntacticValue" false) (mem "valueReferences" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "Constraint" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" true) (mem "MethodDefault" true) (mem "NameRef" true) (mem "Ns" true) (mem "Pat" true) (mem "Require" true) (mem "Section" true) (mem "Super" true) (mem "Ty" true) (mem "firstTyLoc" false) (mem "identModule" false) (mem "letBindName" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "pureRow" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "ScopeRoles" true))))
(DUse false (UseGroup ("types" "superclass") ((mem "SuperNode" true) (mem "lookupPos" false) (mem "mapAll" false) (mem "superClosure" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "dedupBy" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "lenKey" false) (mem "listLen" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig false "idSetInsertAll" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "idSetInsertAll" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "idSetInsertAll" ((PCons (PVar "i") (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "idSetInsertAll") (EVar "rest")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "m"))))
(DTypeSig true "isNonexpansive" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isNonexpansive" ((PVar "env") (PVar "e")) (EApp (EApp (EVar "isSyntacticValue") (EApp (EVar "isDeclaredCtorHead") (EVar "env"))) (EVar "e")))
(DTypeSig false "isDeclaredCtorHead" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isDeclaredCtorHead" ((PVar "env") (PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "Ref"))) (EApp (EVar "ctorHeadShaped") (EVar "name"))) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "name")))))
(DData Public "GoalMarks" () ((variant "GoalMarks" (ConNamed (field "gmGoals" (TyCon "Int")) (field "gmObls" (TyCon "Int")) (field "gmCalls" (TyCon "Int"))))) ())
(DData Public "Obstacle" () ((variant "ExpansiveForm" (ConPos)) (variant "EvaluatedReference" (ConPos (TyCon "String")))) ())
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
(DTypeSig true "localIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))))))
(DFunDef false "localIsValue" ((PVar "env") (PVar "marks") (PVar "name") (PVar "t") (PVar "bodies")) (EBlock (DoLet false false (PVar "abstracts") (ELam (PWild) (EBinOp "&&" (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EApp (EApp (EVar "abstractsOverOwn") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EVar "t"))))) (DoExpr (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "valueObstacle") (EVar "env")) (EVar "marks")) (EVar "abstracts")) (EVar "t")) (EVar "bodies"))))))
(DTypeSig false "abstractsOverOwn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "abstractsOverOwn" ((PVar "mctx") (PVar "marks") (PVar "t")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "dedupI") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t")))) (DoExpr (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "predsLeftOver") (EVar "mctx")) (EVar "own")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls"))))))
(DTypeSig false "memberAbstracts" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "GoalMarks") (TyFun (TyCon "ScopedMember") (TyCon "Bool")))))
(DFunDef false "memberAbstracts" ((PVar "mctx") (PVar "marks") (PVar "member")) (EIf (EFieldAccess (EFieldAccess (EVar "member") "smSigned") "value") (EApp (EApp (EDictApp "any") (ELam ((PVar "ty")) (EApp (EApp (EVar "anyList") (EVar "constraintOverVariable")) (EApp (EVar "sigConstraintsOf") (EVar "ty"))))) (EApp (EApp (EVar "declaredTypeOf") (EVar "mctx")) (EFieldAccess (EVar "member") "smName"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "abstractsOverOwn") (EVar "mctx")) (EVar "marks")) (EFieldAccess (EVar "member") "smMono")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "constraintOverVariable" (TyFun (TyCon "Constraint") (TyCon "Bool")))
(DFunDef false "constraintOverVariable" ((PVar "c")) (EApp (EApp (EVar "anyList") (ELam ((PVar "arg")) (EApp (EVar "isSome") (EApp (EVar "constraintArgVarName") (EVar "arg"))))) (EFieldAccess (EVar "c") "constraintArgs")))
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
(DFunDef false "matchedInstance" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rigidIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EVar "omEmpty"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EVar "candidates")) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EApp (EVar "rowHeadMatches") (EVar "mctx")) (EVar "args")) (EVar "row")))) (EApp (EVar "Some") (EVar "row"))) (arm PWild () (EApp (EApp (EApp (EVar "determinedGoalInstance") (EVar "mctx")) (EVar "iface")) (EVar "args")))))))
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
(DFunDef false "clausesDenoteValue" ((PVar "mctx") (PVar "seen") (PVar "mid") (PVar "clauses")) (ELetGroup ((lgb "denotes" (clause ((PTuple (PList) (PVar "rhs"))) (EBinOp "&&" (EApp (EApp (EVar "isSyntacticValue") (EApp (EApp (EVar "declaredCtorIn") (EVar "mctx")) (EVar "mid"))) (EVar "rhs")) (EApp (EApp (EVar "allList") (EApp (EApp (EApp (EVar "declaredRefIsValue") (EVar "mctx")) (EVar "seen")) (EVar "mid"))) (EApp (EVar "valueReferences") (EVar "rhs"))))) (clause (PWild) (EVar "True")))) (EApp (EApp (EVar "allList") (EVar "denotes")) (EVar "clauses"))))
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
(DFunDef false "identIsValue" ((PVar "mctx") (PVar "seen") (PAs "i" (PCon "Ident" (PCon "NsValue") PWild (PVar "name")))) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "identModule") (EVar "i"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "home") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deOrdIndex"))) (ELam ((PVar "ord")) (EApp (EApp (EVar "declaringModule") (EVar "mctx")) (EVar "ord"))))) (DoExpr (EMatch (EVar "home") (arm (PCon "None") () (EBinOp "==" (EVar "mid") (ELit (LString "runtime")))) (arm (PCon "Some" (PVar "m")) ((GBool (EApp (EApp (EVar "anyList") (EApp (EVar "declaresUnconstrained") (EVar "name"))) (EApp (EApp (EMethodRef "map") (EVar "bareDecl")) (EFieldAccess (EVar "m") "demDecls"))))) (EVar "True")) (arm (PCon "Some" (PVar "m")) () (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "clausesNamed") (EVar "name")) (EFieldAccess (EVar "m") "demDecls"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen"))) (EApp (EVar "isNonEmptyL") (EVar "clauses"))) (EApp (EApp (EApp (EApp (EVar "clausesDenoteValue") (EVar "mctx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (EFieldAccess (EVar "m") "demId")) (EVar "clauses"))))))))))
(DFunDef false "identIsValue" ((PVar "_mctx") PWild PWild) (EVar "False"))
(DTypeSig false "clausesNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesNamed" ((PVar "name") (PVar "decls")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EBinOp "==" (EApp (EVar "fst") (EVar "d")) (EVar "name")))) (EApp (EVar "funDefs") (EVar "decls")))))
(DTypeSig false "declaresUnconstrained" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declaresUnconstrained" ((PVar "name") (PCon "DTypeSig" PWild (PVar "n") (PVar "ty") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "isEmptyL") (EApp (EVar "sigConstraintsOf") (EVar "ty")))))
(DFunDef false "declaresUnconstrained" ((PVar "name") (PCon "DExtern" (PVar "d"))) (EBinOp "==" (EFieldAccess (EVar "d") "edName") (EVar "name")))
(DFunDef false "declaresUnconstrained" (PWild PWild) (EVar "False"))
(DTypeSig false "dictGoalIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyFun (TyCon "Obligation") (TyCon "Bool"))))))
(DFunDef false "dictGoalIsValue" ((PVar "env") (PVar "name") (PVar "ref") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPDictApp" (PVar "app")) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmptyL") (EFieldAccess (EVar "app") "pdaMonos")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "app") "pdaIfaces")) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "iface") (PVar "args"))) (EApp (EApp (EApp (EVar "goalIsOpen") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "app") "pdaIfaces")) (EFieldAccess (EVar "app") "pdaArgVecs"))))) (EApp (EApp (EVar "quantifiesNothing") (EVar "mctx")) (EFieldAccess (EVar "app") "pdaOccurrence"))) (EApp (EApp (EApp (EVar "calleeIsValue") (EVar "env")) (EVar "name")) (EVar "ref")))))) (arm PWild () (EVar "True"))))
(DTypeSig false "calleeIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Bool")))))
(DFunDef false "calleeIsValue" ((PVar "env") (PVar "name") (PVar "ref")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EApp (EVar "envAlphaLets") (EVar "env"))) (arm (PCon "Some" (PCon "ALet" (PVar "rhs"))) () (EBinOp "&&" (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "takesEvidence")) (EApp (EVar "valueReferences") (EVar "rhs")))))) (arm (PCon "Some" (PCon "AParam")) () (EVar "True")) (arm PWild () (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EVar "ref") (arm (PCon "Global" (PVar "i")) () (EApp (EApp (EApp (EVar "identIsValue") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "omEmpty")) (EVar "i"))) (arm (PCon "Local" PWild) () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "genBindingRestricted" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))))
(DFunDef false "genBindingRestricted" ((PVar "dyn") (PVar "declared") (PVar "residual") (PVar "isValue") (PVar "force") (PVar "t")) (EIf (EVar "isValue") (EApp (EApp (EApp (EApp (EApp (EVar "generalizeBindingDeclared") (EVar "dyn")) (EVar "declared")) (EVar "residual")) (EVar "force")) (EVar "t")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "keepOneType") (EVar "dyn")) (EVar "force")) (EVar "t"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "lowerAuthLevels") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EFieldAccess (EVar "r") "arLower"))) (DoExpr (EApp (EApp (EVar "lowerAuthLevels") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EFieldAccess (EVar "r") "arUpper"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "wantAuthorityWith") (EFieldAccess (EVar "dyn") "dcModule")) (EFieldAccess (EVar "r") "arExact")) (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper")))))) (EVar "residual"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EListLit)) (EListLit)) (EListLit)) (EListLit)) (EVar "force")) (EVar "t")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "keepOneType" (TyFun (TyCon "DynCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "keepOneType" ((PVar "dyn") (PVar "force") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "lowerRowLevels") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EVar "force")))))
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
(DTypeSig false "isSyntacticLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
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
(DTypeSig true "generalizeGroup" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "AuthResidual"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Scheme")))) (TyCon "TcEnv"))))))
(DFunDef false "generalizeGroup" ((PVar "env") (PVar "marks") (PVar "residuals") (PVar "members")) (EBlock (DoLet false false (PVar "judged") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "judgeLetBind") (EVar "env")) (EVar "marks"))) (EVar "members"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "mono") (PVar "isVal"))) (EIf (EApp (EVar "not") (EVar "isVal")) (EApp (EApp (EApp (EVar "keepOneType") (EFieldAccess (EVar "env") "teDyn")) (EVar "pureRow")) (EVar "mono")) (ELit LUnit)))) (EVar "judged"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "generalizeJudged") (EVar "env")) (EVar "residuals")) (ELit (LInt 0))) (EVar "judged")))))
(DTypeSig false "judgeLetBind" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyTuple (TyCon "LetBind") (TyCon "Mono") (TyCon "Bool"))))))
(DFunDef false "judgeLetBind" ((PVar "env") (PVar "marks") (PTuple (PAs "bind" (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild)) (PTuple PWild (PVar "sch")))) (EBlock (DoLet false false (PVar "mono") (EApp (EVar "schemeMono") (EVar "sch"))) (DoExpr (ETuple (EVar "bind") (EVar "mono") (EApp (EApp (EApp (EApp (EApp (EVar "localIsValue") (EVar "env")) (EVar "marks")) (EVar "name")) (EVar "mono")) (EApp (EVar "zeroParamBodies") (EVar "clauses")))))))
(DTypeSig false "generalizeJudged" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "AuthResidual"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LetBind") (TyCon "Mono") (TyCon "Bool"))) (TyCon "TcEnv"))))))
(DFunDef false "generalizeJudged" ((PVar "env") PWild PWild (PList)) (EVar "env"))
(DFunDef false "generalizeJudged" ((PVar "env") (PVar "residuals") (PVar "index") (PCons (PTuple (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "mono") (PVar "isVal")) (PVar "rest"))) (EBlock (DoLet false false (PVar "env1") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EFieldAccess (EVar "env") "teDyn")) (EVar "IdMap.empty")) (EApp (EApp (EVar "residualsOf") (EMethodRef "index")) (EVar "residuals"))) (EVar "isVal")) (EVar "pureRow")) (EVar "mono")))) (DoLet false false (PVar "env2") (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PList) (PVar "rhs"))) () (EApp (EApp (EApp (EVar "seedAlphaLets") (EVar "env1")) (EVar "name")) (EVar "rhs"))) (arm PWild () (EVar "env1")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "generalizeJudged") (EVar "env2")) (EVar "residuals")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")))))
(DTypeSig false "zeroParamBodies" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "zeroParamBodies" ((PVar "clauses")) (EApp (EVar "memberBodies") (EApp (EApp (EMethodRef "map") (EVar "funClausePair")) (EVar "clauses"))))
(DTypeSig false "memberBodies" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "memberBodies" ((PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "fst") (EVar "c"))) (EListLit (EApp (EVar "snd") (EVar "c"))) (EListLit)))) (EVar "clauses")))
(DTypeSig false "clausesAreValue" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Bool"))))
(DFunDef false "clausesAreValue" ((PVar "env") (PVar "clauses")) (EApp (EApp (EVar "allList") (EApp (EVar "clauseIsValue") (EVar "env"))) (EVar "clauses")))
(DTypeSig false "clauseIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "FunClause") (TyCon "Bool"))))
(DFunDef false "clauseIsValue" ((PVar "env") (PCon "FunClause" (PList) (PVar "rhs"))) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")))
(DFunDef false "clauseIsValue" ((PVar "_env") (PCon "FunClause" PWild PWild)) (EVar "True"))
(DTypeSig false "requireGoalsBelow" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))))
(DFunDef false "requireGoalsBelow" ((PVar "mctx") (PVar "enter") (PVar "rigidIds") (PVar "liveIds") (PTuple (PVar "o") (PVar "walk"))) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")))) (DoLet false false (PVar "iface") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (DoLet false false (PVar "parentIds") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "args")) (EApp (EVar "monoVectorClosed") (EVar "args"))) (EApp (EApp (EVar "goalVarsAllHeld") (EVar "rigidIds")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "goalGivenAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))) (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "liveIds")))) (EVar "parentIds")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "undeterminedGoalExempt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EFieldAccess (EVar "o") "uoScope"))))) (EListLit) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (DoLet false false (PVar "reach") (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EVar "ReachMany") (EApp (EApp (EApp (EVar "goalReach") (EVar "mctx")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "rows"))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "ReachOne" (PVar "row")) () (EBlock (DoLet false false (PVar "goalsOf") (ELam ((PVar "ids") (PVar "subst") (PVar "reqs")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "req")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "enter") (EVar "walk"))) (EApp (EApp (EApp (EVar "requireGoalAt") (EVar "o")) (EVar "ids")) (EApp (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst")) (EVar "req")))))) (EVar "reqs")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EApp (EVar "goalsOf") (EVar "parentIds")) (EVar "subst")) (EVar "reqs"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "unifiedRowReqs") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "fresh") (PVar "reqs"))) () (EApp (EApp (EApp (EVar "goalsOf") (EBinOp "++" (EVar "parentIds") (EVar "fresh"))) (EVar "subst")) (EVar "reqs"))) (arm (PCon "None") () (EListLit)))))))) (arm PWild () (EListLit)))))))))
(DTypeSig false "unifiedRowReqs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Require")))))))))
(DFunDef false "unifiedRowReqs" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PAs "row" (PCon "ImplRow" PWild PWild PWild PWild (PVar "reqs") PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "tvs") (PVar "heads")) (EApp (EApp (EVar "freshRowHeadsTvs") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "goalIds") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EVar "args")) (EVar "heads"))) (ELam ((PVar "scratch")) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "b")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EApp (EVar "fst") (EVar "b"))) (EVar "goalIds"))) (EApp (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds")) (EApp (EVar "fst") (EVar "b")))))) (EUnOp "!" (EVar "scratch"))) (EBlock (DoLet false false (PVar "sigCells") (EApp (EApp (EVar "sigCellsOf") (EVar "rigidIds")) (EApp (EApp (EDictApp "flatMap") (EVar "monoVarCells")) (EVar "args")))) (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "map") (ELam ((PVar "nv")) (ETuple (EApp (EVar "fst") (EVar "nv")) (EApp (EApp (EVar "unrigidSig") (EVar "sigCells")) (EApp (EApp (EVar "cohApply") (EVar "scratch")) (EApp (EVar "snd") (EVar "nv"))))))) (EVar "tvs"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "bound") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "nv")) (EApp (EVar "monoUnboundIds") (EApp (EVar "snd") (EVar "nv"))))) (EVar "bound")) (EVar "reqs"))))) (EVar "None")))))))
(DTypeSig false "requireGoalAt" (TyFun (TyCon "UObligation") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "UObligation"))))))
(DFunDef false "requireGoalAt" ((PVar "o") (PVar "parentIds") (PTuple (PVar "iface") (PVar "args"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "parentIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (EListLit) (EIf (EVar "otherwise") (EListLit (ERecordCreate "UObligation" ((fa "pred" (ERecordCreate "Predicate" ((fa "iface" (EVar "iface")) (fa "args" (EVar "args"))))) (fa "originId" (EFieldAccess (EVar "o") "originId")) (fa "prov" (EFieldAccess (EVar "o") "prov")) (fa "loc" (EFieldAccess (EVar "o") "loc")) (fa "uoScope" (EFieldAccess (EVar "o") "uoScope")) (fa "oblProj" (EVar "OpProjected"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "nestedRequireGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "nestedRequireGoals" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "obls")) (EBlock (DoLet false false (PVar "seeds") (EApp (EApp (EVar "requireGoalSeeds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (DoLet false false (PVar "goals") (EApp (EApp (EApp (EApp (EVar "nestedRequireGoalsOnce") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "followRequireGoal") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds"))) (EVar "seeds")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EFieldAccess (EFieldAccess (EApp (EVar "reqWalkMemo") (EApp (EVar "snd") (EVar "s"))) "wmStopped") "value"))) (EVar "seeds")) (EApp (EApp (EApp (EApp (EVar "nestedRequireGoalsGo") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EApp (EApp (EVar "requireGoalSeeds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (EVar "goals")))))
(DTypeSig false "requireGoalSeeds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))
(DFunDef false "requireGoalSeeds" ((PVar "gctx") (PVar "obls")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))))) (EVar "obls")))
(DTypeSig false "nestedRequireGoalsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "nestedRequireGoalsGo" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "walks0")) (ELetGroup ((lgb "go" (clause ((PVar "walks")) (EMatch (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "selectedRequireGoals") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds"))) (EVar "walks")) (arm (PList) () (EListLit)) (arm (PVar "derived") () (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "derived")) (EApp (EVar "go") (EVar "derived")))))))) (EApp (EVar "go") (EVar "walks0"))))
(DTypeSig false "nestedRequireGoalsOnce" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))) (TyApp (TyCon "List") (TyCon "UObligation")))))))
(DFunDef false "nestedRequireGoalsOnce" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "walks0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PVar "walks")) (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "derived")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "followRequireLevel") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (EVar "walks")) (EListLit)) (EListLit))) (DoExpr (EBinOp "++" (EVar "kept") (EApp (EVar "go") (EVar "derived")))))))) (EApp (EVar "go") (EVar "walks0"))))
(DTypeSig false "followRequireLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))) (TyTuple (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")))))))))))
(DFunDef false "followRequireLevel" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "xs0") (PVar "k0") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "kept") (PVar "derived")) (ETuple (EApp (EVar "reverse") (EVar "kept")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "reverse") (EVar "derived"))))) (clause ((PCons (PTuple (PVar "o") (PVar "walk")) (PVar "rest")) (PVar "kept") (PVar "derived")) (EIf (EApp (EApp (EApp (EVar "walkGoalFollowed") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "kept")) (EVar "derived")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EApp (EApp (EVar "followRequireGoal") (EVar "mctx")) (EVar "rigidIds")) (EVar "liveIds")) (ETuple (EVar "o") (EVar "walk")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "o") (EVar "kept"))) (EBinOp "::" (EVar "below") (EVar "derived"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "k0")) (EVar "d0"))))
(DTypeSig false "followRequireGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))))
(DFunDef false "followRequireGoal" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PTuple (PVar "o") (PVar "walk"))) (EBlock (DoLet false false (PTuple (PVar "clean") (PVar "below")) (EApp (EApp (EApp (EVar "solvedCleanly") (EVar "mctx")) (ELam ((PVar "goals")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EVar "g"))))) (EVar "goals")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "requireGoalsBelow") (EVar "mctx")) (EVar "prerequisiteUnreported")) (EVar "rigidIds")) (EVar "liveIds")) (ETuple (EVar "o") (EVar "walk")))))) (DoExpr (EIf (EVar "clean") (EApp (EApp (EApp (EVar "noteWalkGoalFollowed") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EApp (EApp (EVar "uOblGoalArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))) (ELit LUnit))) (DoExpr (EVar "below"))))
(DTypeSig false "uOblGoalArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "uOblGoalArgs" ((PVar "gctx") (PVar "o")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))))
(DTypeSig false "selectedRequireGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "UObligation") (TyCon "ReqWalk")) (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))))
(DFunDef false "selectedRequireGoals" ((PVar "mctx") (PVar "rigidIds") (PVar "liveIds") (PVar "walk")) (EApp (EApp (EApp (EApp (EApp (EVar "requireGoalsBelow") (EVar "mctx")) (EApp (EVar "prerequisiteOnWalk") (EVar "mctx"))) (EVar "rigidIds")) (EVar "liveIds")) (EVar "walk")))
(DTypeSig false "prerequisiteUnreported" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyTuple (TyCon "UObligation") (TyCon "ReqWalk"))))))
(DFunDef false "prerequisiteUnreported" ((PVar "walk") (PVar "g")) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "iface")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EFieldAccess (EFieldAccess (EVar "g") "pred") "args"))) (arm (PCon "ReqOn" (PVar "next")) () (EListLit (ETuple (EVar "g") (EVar "next")))) (arm PWild () (EBlock (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmStopped")) (EVar "True"))) (DoExpr (EListLit))))))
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
(DFunDef false "doStmtEVars" ((PCon "DoFieldAssign" PWild PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "fieldAssignEVars" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldAssignEVars" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "allEVars") (EVar "e")))
(DTypeSig false "freeEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "x")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "x")))
(DFunDef false "freeEVars" (PWild (PCon "EMethodAt" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "freeEVars" (PWild (PCon "EDictAt" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "f")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "x"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELam" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "b")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELet" PWild (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e1")) (EApp (EApp (EVar "freeEVars") (EVar "after")) (EVar "e2"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "namesToSet") (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (EVar "bound"))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeLetBindEVars") (EVar "inner"))) (EVar "binds")) (EApp (EApp (EVar "freeEVars") (EVar "inner")) (EVar "body"))))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EMatch" (PVar "e") (PVar "arms"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeArmEVars") (EVar "bound"))) (EVar "arms"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "c")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "t"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "l")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "r"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EUnOp" PWild (PVar "e") PWild)) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "l"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "r"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EFieldAccess" (PVar "e") PWild PWild)) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERangeList" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERangeArray" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESlice" (PVar "e") (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "a"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "b"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EIndex" (PVar "e") (PVar "i"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "i"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "stmts")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EVariantUpdate" PWild PWild (PVar "e") (PVar "fs"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeFieldEVars") (EVar "bound"))) (EVar "fs"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EAsPat" PWild (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EOrPat" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EMapLit" PWild (PVar "kvs"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeKvEVars") (EVar "bound"))) (EVar "kvs")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESetLit" PWild (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeEVars") (EVar "bound"))) (EVar "es")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "stmts")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeInterpEVars") (EVar "bound"))) (EVar "parts")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeGuardArmEVars") (EVar "bound"))) (EVar "arms")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecBare" (PVar "op") PWild))) (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e") PWild))) (EBinOp "++" (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e"))))
(DFunDef false "freeEVars" ((PVar "bound") (PCon "ESection" (PCon "SecLeft" (PVar "e") (PVar "op") PWild))) (EBinOp "++" (EApp (EApp (EVar "freeName") (EVar "bound")) (EVar "op")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e"))))
(DFunDef false "freeEVars" (PWild (PCon "ELit" PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "ENumLit" PWild PWild PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "EWideLit" PWild PWild PWild PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "EDictApp" PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "EMethodRef" PWild)) (EListLit))
(DFunDef false "freeEVars" (PWild (PCon "EVarAt" PWild PWild)) (EListLit))
(DTypeSig false "freeKvEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeKvEVars" ((PVar "bound") (PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "k")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "v"))))
(DTypeSig false "freeName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeName" ((PVar "bound") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound")) (EListLit) (EListLit (EVar "x"))))
(DTypeSig false "freeInterpEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InterpPart") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeInterpEVars" (PWild (PCon "InterpStr" PWild)) (EListLit))
(DFunDef false "freeInterpEVars" ((PVar "bound") (PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DTypeSig false "freeFieldEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeFieldEVars" ((PVar "bound") (PCon "FieldAssign" PWild (PVar "e"))) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")))
(DTypeSig false "freeLetBindEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeLetBindEVars" ((PVar "bound") (PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "clausesRefsUnder") (EVar "bound")) (EVar "clauses")))
(DTypeSig false "clausesRefsUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clausesRefsUnder" ((PVar "bound") (PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "clauseRefsUnder") (EVar "bound")) (EApp (EVar "funClausePair") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "clauseRefsUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clauseRefsUnder" ((PVar "bound") (PTuple (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "body")))
(DTypeSig false "freeArmEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeArmEVars" ((PVar "bound") (PCon "Arm" (PVar "p") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "freeGuardsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "guards")) (EVar "body")))
(DTypeSig false "freeGuardArmEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GuardArm") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeGuardArmEVars" ((PVar "bound") (PCon "GuardArm" (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "freeGuardsEVars") (EVar "bound")) (EVar "guards")) (EVar "body")))
(DTypeSig false "freeGuardsEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "freeGuardsEVars" ((PVar "bound") (PList) (PVar "body")) (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "body")))
(DFunDef false "freeGuardsEVars" ((PVar "bound") (PCons (PCon "GBool" (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeGuardsEVars") (EVar "bound")) (EVar "rest")) (EVar "body"))))
(DFunDef false "freeGuardsEVars" ((PVar "bound") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EApp (EVar "freeGuardsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest")) (EVar "body"))))
(DTypeSig false "freeStmtsEVars" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeStmtsEVars" (PWild (PList)) (EListLit))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "rest"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoLet" PWild (PVar "r") (PVar "p") (PVar "e") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EVar "after")) (EVar "rest"))))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EApp (EApp (EVar "namesToSet") (EListLit (EVar "x"))) (EVar "bound"))) (EVar "rest"))))
(DFunDef false "freeStmtsEVars" ((PVar "bound") (PCons (PCon "DoFieldAssign" PWild PWild (PVar "e")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "freeEVars") (EVar "bound")) (EVar "e")) (EApp (EApp (EVar "freeStmtsEVars") (EVar "bound")) (EVar "rest"))))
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
(DFunDef false "clauseRefs" ((PVar "clause")) (EApp (EApp (EVar "clauseRefsUnder") (EVar "omEmpty")) (EVar "clause")))
(DTypeSig false "keepGroupNames" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepGroupNames" ((PVar "nameSet") (PVar "refs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "nameSet")))) (EVar "refs")))
(DTypeSig false "filterNonSelf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "filterNonSelf" ((PVar "name") (PVar "xs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "name")))) (EVar "xs")))
(DTypeSig false "forwardedVecObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "forwardedVecObls" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PVar "callObls")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "vecOblOfPred") (EVar "mctx")) (EVar "generalizing")) (EVar "boundIds"))) (EApp (EApp (EDictApp "flatMap") (EVar "callPredOf")) (EVar "callObls"))))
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
(DFunDef false "sigConstraints" ((PCon "TyConstrained" (PVar "cs") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "constraintTyVars")) (EVar "cs")))
(DFunDef false "sigConstraints" (PWild) (EListLit))
(DTypeSig false "constraintTyVars" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "constraintTyVars" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "tys")) (rf "constraintOrigin" (PVar "co"))) false)) (EMatch (EApp (EVar "tyVarArgNames") (EVar "tys")) (arm (PList) () (EListLit)) (arm (PVar "ns") () (EListLit (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "co")))) (EVar "ns"))))))
(DTypeSig false "tyVarArgNames" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyVarArgNames" ((PVar "tys")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "tys"))))
(DTypeSig true "sigConstraintArgTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "sigConstraintArgTys" ((PCon "TyConstrained" (PVar "cs") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "constraintTyVarArgs")) (EVar "cs")))
(DFunDef false "sigConstraintArgTys" (PWild) (EListLit))
(DTypeSig false "constraintTyVarArgs" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "constraintTyVarArgs" ((PRec "Constraint" ((rf "constraintArgs" (PVar "tys"))) false)) (EMatch (EApp (EVar "tyVarArgNames") (EVar "tys")) (arm (PList) () (EListLit)) (arm PWild () (EListLit (EVar "tys")))))
(DTypeSig true "constraintVarIfaceMonos" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "constraintVarIfaceMonos" ((PList) PWild) (EListLit))
(DFunDef false "constraintVarIfaceMonos" ((PCons (PTuple (PVar "iface") (PVar "names")) (PVar "rest")) (PVar "tvMap")) (EMatch (EApp (EApp (EVar "constraintNameMonos") (EVar "names")) (EVar "tvMap")) (arm (PList) () (EApp (EApp (EVar "constraintVarIfaceMonos") (EVar "rest")) (EVar "tvMap"))) (arm (PVar "monos") () (EBinOp "::" (ETuple (EVar "iface") (EVar "monos")) (EApp (EApp (EVar "constraintVarIfaceMonos") (EVar "rest")) (EVar "tvMap"))))))
(DTypeSig true "constraintVarArgMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "constraintVarArgMonos" ((PVar "mctx") (PVar "reqs") (PVar "argLists") (PVar "sigVars") (PVar "tvMap")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause (PWild (PList)) (EListLit)) (clause ((PCons (PTuple PWild (PVar "names")) (PVar "rest")) (PCons (PVar "args") (PVar "argsRest"))) (EMatch (EApp (EApp (EVar "constraintNameMonos") (EVar "names")) (EVar "tvMap")) (arm (PList) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "argsRest"))) (arm PWild () (EBlock (DoLet false false (PVar "tys") (EAnnot (EVar "args") (TyApp (TyCon "List") (TyCon "Ty")))) (DoExpr (EBinOp "::" (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EVar "tys")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "argsRest")))))))))) (EApp (EApp (EVar "go") (EVar "reqs")) (EVar "argLists"))))
(DTypeSig true "sccSchemes" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "AuthResidual"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "sccSchemes" ((PVar "env") (PVar "_sigs") (PVar "_isLetrec") (PVar "residuals") (PVar "index0") (PVar "members")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "index") (PCons (PTuple (PVar "member") (PVar "obstacle")) (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "isVal") (EApp (EVar "isNone") (EVar "obstacle"))) (DoLet false false (PVar "inferred") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "genBindingRestricted") (EFieldAccess (EVar "env") "teDyn")) (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredAuths") "value")) (EApp (EApp (EVar "residualsOf") (EMethodRef "index")) (EVar "residuals"))) (EVar "isVal")) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EVar "member") "smMono"))) (DoLet false false (PVar "published") (EIf (EBinOp "&&" (EVar "isVal") (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "escapedSigVariables") (EVar "env")) (EVar "member")))) (EApp (EApp (EVar "optionOr") (EVar "inferred")) (EApp (EVar "contractSchemeOf") (EVar "member"))) (EVar "inferred"))) (DoExpr (EBinOp "::" (ETuple (EVar "m") (EVar "published")) (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")))))))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "member") (PVar "obstacle"))) (EIf (EApp (EVar "isSome") (EVar "obstacle")) (EApp (EApp (EApp (EVar "keepOneType") (EFieldAccess (EVar "env") "teDyn")) (EApp (EVar "memberForce") (EVar "member"))) (EFieldAccess (EVar "member") "smMono")) (ELit LUnit)))) (EVar "members"))) (DoExpr (EApp (EApp (EVar "go") (EVar "index0")) (EVar "members"))))))
(DTypeSig false "contractSchemeOf" (TyFun (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Scheme"))))
(DFunDef false "contractSchemeOf" ((PVar "member")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "binding")) (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsScheme"))) (EFieldAccess (EFieldAccess (EVar "member") "smRecursive") "value")))
(DTypeSig true "quantifiableAuthorities" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyCon "ScopeRoles")))))
(DFunDef false "quantifiableAuthorities" ((PVar "env") (PVar "grouped") (PVar "members")) (EApp (EVar "scopeRolesOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "member")) (ETuple (EApp (EApp (EVar "memberRole") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "member") "smName")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "sigNameSetRef") "value"))) (EApp (EApp (EVar "allList") (EApp (EVar "memberClauseIsValue") (EVar "env"))) (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped")))) (EFieldAccess (EVar "member") "smMono")))) (EVar "members"))))
(DTypeSig false "memberRole" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "BindingRole"))))
(DFunDef false "memberRole" ((PCon "True") PWild) (EVar "RoleDeclared"))
(DFunDef false "memberRole" ((PCon "False") (PCon "True")) (EVar "RoleQuantifies"))
(DFunDef false "memberRole" ((PCon "False") (PCon "False")) (EVar "RoleMonomorphic"))
(DTypeSig true "residualsOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "AuthResidual"))) (TyApp (TyCon "List") (TyCon "AuthResidual")))))
(DFunDef false "residualsOf" ((PVar "index") (PVar "residuals")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "owner") (PVar "r"))) (EIf (EBinOp "==" (EVar "owner") (EMethodRef "index")) (EListLit (EVar "r")) (EListLit)))) (EVar "residuals")))
(DTypeSig false "memberClauseIsValue" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "memberClauseIsValue" ((PVar "env") (PTuple (PList) (PVar "rhs"))) (EApp (EApp (EVar "isNonexpansive") (EVar "env")) (EVar "rhs")))
(DFunDef false "memberClauseIsValue" ((PVar "_env") (PTuple PWild PWild)) (EVar "True"))
(DTypeSig true "checkSigsOverExpansive" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))) (TyCon "Unit"))))
(DFunDef false "checkSigsOverExpansive" ((PVar "env") (PVar "members")) (ELetGroup ((lgb "check" (clause ((PTuple PWild (PCon "None"))) (ELit LUnit)) (clause ((PTuple (PVar "member") (PCon "Some" (PVar "obstacle")))) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EFieldAccess (EVar "member") "smDeclaredVars") "value")) (EApp (EApp (EDictApp "each") (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TSigOverExpansive")) (EApp (EApp (EApp (EVar "sigOverExpansiveMsg") (EFieldAccess (EVar "member") "smName")) (EVar "ty")) (EApp (EVar "evaluatedOnce") (EVar "obstacle")))))) (EApp (EApp (EVar "declaredTypeOf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "member") "smName"))) (ELit LUnit))))) (EApp (EApp (EDictApp "each") (EVar "check")) (EVar "members"))))
(DTypeSig false "evaluatedOnce" (TyFun (TyCon "Obstacle") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "evaluatedOnce" ((PCon "ExpansiveForm")) (EVar "None"))
(DFunDef false "evaluatedOnce" ((PCon "EvaluatedReference" (PVar "name"))) (EApp (EVar "Some") (EVar "name")))
(DTypeSig true "memberVerdicts" (TyFun (TyCon "TcEnv") (TyFun (TyCon "GoalMarks") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyApp (TyCon "List") (TyTuple (TyCon "ScopedMember") (TyApp (TyCon "Option") (TyCon "Obstacle")))))))))
(DFunDef false "memberVerdicts" ((PVar "env") (PVar "marks") (PVar "grouped") (PVar "members")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "member")) (ETuple (EVar "member") (EApp (EApp (EApp (EApp (EApp (EVar "valueObstacle") (EVar "env")) (EVar "marks")) (ELam (PWild) (EApp (EApp (EApp (EVar "memberAbstracts") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "marks")) (EVar "member")))) (EFieldAccess (EVar "member") "smMono")) (EApp (EVar "memberBodies") (EApp (EApp (EVar "clausesOf") (EFieldAccess (EVar "member") "smName")) (EVar "grouped"))))))) (EVar "members")))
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
(DTypeSig true "checkSigsTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyCon "Unit"))))
(DFunDef false "checkSigsTooGeneral" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkSigsTooGeneral" ((PVar "mctx") (PCons (PTuple (PVar "m") (PVar "ty") (PVar "tvs")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkSigTooGeneral") (EVar "mctx")) (EVar "m")) (EVar "ty")) (EVar "tvs"))) (DoExpr (EApp (EApp (EVar "checkSigsTooGeneral") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkSigTooGeneral" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Unit"))))))
(DFunDef false "checkSigTooGeneral" ((PVar "mctx") (PVar "name") (PVar "ty") (PVar "tvs")) (EBlock (DoLet false false (PVar "tvarIds") (EApp (EVar "sigTvarIds") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "tvs")))) (DoExpr (EMatch (EApp (EVar "groundedSignatureVariable") (EVar "tvs")) (arm (PCon "Some" (PTuple (PVar "vname") (PVar "actual"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EApp (EVar "groundedSigVarMsg") (EVar "vname")) (EVar "name")) (EVar "actual")))) (arm (PCon "None") () (EIf (EApp (EVar "hasDupI") (EVar "tvarIds")) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EApp (EVar "sigTooGeneralMsg") (EVar "name")) (EVar "ty"))) (ELit LUnit)))))))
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
(DFunDef false "registerSchemeObligations" ((PVar "mctx") (PVar "defIds") (PVar "regs") (PVar "sigTvMaps") (PVar "callObls") (PVar "addedObls") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "m") (PVar "sch")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds")) (EApp (EApp (EVar "idSetInsertAll") (EApp (EVar "schemeIds") (EVar "sch"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))) (DoLet false false (PVar "obs") (EApp (EVar "dedupVecObls") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "schemeOblsForMember") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "callObls")) (EVar "addedObls")) (EVar "m")) (EVar "sch")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "obs")) (ELit LUnit) (EBlock (DoLet false false (PVar "defId") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "defIds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef")) (EBinOp "::" (ETuple (ETuple (EVar "m") (EVar "defId")) (EVar "obs")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value"))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "schemeOblsForMember" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "VecObl"))))))))))
(DFunDef false "schemeOblsForMember" ((PVar "mctx") (PVar "regs") (PVar "sigTvMaps") (PVar "callObls") (PVar "addedObls") (PVar "m") (PVar "sch")) (EMatch (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "sigTvMaps")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "declaredSchemeOblsFor") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "m")) (EApp (EVar "schemeIds") (EVar "sch")))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "schemeObligationsOf") (EVar "mctx")) (EVar "True")) (EApp (EVar "schemeIds") (EVar "sch"))) (EVar "addedObls")) (EApp (EApp (EApp (EApp (EVar "forwardedVecObls") (EVar "mctx")) (EVar "True")) (EApp (EVar "schemeIds") (EVar "sch"))) (EVar "callObls"))))))
(DTypeSig false "declaredSchemeOblsFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "declaredSchemeOblsFor" ((PVar "mctx") (PVar "regs") (PVar "sigTvMaps") (PVar "m") (PVar "boundIds")) (EMatch (ETuple (EApp (EApp (EVar "lookupSigTvMap") (EVar "m")) (EVar "sigTvMaps")) (EApp (EApp (EVar "regSigVarsFor") (EVar "m")) (EVar "regs"))) (arm (PTuple (PCon "Some" (PTuple (PVar "ty") (PVar "tvMap"))) (PCon "Some" (PVar "sigVars"))) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "declaredOblOne") (EVar "mctx")) (EVar "boundIds")) (EVar "sigVars")) (EVar "tvMap"))) (EApp (EVar "sigConstraintsOf") (EVar "ty")))) (arm PWild () (EListLit))))
(DTypeSig false "regSigVarsFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "Option") (TyCon "SigVars")))))
(DFunDef false "regSigVarsFor" (PWild (PList)) (EVar "None"))
(DFunDef false "regSigVarsFor" ((PVar "m") (PCons (PVar "reg") (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EFieldAccess (EVar "reg") "crName")) (EApp (EVar "Some") (EFieldAccess (EVar "reg") "crSigVars")) (EIf (EVar "otherwise") (EApp (EApp (EVar "regSigVarsFor") (EVar "m")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declaredOblOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "declaredOblOne" ((PVar "mctx") (PVar "boundIds") (PVar "sigVars") (PVar "tvMap") (PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args")) (rf "constraintOrigin" (PVar "co"))) false)) (EBlock (DoLet false false (PVar "ifref") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "co"))))) (DoExpr (EMatch (EApp (EApp (EVar "constraintArgMonos") (EVar "args")) (EVar "tvMap")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "declaredOblMixed") (EVar "mctx")) (EVar "boundIds")) (EVar "ifref")) (EVar "sigVars")) (EVar "tvMap")) (EVar "args"))) (arm (PCon "Some" (PVar "monos")) () (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "monos")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "ifref")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EListLit)))))) (arm (PCon "None") () (EListLit))))))))
(DTypeSig false "declaredOblMixed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "declaredOblMixed" ((PVar "mctx") (PVar "boundIds") (PVar "ifref") (PVar "sigVars") (PVar "tvMap") (PVar "args")) (EBlock (DoLet false false (PVar "monos") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvMap"))) (EVar "args"))) (DoLet false false (PVar "ids") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredOblArgId") (EVar "boundIds"))) (EVar "monos"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "declaredOblArgOk") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "boundIds"))))) (EVar "monos")))) (EListLit) (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "ifref")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EVar "monos")))))))))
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
(DFunDef false "vecOblKey" ((PVar "o")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EFieldAccess (EFieldAccess (EVar "o") "voIface") "irName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EFieldAccess (EVar "o") "voIds"))))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "oblArgKey")) (EFieldAccess (EVar "o") "voArgs"))))) (ELit (LString ""))))
(DTypeSig false "containsVecObl" (TyFun (TyCon "VecObl") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Bool"))))
(DFunDef false "containsVecObl" (PWild (PList)) (EVar "False"))
(DFunDef false "containsVecObl" ((PVar "o") (PCons (PVar "o2") (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "o") "voIface")) (EFieldAccess (EVar "o2") "voIface")) (EBinOp "==" (EFieldAccess (EVar "o") "voIds") (EFieldAccess (EVar "o2") "voIds"))) (EApp (EApp (EVar "containsVecObl") (EVar "o")) (EVar "rest"))))
(DTypeSig false "schemeObligationsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "schemeObligationsOf" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PVar "obls")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "vecOblOfPred") (EVar "mctx")) (EVar "generalizing")) (EVar "boundIds"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "obls"))))
(DTypeSig false "vecOblOfPred" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "vecOblOfPred" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PTuple (PVar "iface") (PVar "ds") (PVar "loc"))) (EMatch (EApp (EApp (EVar "boundTyvarIds") (EVar "boundIds")) (EVar "ds")) (arm (PCon "Some" (PVar "ids")) () (EListLit (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EListLit)))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualVecObls") (EVar "mctx")) (EVar "generalizing")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc")))))
(DTypeSig false "residualVecObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "VecObl")))))))))
(DFunDef false "residualVecObls" ((PVar "mctx") (PVar "generalizing") (PVar "boundIds") (PVar "iface") (PVar "ds") (PVar "loc")) (EApp (EApp (EMethodRef "map") (EVar "keepBoundResidual")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "residualBoundPreds") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "generalizing")) (EVar "boundIds")) (EVar "iface")) (EVar "ds")) (EVar "loc"))))
(DTypeSig false "keepBoundResidual" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "VecObl")))
(DFunDef false "keepBoundResidual" ((PTuple (PVar "iface") (PVar "ids") (PVar "args"))) (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EApp (EApp (EVar "residualOblArgs") (EVar "ids")) (EVar "args"))))))
(DTypeSig false "residualOblArgs" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "residualOblArgs" ((PVar "ids") (PVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EVar "args")) (EBinOp "==" (EApp (EVar "listLen") (EVar "ids")) (EApp (EVar "listLen") (EVar "args")))) (EListLit) (EIf (EVar "otherwise") (EVar "args") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "pairsOfVecObls" (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))
(DFunDef false "pairsOfVecObls" ((PList)) (EListLit))
(DFunDef false "pairsOfVecObls" ((PCons (PVar "o") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EFieldAccess (EVar "o") "voIface") (EVar "id")))) (EFieldAccess (EVar "o") "voIds")) (EApp (EVar "pairsOfVecObls") (EVar "rest"))))
(DTypeSig true "checkSigConstraintCoverage" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "Unit")))))))))
(DFunDef false "checkSigConstraintCoverage" ((PVar "mctx") (PVar "regs") (PVar "sigs") (PVar "tvMaps") (PVar "callObls") (PVar "added") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "m") (PVar "sch")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSigConstraintOne") (EVar "mctx")) (EVar "regs")) (EVar "sigs")) (EVar "tvMaps")) (EVar "callObls")) (EVar "added")) (EVar "m")) (EVar "sch"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkSigConstraintOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "Unit"))))))))))
(DFunDef false "checkSigConstraintOne" ((PVar "mctx") (PVar "regs") (PVar "_sigs") (PVar "sigTvMaps") (PVar "callObls") (PVar "addedObls") (PVar "m") (PVar "sch")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "declaredPairs") (EApp (EApp (EVar "censusSuperClose") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "declaredPairsFor") (EVar "m")) (EVar "regs")))) (DoLet false false (PVar "boundIds") (EApp (EVar "schemeIds") (EVar "sch"))) (DoLet false false (PVar "bodyVecs") (EApp (EApp (EVar "quantifiedVecObls") (EVar "boundIds")) (EApp (EApp (EApp (EApp (EVar "schemeObligationsOf") (EVar "mctx")) (EVar "False")) (EVar "boundIds")) (EVar "addedObls")))) (DoLet false false (PVar "fwdVecs") (EApp (EApp (EVar "quantifiedVecObls") (EVar "boundIds")) (EApp (EApp (EApp (EApp (EVar "forwardedVecObls") (EVar "mctx")) (EVar "False")) (EVar "boundIds")) (EVar "callObls")))) (DoLet false false (PVar "inferredB") (EApp (EApp (EApp (EVar "inferredIfacePairs") (EVar "mctx")) (EVar "m")) (EVar "boundIds"))) (DoLet false false (PVar "inferred") (EApp (EVar "dedupIfacePairs") (EBinOp "++" (EBinOp "++" (EApp (EVar "pairsOfVecObls") (EVar "bodyVecs")) (EApp (EVar "pairsOfVecObls") (EVar "fwdVecs"))) (EVar "inferredB")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportUncovered") (EVar "mctx")) (EVar "m")) (EVar "sigTvMaps")) (EVar "declaredPairs")) (EVar "inferred"))) (DoLet false false (PVar "declaredVecs") (EApp (EApp (EVar "censusSuperCloseVec") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EApp (EApp (EApp (EVar "declaredSchemeOblsFor") (EVar "mctx")) (EVar "regs")) (EVar "sigTvMaps")) (EVar "m")) (EVar "boundIds")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportUncoveredVec") (EVar "mctx")) (EVar "m")) (EVar "sigTvMaps")) (EVar "declaredPairs")) (EVar "declaredVecs")) (EBinOp "++" (EVar "bodyVecs") (EVar "fwdVecs"))))))))
(DTypeSig false "quantifiedVecObls" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "quantifiedVecObls" ((PVar "boundIds") (PVar "vecs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "allList") (ELam ((PVar "id")) (EApp (EApp (EVar "containsI") (EVar "id")) (EVar "boundIds")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EVar "o") "voArgs"))))) (EVar "vecs")))
(DTypeSig false "inferredIfacePairs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))))
(DFunDef false "inferredIfacePairs" ((PVar "mctx") (PVar "m") (PVar "boundIds")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "pairIface") (EVar "mctx")) (EVar "m"))) (EApp (EApp (EApp (EVar "inferredConstraintIds") (EVar "mctx")) (EVar "m")) (EVar "boundIds"))))
(DTypeSig false "pairIface" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))))
(DFunDef false "pairIface" ((PVar "mctx") (PVar "m") (PVar "id")) (EBlock (DoLet false false (PVar "ir") (EApp (EApp (EApp (EVar "ifaceForInferredId") (EVar "mctx")) (EVar "m")) (EVar "id"))) (DoExpr (EMatch (EFieldAccess (EVar "ir") "irName") (arm (PLit (LString "")) () (EListLit)) (arm PWild () (EListLit (ETuple (EVar "ir") (EVar "id"))))))))
(DTypeSig false "declaredPairsFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))))))
(DFunDef false "declaredPairsFor" ((PVar "m") (PVar "regs")) (EApp (EApp (EDictApp "flatMap") (EVar "declaredPairOne")) (EApp (EApp (EVar "regIfaceMonosFor") (EVar "m")) (EVar "regs"))))
(DTypeSig false "regIfaceMonosFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "regIfaceMonosFor" (PWild (PList)) (EListLit))
(DFunDef false "regIfaceMonosFor" ((PVar "m") (PCons (PVar "reg") (PVar "rest"))) (EIf (EBinOp "==" (EVar "m") (EFieldAccess (EVar "reg") "crName")) (EFieldAccess (EVar "reg") "crIfaceMonos") (EIf (EVar "otherwise") (EApp (EApp (EVar "regIfaceMonosFor") (EVar "m")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declaredPairOne" (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))
(DFunDef false "declaredPairOne" ((PTuple (PVar "iface") (PVar "monos"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EVar "iface") (EVar "id")))) (EApp (EVar "abstractSlotIds") (EVar "monos"))))
(DTypeSig false "censusSuperClose" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))))))
(DFunDef false "censusSuperClose" ((PVar "gctx") (PVar "declared")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "superIface") (EFieldAccess (EVar "n") "superPayload")))) (EApp (EApp (EApp (EApp (EVar "superClosure") (EApp (EVar "superLookup") (EVar "gctx"))) (EVar "censusSuperStep")) (ELam ((PVar "iface") (PVar "id")) (EApp (EVar "ifacePairKey") (ETuple (EVar "iface") (EVar "id"))))) (EVar "declared"))))
(DTypeSig false "censusSuperStep" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Super") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "censusSuperStep" ((PVar "typarams") (PVar "id") (PRec "Super" ((rf "superParams" (PVar "params"))) true)) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EApp (EApp (EVar "contains") (EVar "p")) (EVar "typarams")))) (EVar "params"))) (EVar "None") (EIf (EApp (EVar "isEmptyL") (EVar "params")) (EApp (EVar "Some") (ELit (LInt 0))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EVar "id")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "censusSuperCloseVec" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "censusSuperCloseVec" ((PVar "gctx") (PVar "declared")) (EApp (EApp (EMethodRef "map") (EVar "vecOblOfNode")) (EApp (EApp (EApp (EApp (EVar "superClosure") (EApp (EVar "superLookup") (EVar "gctx"))) (EVar "censusVecSuperStep")) (ELam ((PVar "iface") (PVar "payload")) (EApp (EVar "vecOblKey") (EApp (EVar "vecOblOfNode") (ERecordCreate "SuperNode" ((fa "superPath" (EListLit)) (fa "superIface" (EVar "iface")) (fa "superPayload" (EVar "payload")))))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EFieldAccess (EVar "o") "voIface") (ETuple (EFieldAccess (EVar "o") "voIds") (EFieldAccess (EVar "o") "voArgs"))))) (EVar "declared")))))
(DTypeSig false "censusVecSuperStep" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyCon "Super") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "censusVecSuperStep" ((PVar "typarams") (PTuple (PVar "ids") PWild) (PRec "Super" ((rf "superParams" (PVar "params"))) true)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mapped")) (ETuple (EVar "mapped") (EListLit)))) (EApp (EApp (EVar "mapAll") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "lookupPos") (EVar "p")) (EVar "typarams")) (EVar "ids")))) (EVar "params"))))
(DTypeSig false "vecOblOfNode" (TyFun (TyApp (TyCon "SuperNode") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "VecObl")))
(DFunDef false "vecOblOfNode" ((PVar "n")) (EBlock (DoLet false false (PTuple (PVar "ids") (PVar "args")) (EFieldAccess (EVar "n") "superPayload")) (DoExpr (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "n") "superIface")) (fa "voIds" (EVar "ids")) (fa "voArgs" (EVar "args")))))))
(DTypeSig false "reportUncoveredVec" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit"))))))))
(DFunDef false "reportUncoveredVec" ((PVar "mctx") (PVar "m") (PVar "sigTvMaps") (PVar "declaredPairs") (PVar "declaredVecs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "<" (EApp (EVar "listLen") (EFieldAccess (EVar "o") "voIds")) (ELit (LInt 2))) (ELit LUnit) (EIf (EApp (EApp (EVar "containsVecObl") (EVar "o")) (EVar "declaredVecs")) (ELit LUnit) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "allPairsIn") (EFieldAccess (EVar "o") "voIface")) (EFieldAccess (EVar "o") "voIds")) (EVar "declaredPairs"))) (ELit LUnit) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TMissingConstraint")) (EApp (EApp (EApp (EVar "missingConstraintVecMsg") (EVar "m")) (EFieldAccess (EFieldAccess (EVar "o") "voIface") "irName")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "varNameForId") (EVar "sigTvMaps")) (EVar "m"))) (EFieldAccess (EVar "o") "voIds")))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "allPairsIn" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyCon "Bool")))))
(DFunDef false "allPairsIn" ((PVar "iface") (PVar "ids") (PVar "declaredPairs")) (EApp (EApp (EVar "allList") (ELam ((PVar "id")) (EApp (EApp (EVar "containsIfacePair") (ETuple (EVar "iface") (EVar "id"))) (EVar "declaredPairs")))) (EVar "ids")))
(DTypeSig false "reportUncovered" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyCon "Unit")))))))
(DFunDef false "reportUncovered" ((PVar "mctx") (PVar "m") (PVar "sigTvMaps") (PVar "declared") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "iface") (PVar "id")) (PVar "rest"))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "containsIfacePair") (ETuple (EVar "iface") (EVar "id"))) (EVar "declared")) (ELit LUnit) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TMissingConstraint")) (EApp (EApp (EApp (EVar "missingConstraintMsg") (EVar "m")) (EFieldAccess (EVar "iface") "irName")) (EApp (EApp (EApp (EVar "varNameForId") (EVar "sigTvMaps")) (EVar "m")) (EVar "id")))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "containsIfacePair" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyCon "Bool"))))
(DFunDef false "containsIfacePair" (PWild (PList)) (EVar "False"))
(DFunDef false "containsIfacePair" ((PTuple (PVar "i") (PVar "d")) (PCons (PTuple (PVar "i2") (PVar "d2")) (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "sameIfaceDecl") (EVar "i")) (EVar "i2")) (EBinOp "==" (EVar "d") (EVar "d2"))) (EApp (EApp (EVar "containsIfacePair") (ETuple (EVar "i") (EVar "d"))) (EVar "rest"))))
(DTypeSig false "dedupIfacePairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyCon "Int")))))
(DFunDef false "dedupIfacePairs" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "ifacePairKey")) (EVar "xs")))
(DTypeSig false "ifacePairKey" (TyFun (TyTuple (TyCon "IfaceRef") (TyCon "Int")) (TyCon "String")))
(DFunDef false "ifacePairKey" ((PTuple (PVar "iface") (PVar "id"))) (EBinOp "++" (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EVar "iface")))) (EApp (EVar "intToString") (EVar "id"))))
(DTypeSig true "declRefNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declRefNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declRefNames") (EVar "d")))
(DFunDef false "declRefNames" ((PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild)) (EApp (EApp (EVar "clauseRefsUnder") (EVar "omEmpty")) (ETuple (EVar "ps") (EVar "body"))))
(DFunDef false "declRefNames" ((PCon "DProp" PWild PWild (PVar "params") (PVar "body"))) (EApp (EApp (EVar "freeEVars") (EApp (EApp (EVar "namesToSet") (EApp (EVar "propParamNamesTc") (EVar "params"))) (EVar "omEmpty"))) (EVar "body")))
(DFunDef false "declRefNames" ((PCon "DTest" PWild PWild (PVar "body"))) (EApp (EApp (EVar "freeEVars") (EVar "omEmpty")) (EVar "body")))
(DFunDef false "declRefNames" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "freeLetBindEVars") (EVar "omEmpty"))) (EVar "binds")))
(DFunDef false "declRefNames" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "implMethodEVars")) (EVar "methods")))
(DFunDef false "declRefNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodEVars")) (EVar "methods")))
(DFunDef false "declRefNames" (PWild) (EListLit))
(DTypeSig false "implMethodEVars" (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implMethodEVars" ((PCon "ImplMethod" PWild (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "clauseRefsUnder") (EVar "omEmpty")) (ETuple (EVar "ps") (EVar "body"))))
(DTypeSig false "ifaceMethodEVars" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodEVars" ((PCon "IfaceMethod" PWild PWild (PVar "d") PWild)) (EMatch (EVar "d") (arm (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) () (EApp (EApp (EVar "clausesRefsUnder") (EVar "omEmpty")) (EVar "clauses"))) (arm (PCon "None") () (EListLit))))
