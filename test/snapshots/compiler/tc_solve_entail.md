# META
source_lines=2795
stages=DESUGAR,MARK
# SOURCE
-- tc_solve_entail: entailment as routes: the judgment `P ⊢ π ⇝ e` at a site (`entail` and its
-- assumption, instance and open-head arms `entailAssum`, `entailInst`, `entailOpenHead`), the selection of the most specific matching impl row
-- (`ieSelectRowByIface`, `ieSelectRowByMethod`, `pickMostSpecificEntry`, `goalCandidates`,
-- `goalReach`) with the closed-goal ambiguous-overlap report (`goalsClosed`,
-- `reportAmbiguousOverlap`), the route words a site stamps (`keyForSite`, `stampOpRouteVal`,
-- `stampPredicateOpRouteVal`), the route walk over a selected row's `requires` and supers with its
-- memo (`routeOfD`, `argImplRequiresRoutesForRow` and `superRouteAt` are mutually recursive;
-- `routeWalkMemoized` is outside that cycle, taking the follow function as an argument), the
-- return-position route selection (`selectReturnRow`, `legacyReturnReqRoutesForRow`), and instance
-- matching for the judgments above entailment (`implMatchesU`,
-- `findMatchingImplReqsU` and the bucket readers `univConcreteBucket`, `univHeadless`).
--
-- Spec: DICT section 3 (the entailment judgment, specificity, determination, W2 the termination
-- measure of the route walk), section 5 (return-position dispatch through the dictionary), section
-- 6.1 (the per-goal unique minimum), section 6.2 T3 (the closed goal), section 8 I2 (qualified
-- instance identity).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_solve`,
-- `tc_solve_check`, `tc_shadow`, `tc_grants`, `tc_effects`, `tc_occurrence`, `tc_mark`,
-- `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`,
-- `tc_module`.

import frontend.route.{instanceRoute}
import types.tc_types.{
  DispatchTrace(..),
  SelectionNote(..),
  TraceSink(..),
  DeclEnvModule(..),
  DeclEnvs(..),
  GoalPayload(..),
  MethodReturnRequest(..),
  Obligation(..),
  PendingDictApp(..),
  PendingMethodDict(..),
  PredicateSlot(..),
  SiteKind(..),
  PredicateSlotArgs(..),
  EntailKind(..),
  GoalReach(..),
  HeadScope(..),
  HeadUse(..),
  ImplUniverse(..),
  NumericPredicateTraceEntry(..),
  NumericPredicateTraceStage(..),
  GivenEntry(..),
  QualifierDebt(..),
  ReqStep(..),
  RouteWalkEntry(..),
  SigVars(..),
  SiteCtx(..),
  Undetermined(..),
  WalkMemo(..),
  GraphCtx,
  ImplEnv,
  ImplRow(..),
  KeyEntry(..),
  ModuleCtx,
  ReqWalk(..),
}
import support.diag_codes.{DiagCode(..)}
import types.effect_rows.{EffRow(..), Effvar(..), effvarId, rowFlat}
import types.tc_mono.{
  anyListM,
  authCellsIn,
  cohEqMono,
  cohOverlapGo,
  containsI,
  dedupI,
  effectCells,
  effvarIdOf,
  headsUnifier,
  headTyconMono,
  headTySpineNode,
  isBareTyvarMono,
  matchEqMono,
  matchTyMono,
  matchTyMonos,
  mergeSubstPreferConcrete,
  monoHasAuthority,
  mintMarks,
  monoHasQualifier,
  monoSizes,
  monoUnboundIds,
  monoVecSameGiven,
  monoVectorClosed,
  peelQual,
  qualifierDebtHolds,
  qualifierDebtsOf,
  qualifierDebtsThrough,
  rigidSigPairs,
  rowOfMembers,
  tyHeadEqV,
  tyStrictlyMoreSpecificV,
  tySubsumesV,
  tyvarId,
  walkMonosRenamed,
  walkMonosSame,
}
import types.tc_diag_text.{
  ambiguousOverlapMsg,
  instanceQualifiersDifferMsg,
  instanceRowsDifferMsg,
  instanceHeadDiffersMsg,
}
import types.tc_state.{mctxAt}
import types.effect_authority.{
  Authority,
  authDomainTop,
  authNorm,
  authTop,
  authvarId,
  authvarLevel,
  authVars,
  isClosedLevel,
}
import types.tc_env.{
  scopeRows,
  ieCandidatesForIface,
  ieCandidatesForMethod,
  ieDefinesReqMethodAt,
  ieIfaceHeadRows,
  ieRowHeadTriple,
  ieRowIface,
  ieRowOfEntry,
  ieRowOfIface,
  ieRowsAll,
  ieRowTys,
  keyEntryIface,
  originMethodName,
  sameIfaceDecl,
  superLookup,
  builtinClassOfMethod,
  builtinIfaceRef,
  dispHeadTab,
  oblIfaceKey,
  openMalformedHead,
}
import types.publish.{Clash(..)}
import types.tc_diag.{
  pushAmbiguityAt,
  pushTypeErrorOnceAt,
  typeErrorsArmed,
  typesHere,
}
import types.tc_scope.{methodAdmissionHere, methodEntryHere, methodIfaceHere}
import types.tc_unify.{atomsEscape, wantAuthority}
import types.tc_decls_types.{reqTyToMono}
import types.tc_decls.{implHeadScope}
import types.tc_solve_givens.{
  answersAsItStands, contextVectorsAt, givenEntryRoute, givenFor,
  noteAssumption, statedAsItStands
}
import types.solver_contract.{ClassPredicate(..)}
import types.registry.{
  HeadKey(..), headKeyTag, mregLookupK, regKeyNTab, regKeyOfTab
}
import types.repr.{IfaceRef(..), Mono(..), normalize}
import types.evidence_complete.{Inner(..), innerNone, innerOfRoute, innerOr}
import frontend.ast.{
  Loc(..),
  Require(..),
  Route(..),
  Super(..),
  Ty(..),
  isFixedIntHead,
  isTaggedFixedHead,
}
import support.ordmap.{
  omEmpty, omFromNames, omHasKey, omInsert, omLookup, OrdMap
}
import types.evidence.{ScopeId(..)}
import support.util.{
  allList,
  anyList,
  contains,
  filterList,
  isEmptyL,
  isNonEmptyL,
  listLen,
  lookupAssoc,
  orElseOpt,
}
import types.runtime_ops.{arithmeticTag}
import types.route_key.{implRouteKeyWord}
import types.superclass.{lookupPos, mapAll, superIfaceRef}
import list.{head, reverse, take, zip}
import map as IdMap

export
noteNumericPredicateTrace : GraphCtx ->
  NumericPredicateTraceStage ->
  ClassPredicate ->
  ScopeId ->
  Option Loc ->
  Option IfaceRef ->
  Option Route ->
  List Route ->
  Unit
noteNumericPredicateTrace gctx stage predicate scope origin selected route prereqs =
  match gctx.trace
    Some sink =>
      if sink.tsNumericPredicateEnabled then
        sink.tsNumericPredicateEntries :=
          NumericPredicateTraceEntry {
              nptStage = stage,
              nptPredicate = predicate,
              nptScope = scope,
              nptOrigin = origin,
              nptSelectedInterface = selected,
              nptRoute = route,
              nptPrerequisites = prereqs,
            }
            :: sink.tsNumericPredicateEntries.value
    None => ()

-- How many non-shrinking `requires` steps one walk may take (DICT-SEMANTICS §3 W2).
-- Only a context that does not shrink its goal (`impl C (T a) requires C (T (T a))`)
-- spends this, so the constant bounds divergence without bounding the depth of a
-- shrinking chain.  It is named in `requiresDepthMsg`, so changing it changes
-- user-visible text.
export
requiresNonShrinkingFuel : Int
requiresNonShrinkingFuel = 32

newWalkMemo : GraphCtx -> WalkMemo
newWalkMemo gctx = WalkMemo {
  wmMarks = mintMarks gctx,
  wmRoutes = Ref omEmpty,
  wmJudged = Ref omEmpty,
  wmSolved = Ref omEmpty,
  wmFollowed = Ref omEmpty,
  wmStopped = Ref False,
}

-- A walk whose seed is the goal [iface] [args].
export
reqWalkSeed : GraphCtx -> IfaceRef -> List Mono -> ReqWalk
reqWalkSeed gctx iface args =
  ReqWalk
    [(iface, args, monoSizes args)]
    requiresNonShrinkingFuel
    (newWalkMemo gctx)

-- The goals [walk] is under, innermost first.
export
reqWalkGoals : ReqWalk -> List (IfaceRef, List Mono)
reqWalkGoals (ReqWalk path _ _) = map ((iface, args, _) => (iface, args)) path

-- A walk with no goal on it yet: the first goal entered is its seed.
export
reqWalkStart : GraphCtx -> ReqWalk
reqWalkStart gctx = ReqWalk [] requiresNonShrinkingFuel (newWalkMemo gctx)

export
reqWalkEnter : ReqWalk -> IfaceRef -> List Mono -> ReqStep
reqWalkEnter (ReqWalk _ _ memo) _ _
  | memo.wmStopped.value = ReqStopped
reqWalkEnter (ReqWalk path fuel memo) iface args =
  let size = monoSizes args
  match path
    [] => ReqOn (ReqWalk [(iface, args, size)] fuel memo)
    (parentIface, parentArgs, parentSize) :: _ =>
      if anyListM (sameWalkGoal iface args size) path then
        ReqCycle parentIface parentArgs iface args
      else if size < parentSize then
        ReqOn (ReqWalk ((iface, args, size) :: path) fuel memo)
      else if fuel <= 0 then
        memo.wmStopped := True
        ReqDeep iface args
      else
        ReqOn (ReqWalk ((iface, args, size) :: path) (fuel - 1) memo)

-- The memo bucket of the goal [walk] has just entered, the head of its path: that
-- goal's interface spelling and size and the fuel left.  Goals that are one goal by
-- `sameWalkGoal` share a bucket; a bucket may also hold goals that are not, so every
-- hit is confirmed against the goal itself: `walkGoalSame` for the solved table,
-- `walkGoalRenamed` for the judged and followed ones, `routeWalkRecorded` for the routes.
export
enteredGoalKey : ReqWalk -> String
enteredGoalKey (ReqWalk ((iface, _, size) :: _) fuel _) =
  let name = iface.irName
  "\{name}#\{intToString size}#\{intToString fuel}"
enteredGoalKey (ReqWalk [] fuel _) = "#\{intToString fuel}"

export
reqWalkMemo : ReqWalk -> WalkMemo
reqWalkMemo (ReqWalk _ _ memo) = memo

-- The route walk below the goal [row]'s `requires` discharge at [goals], which [walk]
-- has just entered: the recorded routes if this walk already built them, otherwise
-- [follow]'s, recorded.
routeWalkMemoized : SiteCtx ->
  String ->
  ScopeId ->
  List Mono ->
  ImplRow ->
  ReqWalk ->
  (SiteCtx -> List Route) ->
  List Route
routeWalkMemoized sx encl useScope goals row walk =
  routesMemoized
    sx
    encl
    useScope
    (ieRowIface row)
    goals
    (Some row)
    (enteredGoalKey walk)
    (reqWalkMemo walk)

-- The routes recorded in [memo] under [key] for the goal and the row, otherwise
-- [follow]'s, recorded.
routesMemoized : SiteCtx ->
  String ->
  ScopeId ->
  IfaceRef ->
  List Mono ->
  Option ImplRow ->
  String ->
  WalkMemo ->
  (SiteCtx -> List Route) ->
  List Route
routesMemoized sx encl useScope iface goals row key memo follow =
  let entries = optionOr [] (omLookup key memo.wmRoutes.value)
  match routeWalkRecorded sx memo iface goals row encl useScope entries
    Some entry =>
      noteInner sx entry.rweInner
      entry.rweRoutes
    None =>
      let acc = Ref innerNone
      let routes = follow { sx | sxInner = Some acc }
      let inner = acc.value
      noteInner sx inner
      let entry = RouteWalkEntry {
        rweIface = iface,
        rweGoals = goals,
        rweRow = row,
        rweEncl = encl,
        rweScope = useScope,
        rweRoutes = routes,
        rweInner = inner,
      }
      memo.wmRoutes :=
        omInsert
          key
          (entry :: optionOr [] (omLookup key memo.wmRoutes.value))
          memo.wmRoutes.value
      routes

-- The goals compare as in the judged and followed tables: a route names instances and
-- evidence parameters and holds no type, and no route names a variable the walk minted, so
-- two goals that differ only in those have the same routes.
routeWalkRecorded : SiteCtx ->
  WalkMemo ->
  IfaceRef ->
  List Mono ->
  Option ImplRow ->
  String ->
  ScopeId ->
  List RouteWalkEntry ->
  Option RouteWalkEntry
routeWalkRecorded sx memo iface goals row encl useScope xs0 = go xs0
  where
    sameGoals recorded =
      monoVecSameGiven recorded goals
        || walkMonosRenamed sx.sxModule.mcGraph memo.wmMarks goals recorded
    go [] = None
    go (entry :: rest) =
      if entry.rweEncl == encl
        && entry.rweScope == useScope
        && sameIfaceDecl entry.rweIface iface
        && sameGoals entry.rweGoals
        && map rowRouteKey entry.rweRow == map rowRouteKey row then
        Some entry
      else
        go rest

-- What the stamper running now has built below its destination's top level.  The
-- three producers of the routes inside a dictionary (`argReqRoute`, `superRouteAt`,
-- `undeterminedRowRoute`'s supers) note each route they return, so a sub-route the
-- solver shares between paths is noted once, where it is built.
noteInner : SiteCtx -> Inner -> Unit
noteInner sx inner = match sx.sxInner
  Some acc => acc := innerOr acc.value inner
  None => ()

-- [r], noted as a route inside a dictionary.
noteInnerRoute : SiteCtx -> Route -> Route
noteInnerRoute sx r =
  noteInner sx (innerOfRoute r)
  r

-- Two goals are one goal when their interface is the same declaration and their
-- argument vectors are pointwise identical (`monoVecSameGiven`); equal sizes are
-- necessary, so they are compared first.
sameWalkGoal : IfaceRef ->
  List Mono ->
  Int ->
  (IfaceRef, List Mono, Int) ->
  Bool
sameWalkGoal iface args size (otherIface, otherArgs, otherSize) =
  otherSize == size
    && sameIfaceDecl otherIface iface
    && monoVecSameGiven otherArgs args

-- Recover the FULL list of interface-type-parameter monos for a method occurrence,
-- ordered by the interface's typaram declaration.  Look up the method's interface
-- (methodEntryHere: iface, typarams, declared method Ty), match the declared Ty
-- against the occurrence's full mono to bind each typaram → its inferred mono, then
-- read them out in typaram order.  For `fromEntries : List e -> c` matched against the
-- occurrence `List Int -> Set _a`, this yields [Set _a, Int] (c then e) — the element
-- grounding (`e ↦ Int`) the result-only `resultMono` (= c = Set _a) had lost.  None
-- when the method has no registered interface (a plain `=>`-constrained fn) or the
-- declared/occurrence shapes do not match (`occurrenceVector`).
ifaceParamMonos : ModuleCtx -> String -> Mono -> Option (List Mono)
ifaceParamMonos mctx name fullMono = occurrenceParamMonos mctx name fullMono []

-- `ifaceParamMonos` at an occurrence that posed its goal with [omitted]
-- (`methodOmittedVars`): a typaram the declared type never mentions reads the
-- goal's own variable, so the route selects on the vector §3 determined.
export
occurrenceParamMonos : ModuleCtx ->
  String ->
  Mono ->
  List (String, Mono) ->
  Option (List Mono)
occurrenceParamMonos mctx name fullMono omitted = do
  (_, typarams, mty, _) <- methodEntryHere mctx name
  map
    (subst => map (paramMonoOf (subst ++ omitted)) typarams)
    (matchTyMono mty fullMono)

-- The argument vector an occurrence of [name] selects its instance on: the interface's
-- whole vector, or the dispatched type [m] alone where [name] is no one method.  A method
-- whose written type does not match the occurrence has no vector, so no instance answers
-- it and its evidence is refused: the leading argument alone would choose among instances
-- that differ in the others.
export
occurrenceVector : ModuleCtx ->
  String ->
  Mono ->
  Mono ->
  List (String, Mono) ->
  List Mono
occurrenceVector mctx name m fullMono omitted
  | isNone (methodEntryHere mctx name) = [m]
  | otherwise = optionOr [] (occurrenceParamMonos mctx name fullMono omitted)

-- RIGID PRODUCER 2 of 2 (#1110): [tp] is an interface type-PARAMETER name, so
-- the fallback when the head match bound nothing for it is a rigid variable,
-- not a type constructor.  See `Mono.TRigid`.
export
paramMonoOf : List (String, Mono) -> String -> Mono
paramMonoOf subst tp = optionOr (TRigid tp) (lookupAssoc tp subst)

-- The goal an occurrence of the method [name] poses, at its interface's whole parameter
-- vector (DICT-SEMANTICS §5): the vector `occurrenceParamMonos` builds, so an interface
-- parameter the method's type never mentions is the occurrence's own variable for it.
-- None when [name] is no method, or its declared type does not match the occurrence.
occurrenceGoalOf : ModuleCtx ->
  String ->
  Mono ->
  List (String, Mono) ->
  Option ClassPredicate
occurrenceGoalOf mctx name fullMono omitted = do
  iface <- methodIfaceHere mctx name
  args <- occurrenceParamMonos mctx name fullMono omitted
  Some ClassPredicate { predicateInterface = iface, predicateArguments = args }

-- Phase 151 / Gap G: stamp each comparison/equality OPERATOR site's EBinOp route
-- ref with the resolved Eq/Ord impl key (RKey) — but ONLY when the operand type
-- grounds to a NON-primitive head tycon.  Primitive (Int/Float/String/Bool/Char)
-- and ungroundable operands stay RNone → the structural-builtin EBinOp eval path
-- (so `eq a b = a == b` on Int never recurses).  Mirrors resolveSite's concrete
-- branch (head tycon → canonical key) minus the impl-dicts: the rewritten `eq`/`lt`
-- is arg-position, so it narrows by arg tag and needs no forwarded element dict.
binopPrimitiveHead : String -> Bool
binopPrimitiveHead h = contains h ["Int", "Float", "String", "Bool", "Char"]

-- Roadmap #18a: the heads a binop lowers to a BUILTIN for, and must therefore never
-- route to a typeclass method.  For the comparison operators that is exactly the
-- scalar primitives.  For `++` (→ Semigroup's `append`) it is those PLUS `List`:
-- `++` on a String/List is lowered structurally (eval's `appendVal`; the emitter's
-- `mdk_string_append`/`mdk_list_append`), and core.mdk's own builtin impls are
-- written in terms of the operator —
--     impl Semigroup (List a) where append xs ys = xs ++ ys
--     impl Semigroup String   where append s1 s2 = s1 ++ s2
-- — so routing a List/String `++` to `append` would make those bodies call
-- themselves unboundedly.  Every OTHER head still routes, which is precisely what
-- makes a user `impl Semigroup MyRope` reachable from `a ++ b`.
--
-- The fixed-width heads (`U8`/`U16`/`U32`/`U64`/`I32`/`I64`) are builtin for the
-- COMPARISON methods only.  The tagged ones share `Int`'s word, held in
-- `0 .. 2^n - 1` or, for `I32`, sign-extended, so the signed word compare is their
-- order; a `U64` or `I64` compares its boxed payloads, unsigned or signed
-- (`stampOpRouteVal`).  They are deliberately NOT in
-- `binopPrimitiveHead`, which the unary-minus path also reads: a builtin `-x` on a
-- `U8` would be `Int` negation and leave a negative word, so `negate` routes to
-- the type's own `Num` impl instead.
binopBuiltinHead : String -> String -> Bool
binopBuiltinHead "append" tag = binopPrimitiveHead tag || tag == "List"
binopBuiltinHead method tag =
  binopPrimitiveHead tag || isFixedIntHead tag && isCompareMethod method

isBuiltinHead : Bool -> String -> String -> Bool
isBuiltinHead isBinop method tag =
  if isBinop then binopBuiltinHead method tag else binopPrimitiveHead tag

-- The operand head an operator site runs a target operation on: the test under which its
-- inst route (`stampOpRouteVal`, `stampPredicateOpRouteVal`) is no instance.  It is asked
-- of the head alone, so an operand type the program is rejected for (`True ++ False`)
-- answers as the site's route does.
export
builtinOperandHead : Bool -> SiteKind -> String -> Mono -> Option String
builtinOperandHead isBinop site method m = do
  head <- map headKeyTag (headTyconMono m)
  let builtin = match site
    SKPredicateOp _ => isSome (predicateScalarRoute method m)
    _ => isBuiltinHead isBinop method head
  if builtin then Some head else None

-- Native Gap C: a tuple (or other parametric-with-requires) Eq/Ord impl carries
-- element `requires` dicts (Eq a, Eq b) that the rewritten `eq`/`compare` method body
-- reads.  Stamp them into the RKey route's reqs so binopMethodApp can forward them
-- as the EMethodAt impl-dict routes — exactly as resolveArgStamp does for a direct
-- `eq`/`compare` call.  A concrete non-parametric impl (user `Eq MyType`) has no
-- requires → empty reqs → the plain direct call, behaviour unchanged.
--
-- Parametric default case (now routed RKey, gap closed 2026-06-12): a comparison
-- OPERATOR (`<`/`>`/`<=`/`>=` → `lt`/`gt`/`lte`/`gte`) whose method is NOT itself
-- impl'd at this head (an Ord interface DEFAULT reducing to inner `compare`) AND the
-- head's Ord impl HAS `requires` (parametric, e.g. tuple / `List a` / `Box a`).  This
-- stamps the RKey route with the SAME element-dict reqs as the `==`/`eq` path, but
-- keyed on the INNER same-interface `compare` (the relational method has no own impl
-- at this head, so `argImplDictRoutesForEncl` keyed on it would find nothing).
-- binopMethodApp forwards them as the EMethodAt impl-dicts; emitDefaultRKey passes
-- them as leading words to `@mdk_default_<op>_<tag>`, whose emitDefaultDefine
-- eta-PREPENDS the matching dict params and threads them into the inner
-- `@mdk_impl_<tag>_compare(dict.., a, b)` call.  Previously this case BACKED OFF to
-- RNone, which the backend lowered as a raw pointer `icmp` (silently WRONG result) /
-- SIGSEGV on the by-name `lt` path.  Concrete Ord (no requires) keeps empty reqs →
-- the plain `@mdk_default_<op>_<tag>(a, b)` direct call, unchanged.
-- Flag-keyed differences between the two paths:
--   * builtin-head guard — BINOP: `binopBuiltinHead method tag` (append also treats
--     List as builtin); UNOP: `binopPrimitiveHead tag` (a ground Int/Float stays on
--     evalUnop's VInt/VFloat fast path, the unop analogue of the comparison guard).
--   * dictMethod — BINOP reduces an Ord-style interface DEFAULT to its inner
--     same-interface `compare` (innerDefaultMethod) when the head does not impl the
--     method directly; UNOP has no interface-level default to reduce through (every
--     `impl Num`, including Int/Float's own `negate a = 0 - a`, defines `negate`
--     directly), so dictMethod is just `method`.
-- The PURE op-site inst route (called from entailInst's EKOp arm).  A builtin
-- head → RNone (the do-nothing case the old `if isBuiltin then ()` arm expressed; the
-- adapter's RNone guard turns it back into a no-op that preserves the ref's RNone seed).
-- Else a concrete non-builtin head → `RKey key reqs` with the element `requires` dicts
-- PACKED into the primary route's reqs (binopRouteSplit later rips them onto the
-- EMethodAt impl-dict ref).  Byte-identical to the pre-S3c stampOpRoute stamper.
stampOpRouteVal : SiteCtx ->
  Bool ->
  String ->
  ScopeId ->
  String ->
  Mono ->
  String ->
  Route
stampOpRouteVal sx isBinop encl useScope method operandMono tag =
  let isBuiltin = isBuiltinHead isBinop method tag
  -- A solved builtin operand head is positive representation evidence. Tagged
  -- fixed-width values compare as Int words; boxed64 heads retain signedness.
  if isBuiltin then
    if isBinop && isCompareMethod method then
      RScalar (if isTaggedFixedHead tag then "Int" else tag)
    else
      RNone
  else
    -- #609: no interface param vector is recoverable at an operator site (the
    -- node carries one operand mono, not a method occurrence), so the goal is the
    -- singleton — entryHeadMatches then takes its arg-0 fallback, byte-identical
    -- to the pre-#609 scan.  Every operator interface (Eq/Ord/Num) is single-param
    -- anyway, where the singleton IS the full vector.
    let (siteKey, selected) = keyForSite sx method [operandMono]
    -- Graph-global, off `bodyImplEnvRef` — see `ieDefinesReqMethodAt`.
    -- The head projection is `headTyconMono operandMono`, i.e. the `HeadKey` whose
    -- `headKeyName` IS the `tag` this arm was passed (`entail` derives both from the
    -- same mono, and on the nominal heads `TCon`/`TRigid` that carry a name the two
    -- classifiers agree; they differ only on `TFun`, which `headTyconMono` keys and
    -- `headTyconNameMono` does not), so the LOOKUP is the same question at the same
    -- key strength.
    let dictMethod =
      if isBinop then
        if ieDefinesReqMethodAt
          sx.sxModule.mcCells.bodyImplEnvRef.value
          method
          (headTyconMono operandMono) then
          method
        else
          innerDefaultMethod method
      else
        method
    let reqs = argImplDictRoutesForEncl
      sx
      encl
      useScope
      dictMethod
      tag
      operandMono
      [operandMono]
    -- No row: the operand's type has no instance, and the site keeps its RNone seed.
    match siteKey
      Some key =>
        instanceRoute
          key
          reqs
          (selectedCallSupers sx method selected encl useScope [operandMono])
      None => RNone

-- Exact Num arithmetic uses the predicate selected by the producer for both the
-- implementation word and its prerequisite routes. Supported solved primitive
-- heads bypass method dispatch; a user Num impl for any other head, including
-- String/Bool/Char, is selected through the exact interface identity.
stampPredicateOpRouteVal : SiteCtx ->
  String ->
  ScopeId ->
  String ->
  Mono ->
  ClassPredicate ->
  Route
stampPredicateOpRouteVal sx encl useScope method operandMono predicate =
  match predicateScalarRoute method operandMono
    Some route =>
      noteNumericPredicateTrace
        sx.sxModule.mcGraph
        NPTArithmetic
        predicate
        useScope
        sx.sxSite
        None
        (Some route)
        []
      route
    None =>
      let env = sx.sxModule.mcCells.bodyImplEnvRef.value
      let goals = predicate.predicateArguments
      match ieSelectRowByIface sx env predicate.predicateInterface goals
        Some (row@(ImplRow _ _ selectedIface _ _ _ _)) =>
          let reqs = implDictRoutesForRow sx encl useScope goals row
          let key = rowRouteKey row
          let route =
            instanceRoute
              key
              reqs
              (selectedCallSupers sx method (Some row) encl useScope goals)
          noteNumericPredicateTrace
            sx.sxModule.mcGraph
            NPTArithmetic
            predicate
            useScope
            sx.sxSite
            (Some selectedIface)
            (Some (instanceRoute key [] []))
            reqs
          route
        None =>
          let route = RNone
          noteNumericPredicateTrace
            sx.sxModule.mcGraph
            NPTArithmetic
            predicate
            useScope
            sx.sxSite
            None
            (Some route)
            []
          route

predicateScalarRoute : String -> Mono -> Option Route
predicateScalarRoute method operandMono = match arithmeticTag operandMono
  -- `Int` and `Float` run a builtin for every operator, negation included, and
  -- each site publishes the tag: an engine has no other evidence for an operand
  -- such as a call or a field read.
  Some "Int" => Some (RScalar "Int")
  Some "Float" => Some (RScalar "Float")
  -- A fixed-width head's binary arithmetic is a builtin too, stamped with its
  -- own tag so every engine wraps the result at that width. Its unary negation
  -- takes the head's `Num` impl like any other instance.
  Some scalar => if method == "negate" then None else Some (RScalar scalar)
  None => None

-- The inner same-interface method an interface DEFAULT reduces to, supplying the
-- element `requires` dicts.  Ord's `lt`/`gt`/`lte`/`gte`/`min`/`max` defaults all
-- reduce to `compare`; any other relational/equality method has its own impl so the
-- `ieDefinesReqMethodAt` guard keeps it on `method`, never reaching here.
innerDefaultMethod : String -> String
innerDefaultMethod m =
  if contains m ["lt", "gt", "lte", "gte", "min", "max"] then "compare" else m

-- #2356: the five comparison OPERATOR methods (`==`/`/=` -> `eq`, `<`/`>`/`<=`/`>=`
-- -> `lt`/`gt`/`lte`/`gte`).  `min`/`max` are deliberately absent: they are Ord
-- methods but no operator records a site for them, so a name-only match on them
-- would stamp nothing and claim a reach this predicate does not have.
isCompareMethod : String -> Bool
isCompareMethod m = contains m ["eq", "lt", "gt", "lte", "gte"]

-- The route word a method site stamps, and the row it names, selected once over
-- `ModuleCells.mcCells.bodyImplEnvRef` (the module-scoped `IE`): the selected instance's canonical
-- key (`rowRouteKey`), whichever other rows share its head, so one instance has one
-- word in every module.  #609: [goals] is the interface's FULL param-mono vector `τ̄`
-- at this site (recovered by `ifaceParamMonos`), or the singleton result mono when
-- the caller has none.  A general winner's word is its own key, so the
-- dictionary names the instance actually selected.  `None` when no row is selected:
-- the arg-position caller then stamps no route word.
--
-- An ambiguous method goal is the boundary verdict's to reject (`goalReach`, through
-- `rejectUndeterminedVectors`): the occurrence's obligation carries the vector selected
-- on here, omitted interface positions included (`occurrenceDispatchMonos`).  Nothing
-- here can report it instead: stamping runs in the graph-end drain
-- (`drainStampQueue`), after `check` has collected each module's diagnostics, so a
-- diagnostic pushed from here reaches `run` and `build` but never `check`.
-- The site's route word and the row it names, selected once: a caller that also
-- needs the row (`selectedCallSupers`) must not select a second time.
keyForSite : SiteCtx -> String -> List Mono -> (Option String, Option ImplRow)
keyForSite sx name goals =
  let env = sx.sxModule.mcCells.bodyImplEnvRef.value
  let selected = ieSelectRowByMethod sx env name goals
  (map rowRouteKey selected, selected)

-- The dictionary word of a selected instance row: its canonical key, the identity
-- every engine files that instance's entries under.  It never depends on which other
-- rows share the head, so one instance has one word in every module of the graph.
export
rowRouteKey : ImplRow -> String
rowRouteKey (ImplRow _ _ ir tys _ _ _) =
  implRouteKeyWord ir.irOrigin ir.irName tys None

-- the head tycon that buckets a goal vector: the spine head of its FIRST component
-- (the receiver).  Unchanged from the pre-#609 scalar bucketing — widening the
-- BUCKET key to the whole vector is exactly where a 14th `List`-as-a-map quadratic
-- would appear (compiler/AGENTS.md), and it buys nothing: two impls of one
-- interface that differ past arg 0 still share arg 0's tycon, so they must land in
-- the same bucket for the min⊑ comparison to see them at all.  The vector is
-- consulted by the MATCH (entryHeadMatches) and by ⊑ (entryCovers), both O(head
-- size) per bucket entry — a constant factor on an unchanged O(bucket) scan.
-- The projection is `headTyconMono`, so the GOAL side of this table carries the
-- same `HeadKey` the IMPL side (`keyEntryOfRow` via `headTyconTy`) does, and the two
-- compare as identities instead of as spellings.
export
goalHeadCon : List Mono -> Option HeadKey
goalHeadCon (g :: _) = headTyconMono g
goalHeadCon [] = None

-- §3 inst = `min⊑(match(IE, π))`: pick the entry strictly more specific than (or
-- equal to) every OTHER matching entry.
--
-- What reaches the `None` ARM, since the prose here was wrong about it until
-- #1155 and the error is expensive in BOTH directions.  It said the arm covers "≤1
-- match, equal heads, or incomparable overlap".  Two of those three never get here:
-- `entryCovers` is `tyHeadEqV … || tyStrictlyMoreSpecificV …`, so a single match
-- covers ITSELF and two EQUAL heads cover EACH OTHER — both make
-- `entryCoversAllOthers` true and return `Some` (see `entryCoversAllOthers`' own
-- comment, "Equal-head entries are covered trivially").  The description was
-- outcome-equivalent while every arm produced a first-match result, and became
-- load-bearing the moment one of them became a REJECT: keyed to the prose, this
-- would hard-reject every duplicate-instance and user-overrides-prelude program.
-- **Only ⊑-INCOMPARABLE OVERLAP lands here** (confirmed on
-- test/typecheck_error_fixtures/overlapping_impls.mdk, whose equal heads stay silent).
--
-- #1155 (F-3c): returning `Some e` in silence would let DECLARATION ORDER decide the
-- program's meaning — swap two `impl` blocks and the answer changes, at exit 0 on every
-- engine (#1154, #1162).  So the arm also REPORTS, under the goal-site half of §6 C1: at
-- most one ⊑-minimal matching instance, quantified over the goals
-- inst decides rather than over ground goals.
--
-- The winner is still `Some e`, deliberately.  `recordTypeError` arms
-- `typeErrorsSticky`, so `check` reports and `run`/`build` abort — the program is
-- rejected either way — while every route this compile stamps stays byte-identical.
-- Returning `None` instead would ALSO move every route on the rejected path (RKey →
-- the caller's fallback), which changes emitted IR on a program nobody can run and
-- buys nothing.
--
-- The reject is not gated on the goal being closed.  Every candidate here MATCHES
-- the goal as it stands, and a match survives any later binding of the goal's
-- variables, so no instantiation can leave fewer than two incomparable matches:
-- an open goal that reaches this arm is as ambiguous at quiescence as it is now
-- (§6.2 T4, "rejected as ambiguous — never committed to a default instance").
--
-- [iface] is the interface the goal names, absent where the site's method leaves it
-- undecided.
pickMostSpecificEntry : SiteCtx ->
  ImplEnv ->
  Option IfaceRef ->
  List Mono ->
  List KeyEntry ->
  Option KeyEntry
pickMostSpecificEntry sx env iface goals entries =
  let best = findMostSpecificEntry entries entries
  noteSelection sx env iface goals entries best
  match (best, entries)
    (Some _, _) | (None, []) => best
    (None, e :: _) =>
      reportAmbiguousOverlap sx goals entries
      Some e

-- Hands a drive that records dispatches the selection of [best] among [entries].
noteSelection : SiteCtx ->
  ImplEnv ->
  Option IfaceRef ->
  List Mono ->
  List KeyEntry ->
  Option KeyEntry ->
  Unit
noteSelection sx env iface goals entries best = match sx.sxModule.mcGraph.trace
  None => ()
  Some sink => match (sink.tsDispatch, iface)
    (Some trace, Some named) =>
      let mid = sx.sxModule.mcCells.currentModuleRef.value
      let notes = trace.dtSelections.value
      let note = SelectionNote {
        snIface = named,
        snArgs = goals,
        snCandidates =
          filterMap (entry => ieRowOfEntry env (Some entry)) entries,
        snChosen = ieRowOfEntry env best,
      }
      trace.dtSelections :=
        omInsert mid (note :: optionOr [] (omLookup mid notes)) notes
    _ => ()

-- #1155: the goal-site `T-AMBIGUOUS-INSTANCE`, with the two gates that keep it from
-- over-rejecting.  [cands] is always ≥2 entries with no ⊑-minimum among them.
--
--  Open or closed, the same verdict, never a commit to the first-declared
--     candidate.  Matching is preserved by every later binding of
--     the goal's variables, so an open goal here can never become unambiguous;
--     §6.2 T4 rejects it.  Pinned by the one-token pair
--     `test/dict_fixtures/s6-2-t3-closed-goal-reported.mdk` (ground goal) and
--     `…/s6-2-t4-open-goal-deferred.mdk` (open goal): both reject at their goal.
--
--  🚦 ONE INTERFACE.  A filter by METHOD NAME alone would let two impls of two
--     DIFFERENT interfaces that happen to share a method name arrive together.  Their
--     head vectors are ⊑-incomparable for a reason that has
--     nothing to do with overlap, and §6 C1 is a condition on the instances of ONE
--     class (`match(IE, C τ̄)`).  Selecting across that set is a candidate-set
--     DEFORMATION of the method-keyed path, not an ambiguous program, so reporting
--     it as ambiguity would be the wrong message.  (The iface-keyed caller
--     `ieEntriesForGoals` cannot produce such a set, so the gate is a no-op
--     there.)
--
--     #1182 has landed, and this gate is *still not deletable*.  The bug it was
--     declining to report is fixed — `ieEntriesForMethod` now admits on the
--     ADMITTED DECLARATION as well as the spelling — and the pinned repro
--     (`test/must_fail_fixtures/1182-two-ifaces-same-method-name-order-decides`)
--     drained: both impl-block orderings now answer `1` on `run` AND on the built
--     binary.  What is NOT true is the tempting corollary "every candidate set now
--     shares one interface by construction".  DERIVED, not assumed:
--       * on the `Some [iface]` arm the corollary holds (`Some []`, two or more
--         admitted declarations, admits no row at all).  `ieRowAdmittedBy` →
--         `ieRowIfaceMatches` → `sameTyConHead n1 o1 n2 o2 = n1 == n2 && …`, so every
--         admitted row carries `ir.irName == iface.irName`; `keyEntryOfRow` writes
--         exactly that `ir.irName` into the `KeyEntry` field `keyEntryIface` reads.
--         Two admitted rows therefore cannot disagree, and `candsOneIface` is `Some`.
--       * on the `None` arm it DOES NOT.  `ieRowAdmittedBy _ None = True` is the
--         deliberate fall-back to the bare-name answer for a `methodEntryHere`
--         miss (its own doc-comment owns that derivation, and answering `False`
--         there would be a routing change, not a conservative one).  On that arm the
--         scan is byte-for-byte the pre-#1182 one, so a two-interface set is exactly
--         as constructible as it ever was.
--     ⇒ the disagree branch is NOT unreachable by construction; deleting it would
--     re-arm the wrong message on precisely the shape the fix does not reach.  It
--     stays.  What DID change is its extent: it can now only be reached through a
--     table miss, never through a scoped name.
--
-- NOT SUPPRESSED when the declaration-time coherence sweep already fired for the
-- same interface, and that was a considered call rather than an oversight.  The two
-- in-tree fixtures this arm newly reports on — check_json_fixtures/conflicting_impl_overlap
-- and dict_fixtures/s6-1c-incomparable-no-minimum-control — carry BOTH diagnostics.
-- They are two different RULES at two different SITES: the declaration-time one is
-- §6.1 condition (a) at the `impl`, and the corpus records it as an OVER-rejection
-- (its sibling s6-1c-per-goal-unique-min-rejected is a program the spec's condition
-- (c) accepts); this one is (c) at the goal.  The control fixture's own header says
-- both conditions reject it, so reporting both is the checker saying what it actually
-- did.  Suppressing would make this rule's extent depend on whether another rule
-- fired first — the implementation-relative extent §6 C1 rejects for its own
-- quantifier.  (The suppression was recommended on the premise that
-- `diff_compiler_dict_semantics_test.mdk` grades the FIRST code; it does not —
-- `contains "\"code\":\"\{c}\"" json`, presence anywhere.  Verified.)
--
-- F-3d (#614/#311) changed the OTHER half of that pairing, and the earlier wording
-- here predicted it wrongly: it said F-3d "deletes (a)", so un-suppression would be
-- forced.  (a) was DEMOTED, not deleted — the companion diagnostic on both fixtures is
-- now a `W-INCOMPARABLE-IMPLS` WARNING, not `T-CONFLICTING-IMPL`.  The
-- non-suppression argument is unchanged, and the pairing improves ON THE `--json`
-- SURFACE ONLY: the two diagnostics now differ in SEVERITY, so a machine consumer
-- sees one error plus one advisory note about the declarations rather than two
-- same-severity errors with the same primary remedy printed out of source order (the
-- ERROR-QUALITY dim X/R cost F-3c accepted knowingly).  A HUMAN `medaka check` user
-- sees NO improvement, because they never saw the second diagnostic at all: the CLI's
-- error arm prints `filter isDiagError diags` and returns, so on any file with an
-- error the warnings are dropped — a pre-existing suppression this change neither
-- causes nor repairs.  Do not restate the improvement as general.
reportAmbiguousOverlap : SiteCtx -> List Mono -> List KeyEntry -> Unit
reportAmbiguousOverlap sx goals cands = match candsOneIface cands
  None => ()
  Some iface => reportOverlapForIface sx iface goals cands

reportOverlapForIface : SiteCtx -> String -> List Mono -> List KeyEntry -> Unit
reportOverlapForIface sx iface goals cands =
  pushAmbiguityAt
    sx.sxModule
    (Some (AmbiguousGoal iface goals))
    sx.sxSite
    (ambiguousOverlapMsg iface (typesHere sx.sxModule goals) cands)

-- §6.2 T3's "closed": every variable of the goal is *"either quantified by the scheme
-- just produced or already ground"* — the ground goals PLUS the rigid-variable ones.
--
-- `isEmptyL (flatMap monoUnboundIds goals)` is the WRONG test and it silently costs
-- #1155 its whole rigid half.  A rigid signature variable is NOT reified to a `TCon`
-- here: `firstRow : List (List a) -> List a` still carries `a` as an UNBOUND `TVar`
-- when the post-HM resolvers run (verified — under the unbound-ids test the #1155
-- rigid fixture is classified non-closed and the reject never fires).  The
-- rigid-vs-undetermined distinction is not visible in the `Mono` at all; it lives in
-- whether some enclosing scheme QUANTIFIED that id, which is exactly what
-- `deferrableVarIds` records (`schemeIds` at each generalized group close).  Same
-- test `undeterminedGoalExempt` uses, for the same reason.
--
-- A var recorded outside any generalized-group-close window is in NEITHER set, so it
-- reads as non-closed: the caller of this test reports such a goal rather than
-- deferring it.
--
-- One deliberate imprecision, so nobody has to spot it twice: T3 says "quantified
-- by the scheme JUST PRODUCED", whereas `deferrableVarIds` is a RUN-GLOBAL
-- accumulation over every scheme closed so far in this module.  That is a strictly
-- WIDER set than T3 names.  The two coincide in practice because tyvar ids are unique
-- per run, so a var quantified by some other binding's scheme cannot also be free in
-- this goal — but the coincidence is a property of id allocation, not of the test, and
-- it would stop holding if ids were ever recycled.
export
goalsClosed : ModuleCtx -> List Mono -> Bool
goalsClosed mctx goals =
  allList
    (i => IdMap.has i mctx.mcCells.deferrableVarIds.value)
    (flatMap monoUnboundIds goals)

-- the ONE interface all candidates implement, or None if they disagree (see the
-- second gate on reportAmbiguousOverlap).
candsOneIface : List KeyEntry -> Option String
candsOneIface [] = None
candsOneIface ((KeyEntry _ _ _ _ ifn _ _ _) :: rest) =
  if allList (e => keyEntryIface e == ifn) rest then Some ifn else None

findMostSpecificEntry : List KeyEntry -> List KeyEntry -> Option KeyEntry
findMostSpecificEntry [] _ = None
findMostSpecificEntry (c :: cs) all
  | entryCoversAllOthers c all = Some c
  | otherwise = findMostSpecificEntry cs all

-- is [cand]'s head pattern more specific than (or structurally equal to) every
-- entry in [all]?  Equal-head entries are covered trivially; a genuinely more-
-- general entry is NOT covered, so [cand] is rejected for it.
entryCoversAllOthers : KeyEntry -> List KeyEntry -> Bool
entryCoversAllOthers cand all = allList (entryCovers cand) all

-- #609: compares the entries' FULL head vectors (`itys`), not their arg-0 head
-- patterns.  Arg-0-only made `Ix Int Bool` and `Ix Int Char` mutually "tyHeadEq" —
-- ⊑-EQUAL, hence no unique min⊑ — so pickMostSpecificEntry fell to first-match and
-- DECLARATION ORDER decided the program's meaning.  For a single-param impl
-- `itys == [candTy]`, so this reduces to the old two lines algebraically (see
-- tySubsumesV).
entryCovers : KeyEntry -> KeyEntry -> Bool
entryCovers (KeyEntry _ _ _ _ _ candTys _ _) (KeyEntry _ _ _ _ _ otherTys _ _) =
  tyHeadEqV candTys otherTys || tyStrictlyMoreSpecificV candTys otherTys

-- ENTRY POINT 1 of 3 — the INTERFACE-keyed row selector (§3 inst =
-- min⊑(match)), read by the checker leg and by BOTH halves of the router leg.
-- It serves those three sites.
--
-- 🆕 it returns the row, not A KEY OR A string, and that is an interface
-- Obligation to the next bite.  The row carries `InstRef` — the instance identity
-- this tree does not otherwise have — so Phase 3′'s stamping bite can name the
-- selected instance at the site that selected it.  A `String`-returning selector
-- makes that bite unstatable, and a `KeyEntry`-returning one loses the identity on
-- the way out (`keyEntryOfRow` is lossy: it keeps `instRefSeq`, not `InstRef`).
--
-- `selectableHead` says which goals select at all, and from which bucket.
export
ieSelectRowByIface : SiteCtx ->
  ImplEnv ->
  IfaceRef ->
  List Mono ->
  Option ImplRow
ieSelectRowByIface sx env iface goals = do
  head <- selectableHead sx.sxModule goals
  ieRowOfEntry
    env
    (pickMostSpecificEntry
      sx
      env
      (Some iface)
      goals
      (ieCandidatesForIface env head iface goals))

-- The bucket whose instances can match the goal [goals], its first position's head
-- constructor or none, or no answer when the goal selects no instance.  A goal whose
-- first position is a variable is matched only by an instance whose head is a variable
-- there.  It selects one when some position is constructed and every variable is one a
-- binder has quantified: such a variable is rigid in the matcher (DICT-SEMANTICS §3
-- W3-inst, §6.1 points 2-3).  A goal over variables alone is its own residual, and a goal
-- with a variable still open waits for it.
export
selectableHead : ModuleCtx -> List Mono -> Option (Option HeadKey)
selectableHead mctx goals = match goalHeadCon goals
  Some hk => Some (Some hk)
  None if not (allList isBareTyvarMono goals) && allVarsQuantified mctx goals =>
    Some None
  None => None

-- Whether every variable of [goals] is quantified, by a declaration (`declaredSigVarIds`)
-- or by a scheme inference generalized (`goalsClosed`'s set).
allVarsQuantified : ModuleCtx -> List Mono -> Bool
allVarsQuantified mctx goals =
  allList
    (i =>
      IdMap.has i mctx.mcCells.deferrableVarIds.value
        || omHasKey (intToString i) mctx.mcCells.declaredSigVarIds.value)
    (flatMap monoUnboundIds goals)

-- ENTRY POINT 2 of 3 — the METHOD-keyed row selector, read by the two element-dict
-- route sites AND by the route WORD itself, through `keyForSite`.
--
-- ── #1182: the admitted declaration is read HERE, from [name] alone ───────────
-- DELIBERATELY NOT A new parameter on this function, and the reason is
-- `ieImplExistsForHead`'s verbatim — its three existence readers move together "by
-- construction rather than by diligence" precisely because the scope is projected
-- inside the one query.  Every caller passes a bare `name : String`; threading
-- `methodIfaceHere name` through them would let selection sites disagree on scope.
-- Reading it here makes that partial move unrepresentable.
--
-- ONE `omLookup` PER SELECTION, hoisted out of the row scan for the same reason
-- `ieImplExistsForHead` hoists its own ([T-PERF-HUNT]: Medaka is strict, so an in-loop
-- projection is rebuilt once per row).  It follows `selectableHead` because a goal that
-- selects nothing must not pay for the lookup.
ieSelectRowByMethod : SiteCtx ->
  ImplEnv ->
  String ->
  List Mono ->
  Option ImplRow
ieSelectRowByMethod sx env name goals = do
  head <- selectableHead sx.sxModule goals
  let admitted = methodAdmissionHere sx.sxModule name
  ieRowOfEntry
    env
    (pickMostSpecificEntry
      sx
      env
      (admittedAlone admitted)
      goals
      -- #1386: interface from the OCCURRENCE spelling, method-set membership from
      -- its ORIGIN — both projected off the one name, inside the one query.
      (ieCandidatesForMethod
        sx.sxModule.mcGraph
        env
        head
        (originMethodName sx.sxModule name)
        admitted
        goals))

admittedAlone : Option (List IfaceRef) -> Option IfaceRef
admittedAlone (Some [iface]) = Some iface
admittedAlone _ = None

-- Match an already-selected instance row against the complete predicate goal.
-- The substitution and prerequisites are projections of that same row.
export
selectedRowReqMatch : ModuleCtx ->
  List Mono ->
  ImplRow ->
  Option (List (String, Mono), List Require)
selectedRowReqMatch mctx goals (ImplRow _ _ _ itys reqs _ _) =
  match headScopeAt mctx itys goals
    HeadHolds subst => Some (subst, reqs)
    HeadShapeDiffers | HeadRowsDiffer => None

-- The same for a goal that takes the row's head by its types alone (`rowTakesGoal`): a
-- head variable stands for the goal's type, or its row, at the first position it has.
export
openRowReqMatch : ModuleCtx ->
  List Mono ->
  ImplRow ->
  Option (List (String, Mono), List Require)
openRowReqMatch mctx goals (row@(ImplRow _ _ _ itys reqs _ _))
  | not (rowTakesGoal goals row) = None
  | otherwise =
    let (_, headSig, heads) = implHeadScope mctx itys
    let headIds = map effvarIdOf headSig.svRows
    -- Links each row variable of the head to what it meets first.
    let _ =
      map
        ((head, goal) => rowsAgree mctx.mcGraph headIds head goal)
        (zip heads goals)
    map
      (binds => (headRowBindings headSig ++ binds, reqs))
      (positionBindings itys goals [])

-- The typing obligation a selected instance owes (EFFECTS-SEMANTICS §6.9).
-- Selection reads a head's shape and no effect row, so the instance it chooses
-- can write another row than the goal has; the instance was checked at its
-- head's rows and holds only where the head, at the full type, is the goal.
-- So the head is elaborated as the declaration it is and its rows are held to
-- the goal's: a row variable takes the goal's row at its position, one row
-- wherever it is repeated, and a row the head writes out must be the goal's.
-- Nothing here ranks or selects: a head whose rows differ is an error at the
-- use, never a reason to try another instance.
-- A head that writes no arrow and no row has no row of its own to differ in,
-- and its row variables in `Effect` slots are bound by the shape match, which
-- holds a repeated variable to one full type (`matchTyMonos`).
export
headScopeAt : ModuleCtx -> List Ty -> List Mono -> HeadScope
headScopeAt mctx tys goals = match matchTyMonos tys goals
  None => HeadShapeDiffers
  Some subst =>
    if not (anyList tyWritesRow tys) then
      HeadHolds subst
    else match implHeadScope mctx tys
      (_, headSig, heads) =>
        let headIds = map effvarIdOf headSig.svRows
        if allList
          (p => rowsAgree mctx.mcGraph headIds (fst p) (snd p))
          (zip heads goals) then
          HeadHolds (headRowBindings headSig ++ subst)
        else
          HeadRowsDiffer

headRowBindings : SigVars -> List (String, Mono)
headRowBindings headSig =
  map (r => (fst r, TEff (EffRow [] (Some (snd r))))) headSig.svRows

-- Whether a written type states an effect row: an arrow (a bare one states the
-- empty row) or a row in an `Effect` slot.
tyWritesRow : Ty -> Bool
tyWritesRow (TyFun _ _) = True
tyWritesRow (TyEffect _ _ _) = True
tyWritesRow (TyRow _ _ _) = True
tyWritesRow (TyApp a b) = tyWritesRow a || tyWritesRow b
tyWritesRow (TyTuple ts) = anyList tyWritesRow ts
tyWritesRow (TyConstrained _ t) = tyWritesRow t
tyWritesRow (TyNamed _ t _) = tyWritesRow t
tyWritesRow (TyQual t _ _) = tyWritesRow t
tyWritesRow (TyVar _) = False
tyWritesRow (TyCon { tyConName = _ }) = False
tyWritesRow (TyAuth _ _) = False

-- [head], a freshly elaborated instance head whose row variables are
-- [headIds], against the goal [goal] it has the shape of: every row of the
-- head agrees with the goal's row at the same position.  Shape is selection's
-- question, so a position where the two differ in shape answers True here; a
-- head type variable takes the goal's type whole.
rowsAgree : GraphCtx -> List Int -> Mono -> Mono -> Bool
rowsAgree gctx headIds head0 goal0 = go head0 goal0
  where
    go head goal = match peelQual head
      TApp h1 h2 => match peelQual goal
        TApp g1 g2 => go h1 g1 && go h2 g2
        _ => True
      TFun h1 hr h2 => match peelQual goal
        TFun g1 gr g2 => go h1 g1 && headRowTakes gctx headIds hr gr && go h2 g2
        _ => True
      TEff hr => match peelQual goal
        TEff gr => headRowTakes gctx headIds hr gr
        _ => True
      TVar _ | TCon _ _ | TRigid _ | TAuth _ | TQual _ _ => True

-- One row of the head against the goal's row.  A row the head closes, or one
-- whose variable an earlier position already bound, must be the goal's row:
-- the same atoms, each side covering the other (`IO` is the labels it joins),
-- and the same tails.  A row still ending in a variable of the head takes what
-- the goal has beyond the head's own atoms; the variable is linked, so a later
-- occurrence reads the row it took.  The head's variables are fresh to this
-- match, so linking one writes nothing the program can see.
headRowTakes : GraphCtx -> List Int -> EffRow -> EffRow -> Bool
headRowTakes gctx headIds headRow goalRow =
  let (hAtoms, hTails) = rowFlat headRow
  let (gAtoms, gTails) = rowFlat goalRow
  match hTails
    [cell] if containsI (effvarId cell) headIds =>
      if isEmptyL (atomsEscape gctx hAtoms gAtoms) then
        cell :=
          ELink
            (effvarId cell)
            (rowOfMembers gctx (atomsEscape gctx gAtoms hAtoms) gTails)
        True
      else
        False
    _ =>
      not (anyList (t => containsI (effvarId t) headIds) hTails)
        && isEmptyL (atomsEscape gctx hAtoms gAtoms)
        && isEmptyL (atomsEscape gctx gAtoms hAtoms)
        && listLen hTails == listLen gTails
        && allList (t => anyList (u => effvarId t == effvarId u) gTails) hTails

-- The report for a selected instance whose head writes another row than the
-- goal has, at the use that selected it.
export
reportHeadRowsDiffer : SiteCtx -> IfaceRef -> List Ty -> List Mono -> Unit
reportHeadRowsDiffer sx iface tys goals = match implHeadScope sx.sxModule tys
  (_, _, heads) =>
    pushTypeErrorOnceAt
      sx.sxModule
      TEffectLeak
      sx.sxSite
      (instanceRowsDifferMsg iface.irName heads goals)

-- The same for an instance unification reached (`holdReachedRow`,
-- compiler/types/tc_solve_check.mdk), whose head does not match [goals] as
-- written.
export
reportHeadDiffers : SiteCtx -> IfaceRef -> List Ty -> List Mono -> Unit
reportHeadDiffers sx iface tys goals = match implHeadScope sx.sxModule tys
  (_, _, heads) =>
    pushTypeErrorOnceAt
      sx.sxModule
      TEffectLeak
      sx.sxSite
      (instanceHeadDiffersMsg iface.irName heads goals)

-- The qualifier half of the same obligation.  An instance head states no
-- authority: a type it writes is unqualified, which is the type at its
-- domain's top, and a variable it writes takes the goal's type whole.  The
-- head at [subst] is therefore the type the instance's dictionary was built
-- at, and the goal owes it `qualifierDebtsOf`.  A goal with no qualifier owes
-- nothing, so the head is not elaborated for it.
headQualifierDebts : ModuleCtx ->
  List Ty ->
  List (String, Mono) ->
  List Mono ->
  List QualifierDebt
headQualifierDebts mctx tys subst goals =
  if anyList monoHasQualifier goals then
    qualifierDebtsOf (map (reqTyToMono mctx subst) tys) goals
  else
    []

-- A selected instance's qualifier debts, judged where the checker holds its
-- head.  Every authority is solved by then, so a debt still unpaid is an error
-- at the use: the instance was checked at its head's type, and a value it
-- returns is bounded by nothing.
export
reportHeadQualifiers : SiteCtx ->
  IfaceRef ->
  List Ty ->
  List (String, Mono) ->
  List Mono ->
  Unit
reportHeadQualifiers sx iface tys subst goals =
  let debts = headQualifierDebts sx.sxModule tys subst goals
  if not (allList qualifierDebtHolds debts) then
    let (_, _, heads) = implHeadScope sx.sxModule tys
    pushTypeErrorOnceAt
      sx.sxModule
      TAuthority
      sx.sxSite
      (instanceQualifiersDifferMsg iface.irName heads goals)

-- Before a scope takes the least solution of its authorities, a goal it
-- recorded gives each of its still-open qualifiers the bound its evidence
-- requires.  A value that reaches a method through an argument has a qualifier
-- the scope chose (an allowance above the value's authority), and the evidence
-- holds only at its own type: so the allowance rises to the top where an
-- instance head writes a type, and to the given's qualifier where a given
-- answers.  Where the context holds the predicate at several authorities, the
-- value's own is what picks between them, so the least solution is left to stand.
-- That is the forgetting a function over the unqualified type does
-- to its argument, and a result of the method then carries no qualifier.
-- Nothing is selected and nothing reported here: a debt over a written or
-- rigid authority is the checker's to judge (`reportHeadQualifiers`).  A given at
-- another authority is the evidence only where no instance has the goal's types, as one at
-- another row is (`equateGoalIndices`).
export
settleGoalQualifiers : SiteCtx -> ScopeId -> IfaceRef -> List Mono -> Unit
settleGoalQualifiers sx scope iface goals =
  settleQualifiersWithin sx scope (noGoalsMet ()) selectionDepth iface goals

settleQualifiersWithin : SiteCtx ->
  ScopeId ->
  GoalsMet ->
  Int ->
  IfaceRef ->
  List Mono ->
  Unit
settleQualifiersWithin sx scope met depth iface goals
  | depth <= 0
    || not (anyList monoHasAuthority goals)
    || not (firstMeeting met depth iface goals) = ()
  | otherwise =
    let rows = goalRows sx.sxModule iface goals
    match contextVectorsAt sx.sxModule iface goals scope
      [] => each (settleRowQualifiers sx scope met depth goals) rows
      _ if not (statedAsItStands sx.sxModule iface goals scope)
        && anyList (rowTypesMatch goals) rows =>
        each (settleRowQualifiers sx scope met depth goals) rows
      [given] => wantQualifierDebts sx (qualifierDebtsOf given goals)
      _ => ()

-- One instance the goal can still come to select.  A goal is settled while
-- some of its variables are open (a numeric literal is defaulted after its
-- scope closes), so the instances that count are those whose heads unify with
-- it, not the one a finished goal would match; each such head is owed its
-- debts, which can only raise an allowance further.  The row's `requires` and
-- supers are followed where the goal already matches its head.
settleRowQualifiers : SiteCtx ->
  ScopeId ->
  GoalsMet ->
  Int ->
  List Mono ->
  ImplRow ->
  Unit
settleRowQualifiers sx scope met depth goals row =
  let mctx = sx.sxModule
  let heads = freshRowHeads mctx row
  let rigidIds = mctx.mcCells.declaredSigVarIds.value
  match headsUnifier mctx.mcGraph rigidIds goals heads
    Some unifier =>
      wantQualifierDebts sx (qualifierDebtsThrough unifier heads goals)
      each
        ((iface, vec) =>
          settleQualifiersWithin sx scope met (depth - 1) iface vec)
        (rowFollowUps sx row goals)
    None => ()

-- The types of the goal [iface goals], and of each goal below it on the walk of
-- `settleGoalQualifiers`, that no evidence in scope answers as they stand: a given
-- answers at its own types and rows, and an instance where its head matches them.  A
-- goal with no type variable is among them while no head matches the rows and
-- authorities that are still variables in it.
export
undecidedGoals : SiteCtx -> ScopeId -> IfaceRef -> List Mono -> List Mono
undecidedGoals sx scope iface0 goals0 = go selectionDepth iface0 goals0
  where
    met = noGoalsMet ()
    go depth iface goals
      | goalVectorClosed goals
        || answersAsItStands sx.sxModule iface goals scope
        || not (firstMeeting met depth iface goals) = []
      | depth <= 0 = goals
      | otherwise =
        let rows = goalRows sx.sxModule iface goals
        let holds row = isSome (selectedRowReqMatch sx.sxModule goals row)
        if goalIsProjection goals rows
          || monoVectorClosed goals && anyList (rowHeadMatches goals) rows then
          []
        else match filterList holds rows
          _ if monoVectorClosed goals => goals
          [] => goals
          held =>
            held
              |> flatMap (row => rowFollowUps sx row goals)
              |> flatMap ((below, vec) => go (depth - 1) below vec)

-- How many instance prerequisites deep a qualifier settles before it stops.
export
selectionDepth : Int
selectionDepth = 16

-- The goals a walk bounded by `selectionDepth` has followed.  A goal that several
-- instances of a tree require is then followed once, not once for each path to it.
public export data GoalsMet = GoalsMet (Ref (OrdMap (List GoalMet)))

-- A goal followed, how much of the depth was left there, and the rows and authorities that
-- were variables in it: following it with less left, and with none of those solved since,
-- reaches nothing new.
public export data GoalMet = GoalMet {
  gmIface : IfaceRef,
  gmArgs : List Mono,
  gmDepth : Int,
  gmOpen : List Int,
}

export
noGoalsMet : Unit -> GoalsMet
noGoalsMet _ = GoalsMet (Ref omEmpty)

-- Whether the goal [iface args] is new to the walk with [depth] left, noting that it is
-- followed now.
export
firstMeeting : GoalsMet -> Int -> IfaceRef -> List Mono -> Bool
firstMeeting (GoalsMet table) depth iface args =
  let key = "\{iface.irName}#\{intToString (monoSizes args)}"
  let open = openIndexIds args
  let entries = optionOr [] (omLookup key table.value)
  let covers entry =
    entry.gmDepth >= depth
      && entry.gmOpen == open
      && sameIfaceDecl entry.gmIface iface
      && walkMonosSame entry.gmArgs args
  let isNew = not (anyListM covers entries)
  if isNew then
    let entry = GoalMet {
      gmIface = iface,
      gmArgs = args,
      gmDepth = depth,
      gmOpen = open,
    }
    table := omInsert key (entry :: entries) table.value
  isNew

-- The selected row's `requires` at the substitution its head match gives, and its
-- interface's supers at the same vector.
export
rowFollowUps : SiteCtx -> ImplRow -> List Mono -> List (IfaceRef, List Mono)
rowFollowUps sx row goals =
  let reqs = match selectedRowReqMatch sx.sxModule goals row
    Some (subst, rs) =>
      filterMap
        (r => match r.requireArgs
          [] => None
          args => Some (
            IfaceRef { irName = r.requireHead, irOrigin = r.requireOrigin },
            map (reqTyToMono sx.sxModule subst) args,
          ))
        rs
    None => []
  let supers =
    filterMap
      ((sup, vec) => map (v => (sup, v)) vec)
      (directSuperGoals sx.sxModule.mcGraph (ieRowIface row) goals)
  reqs ++ supers

-- Each debt not yet paid that names an authority the open scopes can still
-- solve, as obligations of the innermost one.
wantQualifierDebts : SiteCtx -> List QualifierDebt -> Unit
wantQualifierDebts sx debts =
  let mctx = mctxAt sx.sxSite sx.sxModule
  each
    (debt =>
      if not (qualifierDebtHolds debt) then match debt
        QualifierTop q =>
          if authorityOpen mctx q then
            wantAuthority mctx (authTop (authDomainTop q)) q
        QualifierSame a b =>
          if authorityOpen mctx a || authorityOpen mctx b then
            wantAuthority mctx a b
            wantAuthority mctx b a)
    debts

-- Whether an authority still names a variable inference may solve.
authorityOpen : ModuleCtx -> Authority -> Bool
authorityOpen mctx q =
  anyList
    (cell =>
      not
        (isClosedLevel (authvarLevel cell)
          || IdMap.has (authvarId cell) mctx.mcCells.rigidAuthvarsRef.value))
    (authVars (authNorm q))

-- Exact prerequisite routing consumes the complete predicate vector and the row
-- already selected for the route word.  The checker uses the same row matcher.
export
implDictRoutesForRow : SiteCtx ->
  String ->
  ScopeId ->
  List Mono ->
  ImplRow ->
  List Route
implDictRoutesForRow sx encl useScope goals row =
  match selectedRowReqMatch sx.sxModule goals row
    Some (subst, reqs) =>
      argImplReqRoutes
        sx
        encl
        useScope
        subst
        reqs
        (reqWalkSeed sx.sxModule.mcGraph (ieRowIface row) goals)
    None => []

-- Missing predicate-vector metadata keeps the scalar result-head match used by
-- the legacy return path.  Exact callers use selectedRowReqMatch instead.
legacyReturnReqRoutesForRow : SiteCtx ->
  String ->
  ScopeId ->
  Mono ->
  ImplRow ->
  List Route
legacyReturnReqRoutesForRow sx encl useScope resultMono row =
  match ieRowHeadTriple (Some row)
    Some (headTy, implTys, reqs) =>
      match headSubstWithParams headTy implTys resultMono [resultMono]
        Some subst =>
          argImplReqRoutes
            sx
            encl
            useScope
            subst
            reqs
            (reqWalkSeed sx.sxModule.mcGraph (ieRowIface row) [resultMono])
        None => []
    None => []

-- Build the impl head substitution.  Always match the impl HEAD (`Set a`) against
-- the result mono (the historical single-param behaviour, byte-identical when no
-- extra param info is supplied).  THEN, when the caller has the interface's FULL
-- param monos (`[Set _a, Int]` for a multi-param interface) and they line up with
-- the impl's full type-arg patterns (`[Set a, a]`), additionally match the trailing
-- patterns against the trailing param monos and merge — preferring a concrete head
-- (Int) over a free var (_a) on a key collision.  This recovers the element grounding
-- (`a ↦ Int`) the head-only match lost.  When the param monos don't line up (a plain
-- result-only call, or a shape mismatch) the head match alone stands.
headSubstWithParams : Ty ->
  List Ty ->
  Mono ->
  List Mono ->
  Option (List (String, Mono))
headSubstWithParams headTy implTys resultMono paramMonos =
  map
    (headSub => augmentWithParams headSub implTys paramMonos)
    (matchTyMono headTy resultMono)

-- When the impl's full type-arg patterns line up with the interface's full param
-- monos (a multi-param interface), fold the trailing element groundings into the
-- head subst (concrete-wins); otherwise return the head subst unchanged.
augmentWithParams : List (String, Mono) ->
  List Ty ->
  List Mono ->
  List (String, Mono)
augmentWithParams headSub implTys paramMonos
  | listLen implTys == listLen paramMonos
    && listLen paramMonos > 1 = match matchTyMonos implTys paramMonos
    Some full => mergeSubstPreferConcrete headSub full
    None => headSub
  | otherwise = headSub

-- Whether the pairs a repeated head variable binds are one type under one substitution
-- of the goal's free variables.  A variable a closed binder declared
-- (`declaredSigVarIds`) is a constant here, not one of the goal's free variables: a
-- repeated head variable never equates it with another type (DICT-SEMANTICS §3).
matchEqPairs : ModuleCtx -> List (Mono, Mono) -> Bool
matchEqPairs _mctx [] = True
matchEqPairs mctx pairs0 =
  let pairs =
    rigidSigPairs mctx.mcGraph mctx.mcCells.declaredSigVarIds.value pairs0
  let subst = Ref []
  cohOverlapGo subst pairs
    && allList (p => matchEqMono subst (fst p) (snd p)) pairs

-- Each head position matched on its own, its bindings in position order.
export
positionBindings : List Ty ->
  List Mono ->
  List (String, Mono) ->
  Option (List (String, Mono))
positionBindings [] [] acc = Some acc
positionBindings (p :: ps) (c :: cs) acc = match matchTyMono p c
  None => None
  -- Bound: one step per head position of one instance, so a handful of bindings.
  -- lint-disable-next-line rule-accumulator-append
  Some s => positionBindings ps cs (acc ++ s)
positionBindings _ _ _ = None

-- The bindings of a variable the head repeats, each later one paired with the first.
export
repeatedBindings : List (String, Mono) ->
  List (String, Mono) ->
  List (Mono, Mono)
repeatedBindings [] _ = []
-- Bound: `seen` holds the type-variable bindings of one instance head.
-- lint-disable-next-line rule-list-as-set
repeatedBindings ((k, v) :: rest) seen = match lookupAssoc k seen
  Some first => (first, v) :: repeatedBindings rest seen
  None => repeatedBindings rest ((k, v) :: seen)

-- THE LADDER'S SELECTOR-REACHABILITY PROPERTY, inscribed so the next refactor
-- cannot violate it silently.  Every impl-row SELECTOR call reachable from `entail`
-- lies in an inst arm (`entailInst`) or in an element-route helper called from one.
-- No selector call may be reachable from `entailAssum` or
-- `entailAssumRoute`: the assum rung is one lookup in the given store (`givenFor`).
--
-- `entailFallback` has two reaching paths, and neither is a violation, but they are why
-- the rule above stops naming it.  `EKNestedTop`'s `CountImpls` policy goes
-- `undeterminedRoute` → `routeUndeterminedTop`, which answers THIS goal by its
-- CANDIDATES (`goalCandidates`: one, or a stable minimum → that instance; two or more
-- otherwise → `T-AMBIGUOUS-INSTANCE`), never by selection — and only THEN routes the
-- chosen impl's own nested `requires` through `argImplRequiresRoutesForRow`, each a
-- FRESH sub-goal descending the ladder again, not this goal being answered on a later rung.  A refactor
-- that let the fallback rung answer the ladder's own goal by selection IS the violation
-- this property forbids; the `KeepNone` policy (every element-dict recursion) cannot
-- reach even this path.  The `CommitSuper` policy (a super segment) reaches
-- `committedSuperRoute` the same way: it answers a goal over variables alone by the
-- candidates the checker's super judgment counted (`stableGoalReach`).
--
-- Why it matters.  DICT-SEMANTICS §3 pins the precedence: assum strictly precedes
-- inst, which strictly precedes fallback.  Letting a later rung answer a goal an
-- earlier rung could have answered re-routes a dict cell from a CALLER-SUPPLIED
-- PARAMETER to a STATICALLY SELECTED impl — the wrong value, at exit 0, with no
-- diagnostic.  A selector call sitting on an assum or fallback arm is precisely how
-- that happens, which is why this is a placement rule and not a tidiness point.
--
-- IT IS A reachability property, not A COUNT — and the count form is false on A
-- CORRECT TREE.  There are legitimately TWO selector calls per inst arm: one for the
-- primary route word, one inside the element-route helper.  At `EKArg` and `EKOp` those
-- two deliberately ask about DIFFERENT methods — the element helper is keyed on the
-- `innerDefaultMethod`-reduced name when the head's impl does not itself define the
-- method (`ieDefinesReqMethodAt`).  Any *"one selector call per arm"* rule would license
-- collapsing them, which changes WHICH IMPL'S context is discharged (§6 C2).  Do not
-- restate this property in the count form.
--
-- AND A GREP OF `ieSelectRowBy*` is not the check.  `concreteReqMatchByIface` is a
-- LEGITIMATE selector call outside this ladder — it is the obligation channel's evidence
-- check, not a routing decision — and is out of scope here.  An audit that greps the
-- selector names without excluding it reports a false violation.
-- THE inst arm projects through `headTyconMono`, THE DISPATCH-KEY PROJECTION,
-- not through the name-only `headTyconNameMono`, as `goalHeadCon` does: `entail` is
-- a ROUTING decision (its result is stamped straight into a site's route ref by
-- `resolveArgStamp`), so it owes the goal-side dispatch key, and the name-only
-- projection cannot express that because the two answer differently at `TFun`.
--
-- MEASURED (#1617): this line alone decides it, with both head projections
-- and both definition-side tags agreeing on `__fun__`: an arg-position
-- occurrence (`sz : a -> Int` dispatches on its ARGUMENT, so it is stamped here
-- and not by `resolveSites`) took the `None => entailFallback` arm, left the site
-- `RNone`, and the emitter arg-tag-dispatched over a closure.  The typed Core-IR
-- dump showed `CMethod "sz" RNone` beside two correctly-tagged
-- `CImplTagged "__fun__"` entries — impl side fixed, goal side fixed, route still
-- unstamped.
--
-- The name is projected INSIDE the arm, not with `map headKeyName` over the
-- `Option` — same reason `headTyconNameMono` exists at all
-- (`compiler/AGENTS.md`): Medaka is strict, so the combinator spelling would
-- allocate a second `Option` on every entailment to throw it away.
export
entail : SiteCtx ->
  String ->
  Mono ->
  String ->
  ScopeId ->
  EntailKind ->
  (Route, List Route)
entail sx name m encl useScope kind =
  let goal = goalOfKind sx.sxModule name m kind
  match entailAssum sx.sxModule goal useScope
    Some given =>
      noteAssumption sx.sxModule.mcGraph useScope given
      let route = givenEntryRoute sx.sxModule.mcGraph given (dname =>
        entailAssumRoute dname kind)
      noteNumericEntailment sx kind useScope None route []
      (route, [])
    None => match headTyconMono m
      Some hk => entailInst sx name m encl useScope (headKeyTag hk) kind
      None => match entailOpenHead sx name goal encl useScope kind
        Some result => result
        None =>
          let route = entailFallback sx encl useScope m kind
          noteNumericEntailment sx kind useScope None route []
          (route, [])

-- inst for a goal whose site's own type, the one the dispatch tag is read from, is a
-- variable.  The goal can still select an instance by its other positions
-- (`selectableHead`), or have been determined by the one instance it unifies with at a
-- boundary (DICT-SEMANTICS §3 "Determination by the one unifying instance"), whose commit
-- is then its evidence.  The word and the prerequisites are projections of that one row.
entailOpenHead : SiteCtx ->
  String ->
  Option ClassPredicate ->
  String ->
  ScopeId ->
  EntailKind ->
  Option (Route, List Route)
entailOpenHead _sx _ None _ _ _ = None
entailOpenHead sx name (Some goal) encl useScope kind = do
  let goals = goal.predicateArguments
  let env = sx.sxModule.mcCells.bodyImplEnvRef.value
  row <- orElseOpt
    (ieSelectRowByIface sx env goal.predicateInterface goals)
    (determinedGoalInstance sx.sxModule goal.predicateInterface goals)
  match kind
    EKNestedTop _ _ walk _ =>
      map
        (m => (nestedRowRoute sx encl useScope m goals walk row, []))
        (head goals)
    _ => Some (rowSiteRoutes sx name encl useScope goals row)

-- The route and the prerequisite routes of a site of the method [name] at [goals], both
-- read from the one instance [row].
rowSiteRoutes : SiteCtx ->
  String ->
  String ->
  ScopeId ->
  List Mono ->
  ImplRow ->
  (Route, List Route)
rowSiteRoutes sx name encl useScope goals row = (
  instanceRoute
    (rowRouteKey row)
    []
    (selectedCallSupers sx name (Some row) encl useScope goals),
  implDictRoutesForRow sx encl useScope goals row,
)

noteNumericEntailment : SiteCtx ->
  EntailKind ->
  ScopeId ->
  Option IfaceRef ->
  Route ->
  List Route ->
  Unit
noteNumericEntailment sx (EKNumReturn predicate _ _ origin) scope selected route prereqs =
  noteNumericPredicateTrace
    sx.sxModule.mcGraph
    NPTReturn
    predicate
    scope
    origin
    selected
    (Some route)
    prereqs
noteNumericEntailment sx (EKPredicateOp _ predicate) scope selected route prereqs =
  noteNumericPredicateTrace
    sx.sxModule.mcGraph
    NPTArithmetic
    predicate
    scope
    sx.sxSite
    selected
    (Some route)
    prereqs
noteNumericEntailment _sx _ _ _ _ _ = ()

-- Assum and super (DICT-SEMANTICS §3): the given in scope that states the goal, its
-- interface and its whole argument vector (`givenFor`).  It takes precedence over inst: a
-- predicate in scope is used, and an instance answers only when no given does.
entailAssum : ModuleCtx -> Option ClassPredicate -> ScopeId -> Option GivenEntry
entailAssum mctx goal useScope = do
  p <- goal
  givenFor mctx.mcGraph p.predicateInterface p.predicateArguments useScope

-- The predicate a site of [kind] poses.  An operator's is its built-in class at the
-- operand's type (R-CLASS-IDENTITY), whichever method of that spelling the module's scope
-- binds; a nested goal's vector is [m] and the positions the kind carries.
goalOfKind : ModuleCtx -> String -> Mono -> EntailKind -> Option ClassPredicate
goalOfKind mctx name _ (EKReturn fullMono _) =
  occurrenceGoalOf mctx name fullMono []
goalOfKind mctx name _ (EKArg fullMono omitted) =
  occurrenceGoalOf mctx name fullMono omitted
goalOfKind _mctx _ _ (EKNumReturn predicate _ _ _) = Some predicate
goalOfKind _mctx _ _ (EKPredicateOp _ predicate) = Some predicate
goalOfKind mctx name m (EKOp _) =
  map
    (c => ClassPredicate {
      predicateInterface = builtinIfaceRef mctx.mcGraph c,
      predicateArguments = [m],
    })
    (builtinClassOfMethod name)
goalOfKind _mctx _ m (EKNestedTop iface _ _ rest) = Some ClassPredicate {
  predicateInterface = iface,
  predicateArguments = m :: rest,
}

entailAssumRoute : String -> EntailKind -> Route
entailAssumRoute dname (EKReturn _ isRp) =
  if isRp then RDictFwd dname else RDict dname
entailAssumRoute dname (EKNumReturn _ _ isRp _) =
  if isRp then RDictFwd dname else RDict dname
entailAssumRoute dname (EKNestedTop _ _ _ _) = RDict dname
entailAssumRoute dname (EKArg _ _) = RDict dname
entailAssumRoute dname (EKOp _) = RDict dname
entailAssumRoute dname (EKPredicateOp _ _) = RDict dname

selectReturnRow : SiteCtx -> ImplEnv -> String -> List Mono -> Option ImplRow
selectReturnRow sx env name goals = match ieSelectRowByMethod sx env name goals
  Some row => Some row
  None => do
    iface <- methodIfaceHere sx.sxModule name
    determinedGoalInstance sx.sxModule iface goals

-- The instance a boundary's determination committed [iface]'s goal [goals] to
-- (`fileDeterminedRow`).  Selection by head constructor names nothing for a goal
-- whose first position is still a variable, such as one committed to a headless
-- instance; the commit is that goal's evidence.  The route reads the boundary's
-- decision rather than deciding again.
export
determinedGoalInstance : ModuleCtx -> IfaceRef -> List Mono -> Option ImplRow
determinedGoalInstance _mctx _ [] = None
determinedGoalInstance mctx iface (first :: rest) = match normalize first
  TVar cell =>
    let goals = first :: rest
    let filed =
      optionOr
        []
        (IdMap.get (tyvarId cell) mctx.mcCells.determinedRowsRef.value)
    -- PERF: N goals of one predicate file N entries, the first of which answers each.
    map fst (find (determinedEntryAnswers iface goals) filed)
  _ => None

-- inst: a concrete head [tag].  EKReturn → canonical full-type key + split element routes
-- (implRef-bound); EKNestedTop → the min⊑ winner's canonical key with requires PACKED
-- into the primary RKey (RNone when no row answers the vector);
-- EKArg → same canonical RKey primary as EKReturn but element routes keyed on the
-- (default-reduced) method via argImplDictRoutesForEncl; EKOp → stampOpRouteVal (builtin
-- head → RNone do-nothing, else RKey with reqs packed in, no separate element routes).
entailInst : SiteCtx ->
  String ->
  Mono ->
  String ->
  ScopeId ->
  String ->
  EntailKind ->
  (Route, List Route)
-- The exact arm selects on the interface's full instantiated parameter vector and
-- uses that same row and vector for both the route word and prerequisites.  A method
-- with no registered vector retains the legacy scalar result-head match.
entailInst sx name m encl useScope _ (EKReturn fullMono _) =
  let env = sx.sxModule.mcCells.bodyImplEnvRef.value
  match ifaceParamMonos sx.sxModule name fullMono
    Some goals => match selectReturnRow sx env name goals
      Some row =>
        let routeKey = rowRouteKey row
        let routes = implDictRoutesForRow sx encl useScope goals row
        (
          instanceRoute
            routeKey
            []
            (selectedCallSupers sx name (Some row) encl useScope goals),
          routes,
        )
      -- No row: the goal has no instance, and the site keeps no route.
      None => (RNone, [])
    -- A method's occurrence with no vector selects nothing (`occurrenceVector`).
    None if isSome (methodEntryHere sx.sxModule name) => (RNone, [])
    -- A method without predicate-vector metadata retains the scalar result-head
    -- selection and substitution used by the compatibility path.
    None => match ieSelectRowByMethod sx env name [m]
      Some row =>
        let routeKey = rowRouteKey row
        let routes = legacyReturnReqRoutesForRow sx encl useScope m row
        (
          instanceRoute
            routeKey
            []
            (selectedCallSupers sx name (Some row) encl useScope [m]),
          routes,
        )
      -- No vector and no row: the site keeps no route.  An occurrence of a spelling
      -- with two or more admitted declarations never reaches here: its route is
      -- `resolveAdmittedSite`'s, and its verdict `checkAdmittedOccObl`'s.
      None => (RNone, [])
entailInst sx name _m encl useScope _ (kind@(EKNumReturn predicate _ _ _)) =
  let goals = predicate.predicateArguments
  let env = sx.sxModule.mcCells.bodyImplEnvRef.value
  match ieSelectRowByIface sx env predicate.predicateInterface goals
    Some (row@(ImplRow _ _ selectedIface _ _ _ _)) =>
      let sups = selectedCallSupers sx name (Some row) encl useScope goals
      let route = instanceRoute (rowRouteKey row) [] sups
      let routes = implDictRoutesForRow sx encl useScope goals row
      noteNumericEntailment sx kind useScope (Some selectedIface) route routes
      (route, routes)
    None =>
      noteNumericEntailment sx kind useScope None RNone []
      (RNone, [])
-- The primary route is the canonical key of the MOST-SPECIFIC impl (iface-keyed),
-- and every nested-`requires`/super-projection goal funnels through here, with
-- the packed requires coming from that same winner.
--
-- A nested/top `requires` goal is a PREDICATE: its goal is the predicate's whole
-- argument vector (§3 `match(IE, C τ̄)`), not its subject mono. [rest] is `[]` at
-- every caller with no goal vector, so those sites are unchanged.
--
-- The top-level `=>`-constrained-call leg also threads its own goal vector through
-- this arm, carrying the vector recorded at SIGNATURE REGISTRATION
-- (the `psArgs` of the function's `funPredicateSlotsRef` slots).  A dict slot per
-- predicate would move the emitted dict arity; that is #607 punch-list item 3, open.
entailInst sx _ m encl useScope _ (EKNestedTop iface _ walk rest) =
  -- Select the row once and hand that same value to both the route-word and
  -- prerequisite projections.  This makes §6 C2 structural: the dictionary names
  -- the same impl whose context it discharges.
  let goals = m :: rest
  let env = sx.sxModule.mcCells.bodyImplEnvRef.value
  match ieSelectRowByIface sx env iface goals
    Some row => (nestedRowRoute sx encl useScope m goals walk row, [])
    -- No instance answers the vector (a call of `f : K x y => x -> String` leaves
    -- the constraint-only `y` undetermined): the dictionary keeps no route, and the
    -- evidence judgment rejects the call (`compiler/types/evidence_complete.mdk`).
    None => (RNone, [])
-- #609: select on the interface's FULL param vector (§5 — the dispatch type is the
-- instantiated vector `T̄`), not on the discriminating ARGUMENT's mono alone.
-- [goals] is bound ONCE and fed to BOTH arms: the method route (`routeKey`) and the
-- selected impl's own `requires`-context routes.  That is not a tidiness point — §6
-- C2 requires the impl dispatched to and the impl whose context is discharged to be
-- the SAME impl; computing the vector here but handing the scalar `m` to
-- argImplDictRoutesForEncl would let the two arms select differently at n≥2.  Sharing
-- one binding makes them agree by construction.
entailInst sx name m encl useScope tag (EKArg fullMono omitted) =
  let goals = occurrenceVector sx.sxModule name m fullMono omitted
  let (siteKey, selected) = keyForSite sx name goals
  -- Graph-global, off `bodyImplEnvRef` — see `ieDefinesReqMethodAt`,
  -- which carries the measured repro.  The head is `headTyconMono m`, the `HeadKey`
  -- whose name IS this arm's `tag` (`entail` derives `tag` from the same `m` via
  -- `headKeyTag`), NOT `goalHeadCon goals` — this guard asks about
  -- the DISCRIMINATING mono's head, and re-aiming it at the vector's head would be a
  -- second, unrelated semantic change at n>=2.
  let dictName =
    if ieDefinesReqMethodAt
      sx.sxModule.mcCells.bodyImplEnvRef.value
      name
      (headTyconMono m) then
      name
    else
      innerDefaultMethod name
  -- The selected impl's head is matched against the interface's first parameter,
  -- not the discriminating argument: `shL : List a -> …` dispatches on a `List a`
  -- argument, and at `a = List Int` matching `impl Sh (List b)` against that argument
  -- would bind `b` to `List Int` where the instance's `b` is `Int`.
  let subject = match goals
    g :: _ => g
    [] => m
  match siteKey
    Some routeKey => (
      instanceRoute
        routeKey
        []
        (selectedCallSupers sx name selected encl useScope goals),
      argImplDictRoutesForEncl sx encl useScope dictName tag subject goals,
    )
    -- The argument has a constructor and the interface's first parameter none: the
    -- evidence is the instance a boundary's determination took, if one did.  Without
    -- it the site keeps no route word, and its obligation is the verdict.
    None =>
      let determined =
        methodIfaceHere sx.sxModule name
          |> flatMap (iface => determinedGoalInstance sx.sxModule iface goals)
      match determined
        Some row => rowSiteRoutes sx name encl useScope goals row
        None => (
          RNone,
          argImplDictRoutesForEncl sx encl useScope dictName tag subject goals,
        )
entailInst sx name m encl useScope tag (EKOp isBinop) =
  (stampOpRouteVal sx isBinop encl useScope name m tag, [])
entailInst sx name m encl useScope _ (EKPredicateOp _ predicate) =
  (stampPredicateOpRouteVal sx encl useScope name m predicate, [])

-- A dictionary's super segment at the goal vector [goals]: one route per DIRECT
-- super of [iface], in declaration order, each solved at that same goal by the whole
-- ladder (DICT-SEMANTICS §2: supers are resolved per construction goal, assum
-- before inst).  [walk] is the walk that reached [goals], before [goals] itself was
-- entered: a super goal is entered beside it, not below it, and the declared super graph
-- is acyclic (W1), so it cannot recur on its own.
export
superRoutesAt : SiteCtx ->
  IfaceRef ->
  String ->
  ScopeId ->
  List Mono ->
  ReqWalk ->
  List Route
superRoutesAt sx iface encl useScope goals walk =
  let supers = directSuperGoals sx.sxModule.mcGraph iface goals
  let several = match supers
    _ :: _ :: _ => True
    _ => False
  map (superRouteAt sx encl useScope walk several) supers

superRouteAt : SiteCtx ->
  String ->
  ScopeId ->
  ReqWalk ->
  Bool ->
  (IfaceRef, Option (List Mono)) ->
  Route
superRouteAt sx encl useScope walk several (superIface, superArgs) =
  match superArgs
    Some (g0 :: gs) =>
      let build walkSx =
        routeOfD walkSx superIface encl useScope CommitSuper g0 gs walk
      noteInnerRoute sx (if several then
        superDictionary sx encl useScope walk superIface (g0 :: gs) build
      else
        build sx)
    _ => noteInnerRoute sx RNone

-- The dictionary [build] makes of a super goal, made once in a walk.  A super can be
-- reached along many paths of the super graph, and paths part only at an interface
-- with several supers: an only super is not recorded, since the first such interface
-- below it is.
superDictionary : SiteCtx ->
  String ->
  ScopeId ->
  ReqWalk ->
  IfaceRef ->
  List Mono ->
  (SiteCtx -> Route) ->
  Route
superDictionary sx encl useScope walk iface goals build =
  let key = superGoalKey walk iface goals
  let memo = reqWalkMemo walk
  let follow walkSx = [build walkSx]
  optionOr
    RNone
    (head (routesMemoized sx encl useScope iface goals None key memo follow))

-- The memo bucket of a super goal, which [walk] has not entered.
superGoalKey : ReqWalk -> IfaceRef -> List Mono -> String
superGoalKey (ReqWalk _ fuel _) iface goals =
  let size = intToString (monoSizes goals)
  "super \{iface.irName}#\{size}#\{intToString fuel}"

-- The dictionary of a goal's selected instance [row]: the row's word, its `requires`
-- answered at [goals], and its own supers.  The word and the context are projections
-- of one row, so the dictionary names the impl whose context it discharges (§6 C2).
nestedRowRoute : SiteCtx ->
  String ->
  ScopeId ->
  Mono ->
  List Mono ->
  ReqWalk ->
  ImplRow ->
  Route
nestedRowRoute sx encl useScope m goals walk (row@(ImplRow _ _ selectedIface _ _ _ _)) =
  instanceRoute
    (rowRouteKey row)
    (argImplRequiresRoutesForRow sx encl useScope m goals walk row)
    (superRoutesAt sx selectedIface encl useScope goals walk)

-- A super goal no dictionary in scope answers and no head constructor selects for: a
-- goal over variables alone.  It is built from the instance the checker's super
-- judgment selected for it (`superGoalEntered`, `residualSelectionStable`), never
-- re-selected at the value: a variable a binder declared is rigid, so the instance is
-- the min⊑ of those matching the goal (DICT-SEMANTICS §6.1.3); a variable the binder
-- generalized reaches it here only when that selection is stable.
committedSuperRoute : SiteCtx ->
  String ->
  ScopeId ->
  IfaceRef ->
  ReqWalk ->
  List Mono ->
  Route
committedSuperRoute _sx _ _ _ _ [] = RNone
committedSuperRoute sx encl useScope iface walk (goals@(m :: _)) =
  match stableGoalReach sx.sxModule [] iface goals
    ReachOne row if rowHeadMatches goals row =>
      nestedRowRoute sx encl useScope m goals walk row
    _ => RNone

-- The super segment of a method-call primary `RKey`.  A call whose selected instance
-- supplies [name] only selects it, so the route carries none; a call whose instance
-- inherits [name]'s default hands that default the instance's dictionary itself (the
-- default's receiver), so the route carries the dictionary's supers, solved at the
-- goal like any dictionary's.
export
selectedCallSupers : SiteCtx ->
  String ->
  Option ImplRow ->
  String ->
  ScopeId ->
  List Mono ->
  List Route
selectedCallSupers sx name (Some (ImplRow _ _ iface _ _ supplied _)) encl useScope goals =
  if contains name supplied then
    []
  else
    superRoutesAt
      sx
      iface
      encl
      useScope
      goals
      (reqWalkStart sx.sxModule.mcGraph)
selectedCallSupers _sx _ None _ _ _ = []

entailFallback : SiteCtx -> String -> ScopeId -> Mono -> EntailKind -> Route
entailFallback _sx _ _ _ (EKReturn _ _) = RNone
entailFallback _sx _ _ _ (EKNumReturn _ _ _ _) = RNone
entailFallback sx encl scope m (EKNestedTop iface policy walk rest) =
  undeterminedRoute sx encl scope iface policy walk (m :: rest)
entailFallback _sx _ _ _ (EKArg _ _) = RNone
entailFallback _sx _ _ _ (EKOp _) = RNone
entailFallback _sx _ _ _ (EKPredicateOp _ _) = RNone

-- #217: the walk-carrying core of routeOf.  [walk] threads the shared `requires`
-- measure through the aware recursion (routeOfD → argImplRequiresRoutesForRow →
-- argImplReqRoutes → argReqRoute → routeOfD); the goal is entered in
-- argImplRequiresRoutesForRow, once per impl level.
-- #1154 (F-3a): [rest] carries the predicate's goal args past arg 0 (see EKNestedTop).
export
routeOfD : SiteCtx ->
  IfaceRef ->
  String ->
  ScopeId ->
  Undetermined ->
  Mono ->
  List Mono ->
  ReqWalk ->
  Route
-- A thin adapter over `entail` (EKNestedTop kind).  The nested/top ladder
-- packs its `requires` into the primary RKey, so `snd` is empty and only `fst` is read —
-- byte-identical to the pre-S3b arm-by-arm body.  The requires recursion still lands back
-- here via argImplRequiresRoutesForRow → argImplReqRoutes → argReqRoute → routeOfD, with the
-- walk threaded through the EKNestedTop payload.
routeOfD sx iface encl useScope policy m rest walk =
  fst (entail sx "" m encl useScope (EKNestedTop iface policy walk rest))

undeterminedRoute : SiteCtx ->
  String ->
  ScopeId ->
  IfaceRef ->
  Undetermined ->
  ReqWalk ->
  List Mono ->
  Route
undeterminedRoute _sx _ _ _ KeepNone _ _ = RNone
undeterminedRoute sx _ scope _ (CountImpls iface) _ goal =
  routeUndeterminedTop sx scope iface goal
undeterminedRoute sx encl scope iface CommitSuper walk goal =
  committedSuperRoute sx encl scope iface walk goal

-- The undetermined-constraint resolution (DICT-SEMANTICS §3): the instances the
-- goal [goal] can still reach, counted by `goalCandidates` and decided by
-- `goalReach` exactly as a boundary's verdict decides them.  None leaves the goal no
-- route; one, or a stable minimum, is its route; any other count is ambiguous.
routeUndeterminedTop : SiteCtx -> ScopeId -> IfaceRef -> List Mono -> Route
routeUndeterminedTop sx scope ifaceRef goal
  | ifaceRef.irName == "" = RNone
  | otherwise =
    match (goalReach
      goal
      (goalCandidates
        sx.sxModule
        omEmpty
        goal
        (goalRows sx.sxModule ifaceRef goal)))
      ReachNone => RNone
      -- A goal on a scheme-quantified variable is the caller's: the one instance it
      -- reaches is not chosen for it.
      ReachOne _ if not (monoVectorClosed goal)
        && goalsClosed sx.sxModule goal => RNone
      ReachOne row => undeterminedRowRoute sx scope ifaceRef goal row
      -- No route and no diagnostic: the boundary verdict (`goalReach` at quiescence)
      -- owns an ambiguous goal and reports it once at its own site.
      ReachMany => RNone

-- The route of the one instance [row] an undetermined goal reaches: its canonical
-- word, its prerequisites answered at the goal, and each super of [ifaceRef], which
-- the goal leaves undetermined too, answered by the same rule.
undeterminedRowRoute : SiteCtx ->
  ScopeId ->
  IfaceRef ->
  List Mono ->
  ImplRow ->
  Route
undeterminedRowRoute _sx _ _ [] _ = RNone
undeterminedRowRoute sx scope ifaceRef (m :: rest) row =
  instanceRoute
    (rowRouteKey row)
    (argImplRequiresRoutesForRow
      sx
      ""
      scope
      m
      (m :: rest)
      (reqWalkStart sx.sxModule.mcGraph)
      row)
    (map
      ((superIface, _) =>
        noteInnerRoute
          sx
          (routeUndeterminedTop sx scope superIface (m :: rest)))
      (directSuperGoals sx.sxModule.mcGraph ifaceRef []))

-- The requires recursion, which answers every nesting level by the whole ladder, givens
-- first: e.g. a `Debug (Map k v)` impl body's `debug (entries m)` arg-
-- stamps `List (k, v)` → RKey "List" recursing into the tuple `(k, v)` whose element
-- vars `k`/`v` ARE the enclosing impl's `requires Debug k, Debug v` dict params
-- (givens of its body's scope), so they route RDict $dict_debug_<slot>, NOT RNone.
-- The emitted element-dict cell carries the live impl dicts instead of a null (0)
-- field — the null field was the SIGSEGV (the inner per-element debug/eq/compare
-- dispatched through a 0 dict).
-- #217: this is now the SOLE requires recursion — the return position
-- (implDictRoutesIn) routes through here too, no longer through a blind twin.
-- (There is no depth-0 wrapper: seed `reqWalkStart` at an entry point.)
--
-- Termination is the shared `requires` measure (`reqWalkEnter`, DICT §3 W2), the same
-- one every solving walk uses: a step to a strictly smaller goal is free, so a ground
-- chain like `impl Tag (Wrap a) requires Tag a` at `Wrap^34 Int` routes at any depth
-- its type needs (#1576); a non-shrinking step spends fuel; a repeated goal is a cycle.
-- This walk also enters each super of a goal beside it (`superRoutesAt`) and follows
-- that super instance's `requires`.  The solving walks follow the same goals under that
-- measure, the super goals included (`superGoalsEntered`, entered beside the goal the
-- same way), and reject a cycle or a spent walk at the goal's site, so this walk
-- reaches either outcome only on a rejected program (`requiresRouteWalkCut`).
--
-- The caller supplies the selected row, so the route word and the context it
-- discharges name the same impl (§6 C2) by construction.
argImplRequiresRoutesForRow : SiteCtx ->
  String ->
  ScopeId ->
  Mono ->
  List Mono ->
  ReqWalk ->
  ImplRow ->
  List Route
argImplRequiresRoutesForRow sx encl useScope m goals walk row =
  match reqWalkEnter walk (ieRowIface row) goals
    ReqOn next => routeWalkMemoized
      sx
      encl
      useScope
      goals
      row
      next
      (walkSx => match ieRowHeadTriple (Some row)
        Some (headTy, itys, reqs) =>
          match headSubstWithParams headTy itys m goals
            Some subst => argImplReqRoutes walkSx encl useScope subst reqs next
            None => []
        None => [])
    cut => requiresRouteWalkCut sx.sxModule.mcGraph cut

-- A route walk that met a cycle or ran out of fuel.  The solving walks share its
-- measure and follow the same goals, a super instance's `requires` included
-- (`superGoalsEntered`), and reject the goal at its site, so this is reached only on a
-- program that already carries a type error, and its routes are never emitted.  With no error
-- recorded it is a compiler invariant failure, never a silent `[]` (#1910).
requiresRouteWalkCut : GraphCtx -> ReqStep -> List Route
requiresRouteWalkCut gctx _ =
  if typeErrorsArmed gctx () then
    []
  else
    panic "requires route walk reached a goal the solving walks did not accept"

-- ── D3b-1: arg-position element-dict routing ────────────────────────────────
-- The argument-position analogue of implDictRoutesFor.  Same impl-table match +
-- head-pattern unification against the discriminating-argument mono, but each
-- requires route is computed by routeOf: a recursive
-- element of the SAME parametric type (the impl's own element tyvar `a`, still a
-- registered constraint var) forwards the in-scope `$dict_<method>_<slot>` param
-- (RDict); a concrete element (`MyList Int`) materializes a static RKey.  #217: the
-- return position (implDictRoutesIn) now shares this same aware requires recursion — the
-- two chains were unified; this entry runs for emit-path arg stamps specifically.
-- #609: the operator route passes the singleton [mono] — and unlike the
-- deferred EKNestedTop case this is not a scope cut, it is EXACT: every interface
-- owning an operator method is single-param (`Eq a`, `Ord a`, `Num a`,
-- `Semigroup a`, `Monoid a` in stdlib/core.mdk), so `itys` has length 1, the
-- lengths agree, and the singleton IS the full vector — matchTyMonos [hty] [m]
-- reduces to matchTyMono hty m.  Should a multi-param interface ever own an
-- operator, entryHeadMatches degrades to the arg-0 fallback rather than
-- mis-selecting.
-- #203: the arg/op-position element routes select the MOST-SPECIFIC matching impl over
-- the module-scoped impl universe (`IE`) via the shared method-keyed selector
-- (`ieSelectRowByMethod`) and discharge THAT impl's OWN requires; a first-match scan
-- would be blind to no-requires siblings (see implDictRoutesForRow).  A
-- non-overlapping site (one match) selects the impl a first-match scan would ⇒
-- identical routes.
-- #609 (arg position): selects on the goal VECTOR [goals] and binds the subst from
-- the winner's FULL head types, as the return-position selected-row matcher does.
-- This is the SAME defect as #609 proper, one leg over:
-- selecting on `[mono]` length-mismatches a multi-param impl's `itys`, so
-- entryHeadMatches fell back to arg-0 and two siblings differing only past arg 0 both
-- matched.  They are genuinely disjoint, so coherence never rejected them and
-- entryCovers finds them incomparable ⇒ pickMostSpecificEntry took the FIRST-DECLARED,
-- and the impl whose `requires`-context was routed could differ from the impl
-- `routeKey` dispatched to — evidence for instance A attached to methods of instance
-- B (§2 "evidence is a tree"; §6 C2 coherence), order-dependently (§6 C3).
--
-- Only observable when the siblings' requires differ in COUNT.  The dict cell is a
-- TYPE tag (`@mdk_dc_0 = [1 x i64] [193460240]` — the `Int` tag, shared with
-- println's dict), and the routes are built from the subst, so two siblings whose
-- requires range over the SAME tyvar produce the SAME dict whichever is picked; the
-- interface is re-chosen at the use site by a method-specific dispatcher
-- (`@mdk_disp_bar_0_1`).  Differing COUNTS thread the wrong NUMBER of dicts, shifting
-- every later argument.  Regression:
-- test/eval_typed_fixtures/multiparam_impl_requires_arity{,_swapped}.mdk.
argImplDictRoutesForEncl : SiteCtx ->
  String ->
  ScopeId ->
  String ->
  String ->
  Mono ->
  List Mono ->
  List Route
-- The two element-dict route sites select the SAME way at the same goal; a split
-- between them is the §6 C2 break (the route word and the prerequisite routes must
-- name one row).
argImplDictRoutesForEncl sx encl useScope name _tag mono goals =
  match (ieRowHeadTriple
    (ieSelectRowByMethod
      sx
      sx.sxModule.mcCells.bodyImplEnvRef.value
      name
      goals))
    Some (headTy, implTys, reqs) =>
      match headSubstWithParams headTy implTys mono goals
        Some subst =>
          argImplReqRoutes
            sx
            encl
            useScope
            subst
            reqs
            (reqWalkStart sx.sxModule.mcGraph)
        None => []
    None => []

-- #217: [walk] carries the shared `requires` measure through the aware recursion (see
-- argImplRequiresRoutesForRow, where each goal is entered).  An entry point seeds
-- `reqWalkStart`, or `reqWalkSeed` at the goal whose selected row's `requires` these are.
argImplReqRoutes : SiteCtx ->
  String ->
  ScopeId ->
  List (String, Mono) ->
  List Require ->
  ReqWalk ->
  List Route
argImplReqRoutes sx encl useScope subst reqs walk = go reqs
  where
    go [] = []
    go ((Require { requireHead = rIface, requireArgs = rargs, requireOrigin = ro }) :: rest) =
      let iface = IfaceRef { irName = rIface, irOrigin = ro }
      argReqRoute sx iface encl useScope subst rargs walk :: go rest

-- [iface] is the requirement's resolved interface, origin included: two interfaces
-- spelled alike (`requires A.Sh a, B.Sh a`) select their impls by declaration, and a
-- bare spelling here selects whichever same-named row matches first (#3534).
argReqRoute : SiteCtx ->
  IfaceRef ->
  String ->
  ScopeId ->
  List (String, Mono) ->
  List Ty ->
  ReqWalk ->
  Route
argReqRoute sx _ _ _ _ [] _ = noteInnerRoute sx RNone
-- #1154 (F-3a): matching `(arg::_)` would drop every argument past arg 0, so a
-- multi-param `requires Ix a Char` would reach the selector as the singleton `[Int]` and
-- match every `Ix Int _` impl.  Keep the whole vector; `routeOfD` threads the tail down the
-- EKNestedTop leg.  Single-param requires bind `more == []` ⇒ unchanged.
argReqRoute sx iface encl useScope subst (arg :: more) walk =
  noteInnerRoute
    sx
    (routeOfD
      sx
      iface
      encl
      useScope
      KeepNone
      (reqTyToMono sx.sxModule subst arg)
      (map (reqTyToMono sx.sxModule subst) more)
      walk)

-- Each direct super of [iface] at the goal vector [goals], in declaration order, with
-- its argument vector — `None` when a super parameter does not resolve against the
-- goal (a shorter-than-declared vector).  One entry per declared super, always, so
-- a super's position in this list is its index in every dictionary of [iface].
export
directSuperGoals : GraphCtx ->
  IfaceRef ->
  List Mono ->
  List (IfaceRef, Option (List Mono))
directSuperGoals gctx iface goals = match superLookup gctx iface
  None => []
  Some (typarams, supers) =>
    map
      (sup => (
        superIfaceRef sup,
        if listLen goals == listLen typarams then
          mapAll (p => lookupPos p typarams goals) (superParamsOf sup)
        else
          None,
      ))
      supers

export
superParamsOf : Super -> List String
superParamsOf (Super { superParams = params, ... }) = params

determinedEntryAnswers : IfaceRef -> List Mono -> (ImplRow, List Mono) -> Bool
determinedEntryAnswers iface goals (row, committed) =
  ieRowOfIface iface row
    && listLen committed == listLen goals
    && allList (pair => cohEqMono (fst pair) (snd pair)) (zip committed goals)

-- The rows of [iface] a goal can unify with: those filed under the goal's first
-- head constructor or under none, or every row of [iface] when the goal's first
-- position is a variable.
export
goalRows : ModuleCtx -> IfaceRef -> List Mono -> List ImplRow
goalRows mctx iface args =
  let env = mctx.mcCells.bodyImplEnvRef.value
  match goalHeadCon args
    Some hk =>
      ieIfaceHeadRows env (Some hk) iface ++ ieIfaceHeadRows env None iface
    None => filterList (ieRowOfIface iface) (ieRowsAll env)

-- A goal with fewer positions than some head of its interface is the projection
-- of a wider goal onto its first positions: a per-slot goal `recordCallObligations`
-- shatters a predicate into, or the receiver position of a method occurrence.
export
goalIsProjection : List Mono -> List ImplRow -> Bool
goalIsProjection args rows =
  anyList (row => listLen (ieRowTys row) > listLen args) rows

-- The instances an undetermined goal can still reach (DICT-SEMANTICS §3): the rows
-- of [rows] whose heads unify with [args], every variable in [rigidIds] held rigid
-- and the instance's variables fresh, each with the substitution that unifies it.
-- Every head shape is unified by its structure: data, tuple, arrow, qualified and
-- variable heads alike.  A projection is unified with each head's first positions,
-- and heads that agree there reach it as one candidate.
export
goalCandidates : ModuleCtx ->
  OrdMap Unit ->
  List Mono ->
  List ImplRow ->
  List (ImplRow, List (Int, Mono))
goalCandidates mctx rigidIds args rows =
  let unifying =
    flatMap
      (row => match rowPrefixSubstRigid mctx rigidIds args row
        Some subst => [(row, subst)]
        None => [])
      rows
  if goalIsProjection args rows then
    distinctPrefixes (listLen args) unifying []
  else
    unifying

-- [row]'s first `listLen args` heads, freshened, unified with [args] in a scratch
-- substitution with every variable in [rigidIds] held rigid.
rowPrefixSubstRigid : ModuleCtx ->
  OrdMap Unit ->
  List Mono ->
  ImplRow ->
  Option (List (Int, Mono))
rowPrefixSubstRigid mctx rigidIds args row =
  map
    (scratch => !scratch)
    (headsUnifier mctx.mcGraph rigidIds args (freshRowHeads mctx row))

distinctPrefixes : Int ->
  List (ImplRow, List (Int, Mono)) ->
  List (ImplRow, List (Int, Mono)) ->
  List (ImplRow, List (Int, Mono))
distinctPrefixes _ [] kept = reverse kept
distinctPrefixes k (cand :: rest) kept =
  let prefix = take k (ieRowTys (fst cand))
  if anyList (seen => tyHeadEqV prefix (take k (ieRowTys (fst seen)))) kept then
    distinctPrefixes k rest kept
  else
    distinctPrefixes k rest (cand :: kept)

export
goalReach : List Mono -> List (ImplRow, List (Int, Mono)) -> GoalReach
goalReach _ [] = ReachNone
goalReach _ [(row, _)] = ReachOne row
goalReach args cands =
  let rows = map fst cands
  match filterList (row => stableMinimum args rows row) rows
    row :: _ => ReachOne row
    [] => ReachMany

stableMinimum : List Mono -> List ImplRow -> ImplRow -> Bool
stableMinimum args rows row =
  rowTakesGoal args row
    && allList (other => tySubsumesV (ieRowTys other) (ieRowTys row)) rows

-- A candidate does not count when its first head unifies with the goal only by
-- peeling a qualifier: the head matcher reads through a context
-- (`Eq a => Int`) or an authority qualifier to the type under it, so against a
-- goal whose first position is already `Int` such an instance is not a second
-- type the goal could have (`test/engine_fixtures/fun_head_impl_bystander.mdk`).
-- A goal whose first position is a variable binds it to the qualified head
-- without peeling anything, so there the instance counts.  An arrow-, tuple- or
-- variable-headed instance unifies by its structure and counts.
export
rowCountsFor : List Mono -> ImplRow -> Bool
rowCountsFor args row = match ieRowTys row
  headTy :: _ =>
    not (tyIsQualified (headTySpineNode headTy)) || goalFirstIsVariable args
  [] => False

goalFirstIsVariable : List Mono -> Bool
goalFirstIsVariable (a :: _) = match normalize a
  TVar _ => True
  _ => False
goalFirstIsVariable [] = False

tyIsQualified : Ty -> Bool
tyIsQualified (TyEffect _ _ _) = True
tyIsQualified (TyConstrained _ _) = True
tyIsQualified (TyQual _ _ _) = True
tyIsQualified _ = False

export
freshRowHeads : ModuleCtx -> ImplRow -> List Mono
freshRowHeads mctx row = snd (freshRowHeadsTvs mctx row)

-- Whether [types] name a row or an authority that is still a variable.
export
hasOpenIndex : List Mono -> Bool
hasOpenIndex types = isNonEmptyL (openIndexIds types)

-- The rows and authorities of [types] that are still variables.
openIndexIds : List Mono -> List Int
openIndexIds types =
  IdMap.keys (fold (acc t => effectCells t acc) IdMap.empty types)
    ++ IdMap.keys (fold (acc t => authCellsIn t acc) IdMap.empty types)

-- Whether nothing in the goal [args] is still a variable: no type, row or authority.
export
goalVectorClosed : List Mono -> Bool
goalVectorClosed args = monoVectorClosed args && not (hasOpenIndex args)

-- [row]'s heads with each of its variables fresh, and the name each fresh variable
-- stands for.
export
freshRowHeadsTvs : ModuleCtx -> ImplRow -> (List (String, Mono), List Mono)
freshRowHeadsTvs mctx row =
  let head = openMalformedHead mctx row
  match implHeadScope mctx head
    (tvs, _, heads) => (tvs, heads)

export
rowHeadMatches : List Mono -> ImplRow -> Bool
rowHeadMatches args row = isSome (matchTyMonos (ieRowTys row) args)

-- Whether the head of [row] matches [args] as they stand, their rows and authorities
-- left out.
export
rowTypesMatch : List Mono -> ImplRow -> Bool
rowTypesMatch args row = match positionBindings (ieRowTys row) args []
  Some binds =>
    allList
      ((first, again) => cohEqMono first again)
      (repeatedBindings binds [])
  None => False

-- Whether the goal [args] takes [row]'s head as it stands, which its types alone decide
-- while a row or an authority of it is open: the scope that solves that one, or the
-- instance's equations (`equateGoalIndices`), can still make it the head's.
export
rowTakesGoal : List Mono -> ImplRow -> Bool
rowTakesGoal args row =
  rowHeadMatches args row || hasOpenIndex args && rowTypesMatch args row

-- Whether [row]'s head matches [args] once the types a repeated head variable stands
-- at are made equal (`matchEqPairs`), so `Get (Box a) a` accepts `Get (Box t) Int` by
-- `t = Int`, never `Get (Box Float) Int`.  Only improvement may ask this of a goal
-- it means to answer, since only improvement commits the binding; to every other
-- reader the goal's variables are constants (`rowHeadMatches`).
export
rowHeadMatchesByBinding : ModuleCtx -> List Mono -> ImplRow -> Bool
rowHeadMatchesByBinding mctx args row =
  match positionBindings (ieRowTys row) args []
    Some binds => matchEqPairs mctx (repeatedBindings binds [])
    None => False

-- What the instance heads that unify with the goal decide (`goalReach`), with the
-- goal's variables that some binder declared (`declaredSigVarIds`) and [chosen] does
-- not name held rigid.
export
stableGoalReach : ModuleCtx -> List Int -> IfaceRef -> List Mono -> GoalReach
stableGoalReach mctx chosen iface args =
  let declared = mctx.mcCells.declaredSigVarIds.value
  let rigidIds =
    omFromNames
      (map
        intToString
        (filterList
          (i => not (containsI i chosen) && omHasKey (intToString i) declared)
          (dedupI (flatMap monoUnboundIds args))))
      omEmpty
  goalReach
    args
    (filterList
      (c => rowCountsFor args (fst c))
      (goalCandidates mctx rigidIds args (goalRows mctx iface args)))

-- does SOME impl of [iface] match the concrete dispatch monos [args]? (existence)
export
implMatchesU : ImplUniverse -> IfaceRef -> List Mono -> Bool
implMatchesU _ _ [] = False
implMatchesU univ iface (a0 :: rest) =
  bucketArgsMatch
      (univConcreteBucket univ iface (headTyconMono a0))
      (a0 :: rest)
    || bucketArgsMatch (univHeadless univ iface) (a0 :: rest)

bucketArgsMatch : List ImplRow -> List Mono -> Bool
bucketArgsMatch rows args = anyList (rowHeadMatches args) rows

-- the impl of [iface] whose `requires` we must check at a dispatch to [args] (the
-- receiver-head mono [args[0]]), with its (subst, reqs) — the impl checkNestedReqs
-- then discharges.  The concrete RECEIVER-head bucket is consulted BEFORE the iface's
-- headless bucket, so a specific impl always outranks a `impl Foo a` catch-all.
--
-- Coherence ACCEPTS a specific-vs-general overlap (`impl Foo Int` + `impl Foo a`,
-- most-specific-wins), so TWO impls can match one concrete mono.  Selecting the WRONG
-- one's requires is a soundness hole: parametric `impl Foo a` (no reqs) first + concrete
-- `impl Foo Int requires Bar Int` (no `impl Bar`) → an ACCEPT then a runtime null-dict
-- crash, because `foo (3:Int)` dispatches to the MOST-SPECIFIC `impl Foo Int`.
--
-- #326: the within-bucket winner is chosen by the SHARED min⊑ selector — the SAME
-- registry, and the SAME selector, the dispatch ROUTER stamps with (PR #319 fixed the
-- router, this makes the CHECKER agree).  That registry is `ieSelectRowByIface` over the
-- module-scoped `IE` (`bodyImplEnvRef`); checker and router select through the one
-- function, so they cannot disagree.  It returns the most-specific impl's
-- OWN requires — [] for a no-requires specific `impl Foo (List Int)` sibling declared
-- ALONGSIDE a `impl Foo (List a) requires Show a`, both in the same `List` head bucket —
-- never the general sibling's.  A concrete-then-headless first-match would rank
-- concrete-vs-headless correctly but take DECLARATION-ORDER first-match WITHIN a shared
-- head bucket, so `Foo (List Int)` could inherit `List a`'s `Show a` requirement (a false
-- reject/accept).  A non-overlapping receiver head has exactly one match, which
-- pickMostSpecificEntry returns unchanged.
-- Headless impls are in the candidate scan: `keyEntryOfRow` registers a bare-TyVar head
-- under `noneHeadTag` and the scan (`ieCandidatesForIface`/`…ForMethod`) unions it into
-- every goal-head lookup, so a HEADLESS winner can be returned directly.  That does not
-- change which impl's requires get discharged — the union goes through the same min⊑
-- selector, and concrete ⊑ headless strictly at every single-param head, so a concrete
-- match outranks the catch-all.  The `firstReqMatch (univHeadless …)` fallback is
-- therefore reached only when the candidate union has no match at all (e.g. an empty
-- arg list, the arm above).  It is retained because `ImplUniverse` and the impl
-- environment are populated from different decl sets; `findMatchingImplReqsU` below
-- reads `ImplUniverse` only.  Regression:
-- test/typecheck_error_fixtures/overlap_specific_req_wins.mdk (concrete-vs-headless) and
-- overlap_same_head_req_wins{,_swapped}.mdk (#326 within-bucket min⊑).
export
findMatchingImplReqsU : HeadUse ->
  SiteCtx ->
  ImplUniverse ->
  IfaceRef ->
  List Mono ->
  Option (List (String, Mono), List Require)
findMatchingImplReqsU use sx univ iface [] =
  firstReqMatch use sx iface (univHeadless univ iface) []
-- B-4b-ii supplies the identity here — B-4b-i's `ifaceRefBare iface.irName`
-- wrapper is DELETED, and this is the behaviour change that bite deferred.
--
-- Why this source is trustworthy, stated as a derivation rather than an assertion:
-- `iface` reaches this function from `reqObligationsFor` and `residualPredsOf`, whose
-- own `IfaceRef` is minted by `reqToObligation` off `Require.requireHead` +
-- `Require.requireOrigin` — a carrier `resolve.fillIfaceOccOrigin` stamps from the
-- DECLARING module's scope (`answer NsIface`), under the immunity rule (an occurrence
-- that already carries identity is never re-stamped).  It is NOT taken from
-- `methodEntryHere`, the bare-method-name-keyed table whose own S0s are open;
-- nothing on this path consults it.
--
-- The two legs of this function disagreed, and that is what this fixes.  The
-- HEADLESS fallback one line below has ALWAYS been identity-keyed — `univHeadless`
-- looks the bucket up through `oblIfaceKey`, i.e. `tabKeyOf NsIface ir.irOrigin
-- ir.irName`, which is `TkIdent` for an origin-bearing interface — while the CONCRETE
-- leg re-minted the query bare and asked a SPELLING question over the same population.
-- One function, two keyings, and the concrete leg is the one tried first.
--
-- MEASURED false reject this removes (hand-derived first, then run): two unrelated
-- modules each declaring `interface Same a`, each with `impl Same (Box a)` — one plain,
-- one `requires Eq a`.  A use of the PLAIN one's method at `Box Opaque` was rejected
-- with *"No impl of Eq for Opaque"*, because the spelling scan reached the OTHER
-- module's row and imposed ITS `requires`.  Swapping the two modules' names made the
-- same program compile: the answer depended on declaration order, which is the
-- signature of a spelling-keyed selection. See `test/dict_fixtures/b4bii-*`.
--
-- Absence is still A WILDCARD, and that is what keeps the flat drivers alive:
-- `sameTyConHead`'s `tyConIdsConflict` answers True only when BOTH origins are
-- identities and they differ, so a single-file `check`/lsp/repl/doc run — which stamps
-- nothing — is unaffected, term for term.  This is NOT `ifaceIdMatches`; see
-- `ieRowIfaceMatches`.
findMatchingImplReqsU use sx univ iface (a0 :: rest) =
  match concreteReqMatchByIface use sx iface (a0 :: rest)
    Some r => Some r
    None => firstReqMatch use sx iface (univHeadless univ iface) (a0 :: rest)

-- #326: the concrete-receiver-head requires match, routed through the shared min⊑
-- selector over the all-impls KeyBuckets registry (the router's `ieSelectRowByIface`
-- selects the SAME entry the SAME way).  Bind the winning
-- impl's typaram vars by matching its FULL head types against [args] (multi-param subst
-- preserved), then hand back that impl's OWN requires.  A selected entry whose full head
-- fails to match [args] yields None, so findMatchingImplReqsU falls through to the
-- headless bucket, mirroring the old scan.
-- #609: select on [args] — the FULL head-mono vector this function already matches
-- the winner's `itys` against two lines down.  Selecting on the receiver alone while
-- substituting against the whole vector was the same split #609 names: the checker
-- saw the vector, the selector saw arg 0.  With one goal for both, a selected entry
-- can no longer fail the subst for a reason the selector could have seen.
concreteReqMatchByIface : HeadUse ->
  SiteCtx ->
  IfaceRef ->
  List Mono ->
  Option (List (String, Mono), List Require)
-- Use `bodyImplEnvRef`, not the prefix key table: the latter is a topological PREFIX,
-- so an impl in a later module contributes no `requires` and the goal reads as
-- unroutable. The checker and the two element-dict route sites read this one registry;
-- repointing this function alone produces an S0.
concreteReqMatchByIface use sx iface args = do
  row <- ieSelectRowByIface
    sx
    sx.sxModule.mcCells.bodyImplEnvRef.value
    iface
    args
  match row
    ImplRow _ _ _ itys reqs _ _ => heldRowReqs use sx iface itys reqs args

-- The scope and prerequisites of the instance a walk has selected for [args].
-- The checker's walk (`JudgesHead`) holds the instance to the goal.  An
-- instance whose head writes another row than the goal is reported here, at the
-- walk's site, and answers with no prerequisites: the use is already an error,
-- and the walk does not go on to pose goals under a scope that does not exist.
-- A head the goal differs from in a qualifier is reported here too; its scope
-- exists, so the walk goes on.
-- A walk run for a residual (`ReadsHead`) reports nothing.  Its goal's rows
-- are its binder's, not yet quantified or solved, and a goal the binder ends up
-- carrying selects again at each use; so a head that differs in a row answers
-- with its prerequisites under the shape match, as selection found it.
export
heldRowReqs : HeadUse ->
  SiteCtx ->
  IfaceRef ->
  List Ty ->
  List Require ->
  List Mono ->
  Option (List (String, Mono), List Require)
heldRowReqs use sx iface tys reqs args = match headScopeAt sx.sxModule tys args
  HeadHolds subst =>
    match use
      JudgesHead => reportHeadQualifiers sx iface tys subst args
      ReadsHead => ()
    Some (subst, reqs)
  HeadShapeDiffers => None
  HeadRowsDiffer => match use
    JudgesHead =>
      reportHeadRowsDiffer sx iface tys args
      Some ([], [])
    ReadsHead => map (subst => (subst, reqs)) (matchTyMonos tys args)

-- Whether the instance selection finds for [args] writes another effect row or authority
-- than they do, so that it does not hold at them (EFFECTS-SEMANTICS §6.9).  Asked where
-- the rows and authorities of [args] are written ones, as an impl declaration's are.
export
selectedHeadDiffers : SiteCtx -> IfaceRef -> List Mono -> Bool
selectedHeadDiffers sx iface args =
  match (ieSelectRowByIface
    sx
    sx.sxModule.mcCells.bodyImplEnvRef.value
    iface
    args)
    Some row => match headScopeAt sx.sxModule (ieRowTys row) args
      HeadRowsDiffer => True
      HeadHolds subst => not (headQualifiersHold sx.sxModule row subst args)
      HeadShapeDiffers => False
    None => False

-- Whether the head of [row] is the goal [args], rows and authorities included.
export
rowHoldsAt : ModuleCtx -> List Mono -> ImplRow -> Bool
rowHoldsAt mctx args row = match headScopeAt mctx (ieRowTys row) args
  HeadHolds subst => headQualifiersHold mctx row subst args
  HeadRowsDiffer | HeadShapeDiffers => False

headQualifiersHold : ModuleCtx ->
  ImplRow ->
  List (String, Mono) ->
  List Mono ->
  Bool
headQualifiersHold mctx row subst args =
  allList qualifierDebtHolds (headQualifierDebts mctx (ieRowTys row) subst args)

firstReqMatch : HeadUse ->
  SiteCtx ->
  IfaceRef ->
  List ImplRow ->
  List Mono ->
  Option (List (String, Mono), List Require)
firstReqMatch use sx iface xs0 args = go xs0
  where
    go [] = None
    go ((ImplRow _ _ _ tys reqs _ _) :: rest) =
      match heldRowReqs use sx iface tys reqs args
        Some held => Some held
        None => go rest

-- the concrete "iface|tag" bucket (empty when the tag is None / no such impl).
-- The GOAL-side head arrives as a `HeadKey` that can carry identity; the concrete
-- bucket's key is built from it on both sides (`ieInsertRowAt` is the impl side),
-- and the tag is that key's bare NAME.  The key is a structured two-component
-- `RegKey`, so a `|` inside either half cannot forge the other, and each half
-- carries its namespace.  Both halves are keyed by SPELLING; `dispHeadTab` derives
-- why.
export
univConcreteBucket : ImplUniverse -> IfaceRef -> Option HeadKey -> List ImplRow
univConcreteBucket (ImplUniverse scope conc _) iface (Some hk) =
  scopeRows
    scope
    (mregLookupK (regKeyNTab [oblIfaceKey iface, dispHeadTab hk]) conc)
univConcreteBucket _ _ None = []

export
univHeadless : ImplUniverse -> IfaceRef -> List ImplRow
univHeadless (ImplUniverse scope _ hl) iface =
  scopeRows scope (mregLookupK (regKeyOfTab (oblIfaceKey iface)) hl)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DispatchTrace" true) (mem "SelectionNote" true) (mem "TraceSink" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "GoalPayload" true) (mem "MethodReturnRequest" true) (mem "Obligation" true) (mem "PendingDictApp" true) (mem "PendingMethodDict" true) (mem "PredicateSlot" true) (mem "SiteKind" true) (mem "PredicateSlotArgs" true) (mem "EntailKind" true) (mem "GoalReach" true) (mem "HeadScope" true) (mem "HeadUse" true) (mem "ImplUniverse" true) (mem "NumericPredicateTraceEntry" true) (mem "NumericPredicateTraceStage" true) (mem "GivenEntry" true) (mem "QualifierDebt" true) (mem "ReqStep" true) (mem "RouteWalkEntry" true) (mem "SigVars" true) (mem "SiteCtx" true) (mem "Undetermined" true) (mem "WalkMemo" true) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "ImplRow" true) (mem "KeyEntry" true) (mem "ModuleCtx" false) (mem "ReqWalk" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true) (mem "effvarId" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "anyListM" false) (mem "authCellsIn" false) (mem "cohEqMono" false) (mem "cohOverlapGo" false) (mem "containsI" false) (mem "dedupI" false) (mem "effectCells" false) (mem "effvarIdOf" false) (mem "headsUnifier" false) (mem "headTyconMono" false) (mem "headTySpineNode" false) (mem "isBareTyvarMono" false) (mem "matchEqMono" false) (mem "matchTyMono" false) (mem "matchTyMonos" false) (mem "mergeSubstPreferConcrete" false) (mem "monoHasAuthority" false) (mem "mintMarks" false) (mem "monoHasQualifier" false) (mem "monoSizes" false) (mem "monoUnboundIds" false) (mem "monoVecSameGiven" false) (mem "monoVectorClosed" false) (mem "peelQual" false) (mem "qualifierDebtHolds" false) (mem "qualifierDebtsOf" false) (mem "qualifierDebtsThrough" false) (mem "rigidSigPairs" false) (mem "rowOfMembers" false) (mem "tyHeadEqV" false) (mem "tyStrictlyMoreSpecificV" false) (mem "tySubsumesV" false) (mem "tyvarId" false) (mem "walkMonosRenamed" false) (mem "walkMonosSame" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ambiguousOverlapMsg" false) (mem "instanceQualifiersDifferMsg" false) (mem "instanceRowsDifferMsg" false) (mem "instanceHeadDiffersMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAt" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" false) (mem "authDomainTop" false) (mem "authNorm" false) (mem "authTop" false) (mem "authvarId" false) (mem "authvarLevel" false) (mem "authVars" false) (mem "isClosedLevel" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "scopeRows" false) (mem "ieCandidatesForIface" false) (mem "ieCandidatesForMethod" false) (mem "ieDefinesReqMethodAt" false) (mem "ieIfaceHeadRows" false) (mem "ieRowHeadTriple" false) (mem "ieRowIface" false) (mem "ieRowOfEntry" false) (mem "ieRowOfIface" false) (mem "ieRowsAll" false) (mem "ieRowTys" false) (mem "keyEntryIface" false) (mem "originMethodName" false) (mem "sameIfaceDecl" false) (mem "superLookup" false) (mem "builtinClassOfMethod" false) (mem "builtinIfaceRef" false) (mem "dispHeadTab" false) (mem "oblIfaceKey" false) (mem "openMalformedHead" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Clash" true))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushAmbiguityAt" false) (mem "pushTypeErrorOnceAt" false) (mem "typeErrorsArmed" false) (mem "typesHere" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodAdmissionHere" false) (mem "methodEntryHere" false) (mem "methodIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "atomsEscape" false) (mem "wantAuthority" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "reqTyToMono" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "implHeadScope" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "answersAsItStands" false) (mem "contextVectorsAt" false) (mem "givenEntryRoute" false) (mem "givenFor" false) (mem "noteAssumption" false) (mem "statedAsItStands" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyTag" false) (mem "mregLookupK" false) (mem "regKeyNTab" false) (mem "regKeyOfTab" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true) (mem "innerNone" false) (mem "innerOfRoute" false) (mem "innerOr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Require" true) (mem "Route" true) (mem "Super" true) (mem "Ty" true) (mem "isFixedIntHead" false) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "orElseOpt" false))))
(DUse false (UseGroup ("types" "runtime_ops") ((mem "arithmeticTag" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("types" "superclass") ((mem "lookupPos" false) (mem "mapAll" false) (mem "superIfaceRef" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "reverse" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "noteNumericPredicateTrace" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "NumericPredicateTraceStage") (TyFun (TyCon "ClassPredicate") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "Option") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Unit"))))))))))
(DFunDef false "noteNumericPredicateTrace" ((PVar "gctx") (PVar "stage") (PVar "predicate") (PVar "scope") (PVar "origin") (PVar "selected") (PVar "route") (PVar "prereqs")) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EIf (EFieldAccess (EVar "sink") "tsNumericPredicateEnabled") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sink") "tsNumericPredicateEntries")) (EBinOp "::" (ERecordCreate "NumericPredicateTraceEntry" ((fa "nptStage" (EVar "stage")) (fa "nptPredicate" (EVar "predicate")) (fa "nptScope" (EVar "scope")) (fa "nptOrigin" (EVar "origin")) (fa "nptSelectedInterface" (EVar "selected")) (fa "nptRoute" (EVar "route")) (fa "nptPrerequisites" (EVar "prereqs")))) (EFieldAccess (EFieldAccess (EVar "sink") "tsNumericPredicateEntries") "value"))) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "requiresNonShrinkingFuel" (TyCon "Int"))
(DFunDef false "requiresNonShrinkingFuel" () (ELit (LInt 32)))
(DTypeSig false "newWalkMemo" (TyFun (TyCon "GraphCtx") (TyCon "WalkMemo")))
(DFunDef false "newWalkMemo" ((PVar "gctx")) (ERecordCreate "WalkMemo" ((fa "wmMarks" (EApp (EVar "mintMarks") (EVar "gctx"))) (fa "wmRoutes" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "wmJudged" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "wmSolved" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "wmFollowed" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "wmStopped" (EApp (EVar "Ref") (EVar "False"))))))
(DTypeSig true "reqWalkSeed" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "ReqWalk")))))
(DFunDef false "reqWalkSeed" ((PVar "gctx") (PVar "iface") (PVar "args")) (EApp (EApp (EApp (EVar "ReqWalk") (EListLit (ETuple (EVar "iface") (EVar "args") (EApp (EVar "monoSizes") (EVar "args"))))) (EVar "requiresNonShrinkingFuel")) (EApp (EVar "newWalkMemo") (EVar "gctx"))))
(DTypeSig true "reqWalkGoals" (TyFun (TyCon "ReqWalk") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "reqWalkGoals" ((PCon "ReqWalk" (PVar "path") PWild PWild)) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "iface") (PVar "args") PWild)) (ETuple (EVar "iface") (EVar "args")))) (EVar "path")))
(DTypeSig true "reqWalkStart" (TyFun (TyCon "GraphCtx") (TyCon "ReqWalk")))
(DFunDef false "reqWalkStart" ((PVar "gctx")) (EApp (EApp (EApp (EVar "ReqWalk") (EListLit)) (EVar "requiresNonShrinkingFuel")) (EApp (EVar "newWalkMemo") (EVar "gctx"))))
(DTypeSig true "reqWalkEnter" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "ReqStep")))))
(DFunDef false "reqWalkEnter" ((PCon "ReqWalk" PWild PWild (PVar "memo")) PWild PWild) (EIf (EFieldAccess (EFieldAccess (EVar "memo") "wmStopped") "value") (EVar "ReqStopped") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "reqWalkEnter" ((PCon "ReqWalk" (PVar "path") (PVar "fuel") (PVar "memo")) (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "monoSizes") (EVar "args"))) (DoExpr (EMatch (EVar "path") (arm (PList) () (EApp (EVar "ReqOn") (EApp (EApp (EApp (EVar "ReqWalk") (EListLit (ETuple (EVar "iface") (EVar "args") (EVar "size")))) (EVar "fuel")) (EVar "memo")))) (arm (PCons (PTuple (PVar "parentIface") (PVar "parentArgs") (PVar "parentSize")) PWild) () (EIf (EApp (EApp (EVar "anyListM") (EApp (EApp (EApp (EVar "sameWalkGoal") (EVar "iface")) (EVar "args")) (EVar "size"))) (EVar "path")) (EApp (EApp (EApp (EApp (EVar "ReqCycle") (EVar "parentIface")) (EVar "parentArgs")) (EVar "iface")) (EVar "args")) (EIf (EBinOp "<" (EVar "size") (EVar "parentSize")) (EApp (EVar "ReqOn") (EApp (EApp (EApp (EVar "ReqWalk") (EBinOp "::" (ETuple (EVar "iface") (EVar "args") (EVar "size")) (EVar "path"))) (EVar "fuel")) (EVar "memo"))) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmStopped")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "ReqDeep") (EVar "iface")) (EVar "args")))) (EApp (EVar "ReqOn") (EApp (EApp (EApp (EVar "ReqWalk") (EBinOp "::" (ETuple (EVar "iface") (EVar "args") (EVar "size")) (EVar "path"))) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "memo")))))))))))
(DTypeSig true "enteredGoalKey" (TyFun (TyCon "ReqWalk") (TyCon "String")))
(DFunDef false "enteredGoalKey" ((PCon "ReqWalk" (PCons (PTuple (PVar "iface") PWild (PVar "size")) PWild) (PVar "fuel") PWild)) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "iface") "irName")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fuel")))) (ELit (LString ""))))))
(DFunDef false "enteredGoalKey" ((PCon "ReqWalk" (PList) (PVar "fuel") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "#")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fuel")))) (ELit (LString ""))))
(DTypeSig true "reqWalkMemo" (TyFun (TyCon "ReqWalk") (TyCon "WalkMemo")))
(DFunDef false "reqWalkMemo" ((PCon "ReqWalk" PWild PWild (PVar "memo"))) (EVar "memo"))
(DTypeSig false "routeWalkMemoized" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyFun (TyCon "ReqWalk") (TyFun (TyFun (TyCon "SiteCtx") (TyApp (TyCon "List") (TyCon "Route"))) (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "routeWalkMemoized" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "goals") (PVar "row") (PVar "walk")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routesMemoized") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "goals")) (EApp (EVar "Some") (EVar "row"))) (EApp (EVar "enteredGoalKey") (EVar "walk"))) (EApp (EVar "reqWalkMemo") (EVar "walk"))))
(DTypeSig false "routesMemoized" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyCon "WalkMemo") (TyFun (TyFun (TyCon "SiteCtx") (TyApp (TyCon "List") (TyCon "Route"))) (TyApp (TyCon "List") (TyCon "Route"))))))))))))
(DFunDef false "routesMemoized" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "iface") (PVar "goals") (PVar "row") (PVar "key") (PVar "memo") (PVar "follow")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmRoutes") "value")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeWalkRecorded") (EVar "sx")) (EVar "memo")) (EVar "iface")) (EVar "goals")) (EVar "row")) (EVar "encl")) (EVar "useScope")) (EVar "entries")) (arm (PCon "Some" (PVar "entry")) () (EBlock (DoExpr (EApp (EApp (EVar "noteInner") (EVar "sx")) (EFieldAccess (EVar "entry") "rweInner"))) (DoExpr (EFieldAccess (EVar "entry") "rweRoutes")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EVar "innerNone"))) (DoLet false false (PVar "routes") (EApp (EVar "follow") (ERecordUpdate (EVar "sx") ((fa "sxInner" (EApp (EVar "Some") (EVar "acc"))))))) (DoLet false false (PVar "inner") (EFieldAccess (EVar "acc") "value")) (DoExpr (EApp (EApp (EVar "noteInner") (EVar "sx")) (EVar "inner"))) (DoLet false false (PVar "entry") (ERecordCreate "RouteWalkEntry" ((fa "rweIface" (EVar "iface")) (fa "rweGoals" (EVar "goals")) (fa "rweRow" (EVar "row")) (fa "rweEncl" (EVar "encl")) (fa "rweScope" (EVar "useScope")) (fa "rweRoutes" (EVar "routes")) (fa "rweInner" (EVar "inner"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmRoutes")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmRoutes") "value"))))) (EFieldAccess (EFieldAccess (EVar "memo") "wmRoutes") "value")))) (DoExpr (EVar "routes"))))))))
(DTypeSig false "routeWalkRecorded" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "WalkMemo") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "RouteWalkEntry")) (TyApp (TyCon "Option") (TyCon "RouteWalkEntry")))))))))))
(DFunDef false "routeWalkRecorded" ((PVar "sx") (PVar "memo") (PVar "iface") (PVar "goals") (PVar "row") (PVar "encl") (PVar "useScope") (PVar "xs0")) (ELetGroup ((lgb "sameGoals" (clause ((PVar "recorded")) (EBinOp "||" (EApp (EApp (EVar "monoVecSameGiven") (EVar "recorded")) (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "walkMonosRenamed") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EFieldAccess (EVar "memo") "wmMarks")) (EVar "goals")) (EVar "recorded"))))) (lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "entry") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "entry") "rweEncl") (EVar "encl")) (EBinOp "==" (EFieldAccess (EVar "entry") "rweScope") (EVar "useScope"))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "entry") "rweIface")) (EVar "iface"))) (EApp (EVar "sameGoals") (EFieldAccess (EVar "entry") "rweGoals"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "rowRouteKey")) (EFieldAccess (EVar "entry") "rweRow")) (EApp (EApp (EVar "map") (EVar "rowRouteKey")) (EVar "row")))) (EApp (EVar "Some") (EVar "entry")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "noteInner" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Inner") (TyCon "Unit"))))
(DFunDef false "noteInner" ((PVar "sx") (PVar "inner")) (EMatch (EFieldAccess (EVar "sx") "sxInner") (arm (PCon "Some" (PVar "acc")) () (EApp (EApp (EVar "$setRef") (EVar "acc")) (EApp (EApp (EVar "innerOr") (EFieldAccess (EVar "acc") "value")) (EVar "inner")))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "noteInnerRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "noteInnerRoute" ((PVar "sx") (PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "noteInner") (EVar "sx")) (EApp (EVar "innerOfRoute") (EVar "r")))) (DoExpr (EVar "r"))))
(DTypeSig false "sameWalkGoal" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Int")) (TyCon "Bool"))))))
(DFunDef false "sameWalkGoal" ((PVar "iface") (PVar "args") (PVar "size") (PTuple (PVar "otherIface") (PVar "otherArgs") (PVar "otherSize"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "otherSize") (EVar "size")) (EApp (EApp (EVar "sameIfaceDecl") (EVar "otherIface")) (EVar "iface"))) (EApp (EApp (EVar "monoVecSameGiven") (EVar "otherArgs")) (EVar "args"))))
(DTypeSig false "ifaceParamMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "ifaceParamMonos" ((PVar "mctx") (PVar "name") (PVar "fullMono")) (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EListLit)))
(DTypeSig true "occurrenceParamMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "occurrenceParamMonos" ((PVar "mctx") (PVar "name") (PVar "fullMono") (PVar "omitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "typarams") (PVar "mty") PWild) () (EApp (EApp (EVar "map") (ELam ((PVar "subst")) (EApp (EApp (EVar "map") (EApp (EVar "paramMonoOf") (EBinOp "++" (EVar "subst") (EVar "omitted")))) (EVar "typarams")))) (EApp (EApp (EVar "matchTyMono") (EVar "mty")) (EVar "fullMono"))))))))
(DTypeSig true "occurrenceVector" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "occurrenceVector" ((PVar "mctx") (PVar "name") (PVar "m") (PVar "fullMono") (PVar "omitted")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "name"))) (EListLit (EVar "m")) (EIf (EVar "otherwise") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EVar "omitted"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "paramMonoOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "String") (TyCon "Mono"))))
(DFunDef false "paramMonoOf" ((PVar "subst") (PVar "tp")) (EApp (EApp (EVar "optionOr") (EApp (EVar "TRigid") (EVar "tp"))) (EApp (EApp (EVar "lookupAssoc") (EVar "tp")) (EVar "subst"))))
(DTypeSig false "occurrenceGoalOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "ClassPredicate")))))))
(DFunDef false "occurrenceGoalOf" ((PVar "mctx") (PVar "name") (PVar "fullMono") (PVar "omitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "iface")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EVar "omitted"))) (ELam ((PVar "args")) (EApp (EVar "Some") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EVar "iface")) (fa "predicateArguments" (EVar "args"))))))))))
(DTypeSig false "binopPrimitiveHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "binopPrimitiveHead" ((PVar "h")) (EApp (EApp (EVar "contains") (EVar "h")) (EListLit (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "String")) (ELit (LString "Bool")) (ELit (LString "Char")))))
(DTypeSig false "binopBuiltinHead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "binopBuiltinHead" ((PLit (LString "append")) (PVar "tag")) (EBinOp "||" (EApp (EVar "binopPrimitiveHead") (EVar "tag")) (EBinOp "==" (EVar "tag") (ELit (LString "List")))))
(DFunDef false "binopBuiltinHead" ((PVar "method") (PVar "tag")) (EBinOp "||" (EApp (EVar "binopPrimitiveHead") (EVar "tag")) (EBinOp "&&" (EApp (EVar "isFixedIntHead") (EVar "tag")) (EApp (EVar "isCompareMethod") (EVar "method")))))
(DTypeSig false "isBuiltinHead" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isBuiltinHead" ((PVar "isBinop") (PVar "method") (PVar "tag")) (EIf (EVar "isBinop") (EApp (EApp (EVar "binopBuiltinHead") (EVar "method")) (EVar "tag")) (EApp (EVar "binopPrimitiveHead") (EVar "tag"))))
(DTypeSig true "builtinOperandHead" (TyFun (TyCon "Bool") (TyFun (TyCon "SiteKind") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "builtinOperandHead" ((PVar "isBinop") (PVar "site") (PVar "method") (PVar "m")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "map") (EVar "headKeyTag")) (EApp (EVar "headTyconMono") (EVar "m")))) (ELam ((PVar "head")) (ELet false (PVar "builtin") (EMatch (EVar "site") (arm (PCon "SKPredicateOp" PWild) () (EApp (EVar "isSome") (EApp (EApp (EVar "predicateScalarRoute") (EVar "method")) (EVar "m")))) (arm PWild () (EApp (EApp (EApp (EVar "isBuiltinHead") (EVar "isBinop")) (EVar "method")) (EVar "head")))) (EIf (EVar "builtin") (EApp (EVar "Some") (EVar "head")) (EVar "None"))))))
(DTypeSig false "stampOpRouteVal" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "Route")))))))))
(DFunDef false "stampOpRouteVal" ((PVar "sx") (PVar "isBinop") (PVar "encl") (PVar "useScope") (PVar "method") (PVar "operandMono") (PVar "tag")) (EBlock (DoLet false false (PVar "isBuiltin") (EApp (EApp (EApp (EVar "isBuiltinHead") (EVar "isBinop")) (EVar "method")) (EVar "tag"))) (DoExpr (EIf (EVar "isBuiltin") (EIf (EBinOp "&&" (EVar "isBinop") (EApp (EVar "isCompareMethod") (EVar "method"))) (EApp (EVar "RScalar") (EIf (EApp (EVar "isTaggedFixedHead") (EVar "tag")) (ELit (LString "Int")) (EVar "tag"))) (EVar "RNone")) (EBlock (DoLet false false (PTuple (PVar "siteKey") (PVar "selected")) (EApp (EApp (EApp (EVar "keyForSite") (EVar "sx")) (EVar "method")) (EListLit (EVar "operandMono")))) (DoLet false false (PVar "dictMethod") (EIf (EVar "isBinop") (EIf (EApp (EApp (EApp (EVar "ieDefinesReqMethodAt") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "method")) (EApp (EVar "headTyconMono") (EVar "operandMono"))) (EVar "method") (EApp (EVar "innerDefaultMethod") (EVar "method"))) (EVar "method"))) (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplDictRoutesForEncl") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "dictMethod")) (EVar "tag")) (EVar "operandMono")) (EListLit (EVar "operandMono")))) (DoExpr (EMatch (EVar "siteKey") (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "reqs")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "method")) (EVar "selected")) (EVar "encl")) (EVar "useScope")) (EListLit (EVar "operandMono"))))) (arm (PCon "None") () (EVar "RNone")))))))))
(DTypeSig false "stampPredicateOpRouteVal" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "ClassPredicate") (TyCon "Route"))))))))
(DFunDef false "stampPredicateOpRouteVal" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "method") (PVar "operandMono") (PVar "predicate")) (EMatch (EApp (EApp (EVar "predicateScalarRoute") (EVar "method")) (EVar "operandMono")) (arm (PCon "Some" (PVar "route")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTArithmetic")) (EVar "predicate")) (EVar "useScope")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "None")) (EApp (EVar "Some") (EVar "route"))) (EListLit))) (DoExpr (EVar "route")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoLet false false (PVar "goals") (EFieldAccess (EVar "predicate") "predicateArguments")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EFieldAccess (EVar "predicate") "predicateInterface")) (EVar "goals")) (arm (PCon "Some" (PAs "row" (PCon "ImplRow" PWild PWild (PVar "selectedIface") PWild PWild PWild PWild))) () (EBlock (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EVar "implDictRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))) (DoLet false false (PVar "key") (EApp (EVar "rowRouteKey") (EVar "row"))) (DoLet false false (PVar "route") (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "reqs")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "method")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTArithmetic")) (EVar "predicate")) (EVar "useScope")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EVar "Some") (EVar "selectedIface"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EListLit)) (EListLit)))) (EVar "reqs"))) (DoExpr (EVar "route")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "route") (EVar "RNone")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTArithmetic")) (EVar "predicate")) (EVar "useScope")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "None")) (EApp (EVar "Some") (EVar "route"))) (EListLit))) (DoExpr (EVar "route"))))))))))
(DTypeSig false "predicateScalarRoute" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "predicateScalarRoute" ((PVar "method") (PVar "operandMono")) (EMatch (EApp (EVar "arithmeticTag") (EVar "operandMono")) (arm (PCon "Some" (PLit (LString "Int"))) () (EApp (EVar "Some") (EApp (EVar "RScalar") (ELit (LString "Int"))))) (arm (PCon "Some" (PLit (LString "Float"))) () (EApp (EVar "Some") (EApp (EVar "RScalar") (ELit (LString "Float"))))) (arm (PCon "Some" (PVar "scalar")) () (EIf (EBinOp "==" (EVar "method") (ELit (LString "negate"))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "RScalar") (EVar "scalar"))))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "innerDefaultMethod" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "innerDefaultMethod" ((PVar "m")) (EIf (EApp (EApp (EVar "contains") (EVar "m")) (EListLit (ELit (LString "lt")) (ELit (LString "gt")) (ELit (LString "lte")) (ELit (LString "gte")) (ELit (LString "min")) (ELit (LString "max")))) (ELit (LString "compare")) (EVar "m")))
(DTypeSig false "isCompareMethod" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCompareMethod" ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EListLit (ELit (LString "eq")) (ELit (LString "lt")) (ELit (LString "gt")) (ELit (LString "lte")) (ELit (LString "gte")))))
(DTypeSig false "keyForSite" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))))
(DFunDef false "keyForSite" ((PVar "sx") (PVar "name") (PVar "goals")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoLet false false (PVar "selected") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByMethod") (EVar "sx")) (EVar "env")) (EVar "name")) (EVar "goals"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "rowRouteKey")) (EVar "selected")) (EVar "selected")))))
(DTypeSig true "rowRouteKey" (TyFun (TyCon "ImplRow") (TyCon "String")))
(DFunDef false "rowRouteKey" ((PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") PWild PWild PWild)) (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")) (EVar "tys")) (EVar "None")))
(DTypeSig true "goalHeadCon" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "goalHeadCon" ((PCons (PVar "g") PWild)) (EApp (EVar "headTyconMono") (EVar "g")))
(DFunDef false "goalHeadCon" ((PList)) (EVar "None"))
(DTypeSig false "pickMostSpecificEntry" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyApp (TyCon "Option") (TyCon "KeyEntry"))))))))
(DFunDef false "pickMostSpecificEntry" ((PVar "sx") (PVar "env") (PVar "iface") (PVar "goals") (PVar "entries")) (EBlock (DoLet false false (PVar "best") (EApp (EApp (EVar "findMostSpecificEntry") (EVar "entries")) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteSelection") (EVar "sx")) (EVar "env")) (EVar "iface")) (EVar "goals")) (EVar "entries")) (EVar "best"))) (DoExpr (EMatch (ETuple (EVar "best") (EVar "entries")) (arm (POr (PTuple (PCon "Some" PWild) PWild) (PTuple (PCon "None") (PList))) () (EVar "best")) (arm (PTuple (PCon "None") (PCons (PVar "e") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportAmbiguousOverlap") (EVar "sx")) (EVar "goals")) (EVar "entries"))) (DoExpr (EApp (EVar "Some") (EVar "e")))))))))
(DTypeSig false "noteSelection" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyFun (TyApp (TyCon "Option") (TyCon "KeyEntry")) (TyCon "Unit"))))))))
(DFunDef false "noteSelection" ((PVar "sx") (PVar "env") (PVar "iface") (PVar "goals") (PVar "entries") (PVar "best")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph") "trace") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "sink")) () (EMatch (ETuple (EFieldAccess (EVar "sink") "tsDispatch") (EVar "iface")) (arm (PTuple (PCon "Some" (PVar "trace")) (PCon "Some" (PVar "named"))) () (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "notes") (EFieldAccess (EFieldAccess (EVar "trace") "dtSelections") "value")) (DoLet false false (PVar "note") (ERecordCreate "SelectionNote" ((fa "snIface" (EVar "named")) (fa "snArgs" (EVar "goals")) (fa "snCandidates" (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EApp (EApp (EVar "ieRowOfEntry") (EVar "env")) (EApp (EVar "Some") (EVar "entry"))))) (EVar "entries"))) (fa "snChosen" (EApp (EApp (EVar "ieRowOfEntry") (EVar "env")) (EVar "best")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "trace") "dtSelections")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EBinOp "::" (EVar "note") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "notes"))))) (EVar "notes")))))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "reportAmbiguousOverlap" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyCon "Unit")))))
(DFunDef false "reportAmbiguousOverlap" ((PVar "sx") (PVar "goals") (PVar "cands")) (EMatch (EApp (EVar "candsOneIface") (EVar "cands")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "iface")) () (EApp (EApp (EApp (EApp (EVar "reportOverlapForIface") (EVar "sx")) (EVar "iface")) (EVar "goals")) (EVar "cands")))))
(DTypeSig false "reportOverlapForIface" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyCon "Unit"))))))
(DFunDef false "reportOverlapForIface" ((PVar "sx") (PVar "iface") (PVar "goals") (PVar "cands")) (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "Some") (EApp (EApp (EVar "AmbiguousGoal") (EVar "iface")) (EVar "goals")))) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "ambiguousOverlapMsg") (EVar "iface")) (EApp (EApp (EVar "typesHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals"))) (EVar "cands"))))
(DTypeSig true "goalsClosed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalsClosed" ((PVar "mctx") (PVar "goals")) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "goals"))))
(DTypeSig false "candsOneIface" (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "candsOneIface" ((PList)) (EVar "None"))
(DFunDef false "candsOneIface" ((PCons (PCon "KeyEntry" PWild PWild PWild PWild (PVar "ifn") PWild PWild PWild) (PVar "rest"))) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "keyEntryIface") (EVar "e")) (EVar "ifn")))) (EVar "rest")) (EApp (EVar "Some") (EVar "ifn")) (EVar "None")))
(DTypeSig false "findMostSpecificEntry" (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyApp (TyCon "Option") (TyCon "KeyEntry")))))
(DFunDef false "findMostSpecificEntry" ((PList) PWild) (EVar "None"))
(DFunDef false "findMostSpecificEntry" ((PCons (PVar "c") (PVar "cs")) (PVar "all")) (EIf (EApp (EApp (EVar "entryCoversAllOthers") (EVar "c")) (EVar "all")) (EApp (EVar "Some") (EVar "c")) (EIf (EVar "otherwise") (EApp (EApp (EVar "findMostSpecificEntry") (EVar "cs")) (EVar "all")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "entryCoversAllOthers" (TyFun (TyCon "KeyEntry") (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyCon "Bool"))))
(DFunDef false "entryCoversAllOthers" ((PVar "cand") (PVar "all")) (EApp (EApp (EVar "allList") (EApp (EVar "entryCovers") (EVar "cand"))) (EVar "all")))
(DTypeSig false "entryCovers" (TyFun (TyCon "KeyEntry") (TyFun (TyCon "KeyEntry") (TyCon "Bool"))))
(DFunDef false "entryCovers" ((PCon "KeyEntry" PWild PWild PWild PWild PWild (PVar "candTys") PWild PWild) (PCon "KeyEntry" PWild PWild PWild PWild PWild (PVar "otherTys") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "tyHeadEqV") (EVar "candTys")) (EVar "otherTys")) (EApp (EApp (EVar "tyStrictlyMoreSpecificV") (EVar "candTys")) (EVar "otherTys"))))
(DTypeSig true "ieSelectRowByIface" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))))
(DFunDef false "ieSelectRowByIface" ((PVar "sx") (PVar "env") (PVar "iface") (PVar "goals")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectableHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals"))) (ELam ((PVar "head")) (EApp (EApp (EVar "ieRowOfEntry") (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "pickMostSpecificEntry") (EVar "sx")) (EVar "env")) (EApp (EVar "Some") (EVar "iface"))) (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "ieCandidatesForIface") (EVar "env")) (EVar "head")) (EVar "iface")) (EVar "goals")))))))
(DTypeSig true "selectableHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "HeadKey"))))))
(DFunDef false "selectableHead" ((PVar "mctx") (PVar "goals")) (EMatch (EApp (EVar "goalHeadCon") (EVar "goals")) (arm (PCon "Some" (PVar "hk")) () (EApp (EVar "Some") (EApp (EVar "Some") (EVar "hk")))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EVar "goals"))) (EApp (EApp (EVar "allVarsQuantified") (EVar "mctx")) (EVar "goals"))))) (EApp (EVar "Some") (EVar "None"))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "allVarsQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "allVarsQuantified" ((PVar "mctx") (PVar "goals")) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value"))))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "goals"))))
(DTypeSig false "ieSelectRowByMethod" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))))
(DFunDef false "ieSelectRowByMethod" ((PVar "sx") (PVar "env") (PVar "name") (PVar "goals")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectableHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals"))) (ELam ((PVar "head")) (ELet false (PVar "admitted") (EApp (EApp (EVar "methodAdmissionHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EApp (EApp (EVar "ieRowOfEntry") (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "pickMostSpecificEntry") (EVar "sx")) (EVar "env")) (EApp (EVar "admittedAlone") (EVar "admitted"))) (EVar "goals")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ieCandidatesForMethod") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "env")) (EVar "head")) (EApp (EApp (EVar "originMethodName") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name"))) (EVar "admitted")) (EVar "goals"))))))))
(DTypeSig false "admittedAlone" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyApp (TyCon "Option") (TyCon "IfaceRef"))))
(DFunDef false "admittedAlone" ((PCon "Some" (PList (PVar "iface")))) (EApp (EVar "Some") (EVar "iface")))
(DFunDef false "admittedAlone" (PWild) (EVar "None"))
(DTypeSig true "selectedRowReqMatch" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require"))))))))
(DFunDef false "selectedRowReqMatch" ((PVar "mctx") (PVar "goals") (PCon "ImplRow" PWild PWild PWild (PVar "itys") (PVar "reqs") PWild PWild)) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EVar "mctx")) (EVar "itys")) (EVar "goals")) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EVar "Some") (ETuple (EVar "subst") (EVar "reqs")))) (arm (POr (PCon "HeadShapeDiffers") (PCon "HeadRowsDiffer")) () (EVar "None"))))
(DTypeSig true "openRowReqMatch" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require"))))))))
(DFunDef false "openRowReqMatch" ((PVar "mctx") (PVar "goals") (PAs "row" (PCon "ImplRow" PWild PWild PWild (PVar "itys") (PVar "reqs") PWild PWild))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "rowTakesGoal") (EVar "goals")) (EVar "row"))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple PWild (PVar "headSig") (PVar "heads")) (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "itys"))) (DoLet false false (PVar "headIds") (EApp (EApp (EVar "map") (EVar "effvarIdOf")) (EFieldAccess (EVar "headSig") "svRows"))) (DoLet false false PWild (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "head") (PVar "goal"))) (EApp (EApp (EApp (EApp (EVar "rowsAgree") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "headIds")) (EVar "head")) (EVar "goal")))) (EApp (EApp (EVar "zip") (EVar "heads")) (EVar "goals")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "binds")) (ETuple (EBinOp "++" (EApp (EVar "headRowBindings") (EVar "headSig")) (EVar "binds")) (EVar "reqs")))) (EApp (EApp (EApp (EVar "positionBindings") (EVar "itys")) (EVar "goals")) (EListLit))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "headScopeAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "HeadScope")))))
(DFunDef false "headScopeAt" ((PVar "mctx") (PVar "tys") (PVar "goals")) (EMatch (EApp (EApp (EVar "matchTyMonos") (EVar "tys")) (EVar "goals")) (arm (PCon "None") () (EVar "HeadShapeDiffers")) (arm (PCon "Some" (PVar "subst")) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "tyWritesRow")) (EVar "tys"))) (EApp (EVar "HeadHolds") (EVar "subst")) (EMatch (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "tys")) (arm (PTuple PWild (PVar "headSig") (PVar "heads")) () (EBlock (DoLet false false (PVar "headIds") (EApp (EApp (EVar "map") (EVar "effvarIdOf")) (EFieldAccess (EVar "headSig") "svRows"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EApp (EApp (EApp (EVar "rowsAgree") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "headIds")) (EApp (EVar "fst") (EVar "p"))) (EApp (EVar "snd") (EVar "p"))))) (EApp (EApp (EVar "zip") (EVar "heads")) (EVar "goals"))) (EApp (EVar "HeadHolds") (EBinOp "++" (EApp (EVar "headRowBindings") (EVar "headSig")) (EVar "subst"))) (EVar "HeadRowsDiffer"))))))))))
(DTypeSig false "headRowBindings" (TyFun (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))
(DFunDef false "headRowBindings" ((PVar "headSig")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "fst") (EVar "r")) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "r")))))))) (EFieldAccess (EVar "headSig") "svRows")))
(DTypeSig false "tyWritesRow" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "tyWritesRow" ((PCon "TyFun" PWild PWild)) (EVar "True"))
(DFunDef false "tyWritesRow" ((PCon "TyEffect" PWild PWild PWild)) (EVar "True"))
(DFunDef false "tyWritesRow" ((PCon "TyRow" PWild PWild PWild)) (EVar "True"))
(DFunDef false "tyWritesRow" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "tyWritesRow") (EVar "a")) (EApp (EVar "tyWritesRow") (EVar "b"))))
(DFunDef false "tyWritesRow" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EVar "tyWritesRow")) (EVar "ts")))
(DFunDef false "tyWritesRow" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "tyWritesRow") (EVar "t")))
(DFunDef false "tyWritesRow" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyWritesRow") (EVar "t")))
(DFunDef false "tyWritesRow" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyWritesRow") (EVar "t")))
(DFunDef false "tyWritesRow" ((PCon "TyVar" PWild)) (EVar "False"))
(DFunDef false "tyWritesRow" ((PRec "TyCon" ((rf "tyConName" PWild)) false)) (EVar "False"))
(DFunDef false "tyWritesRow" ((PCon "TyAuth" PWild PWild)) (EVar "False"))
(DTypeSig false "rowsAgree" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))))
(DFunDef false "rowsAgree" ((PVar "gctx") (PVar "headIds") (PVar "head0") (PVar "goal0")) (ELetGroup ((lgb "go" (clause ((PVar "head") (PVar "goal")) (EMatch (EApp (EVar "peelQual") (EVar "head")) (arm (PCon "TApp" (PVar "h1") (PVar "h2")) () (EMatch (EApp (EVar "peelQual") (EVar "goal")) (arm (PCon "TApp" (PVar "g1") (PVar "g2")) () (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "h1")) (EVar "g1")) (EApp (EApp (EVar "go") (EVar "h2")) (EVar "g2")))) (arm PWild () (EVar "True")))) (arm (PCon "TFun" (PVar "h1") (PVar "hr") (PVar "h2")) () (EMatch (EApp (EVar "peelQual") (EVar "goal")) (arm (PCon "TFun" (PVar "g1") (PVar "gr") (PVar "g2")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "h1")) (EVar "g1")) (EApp (EApp (EApp (EApp (EVar "headRowTakes") (EVar "gctx")) (EVar "headIds")) (EVar "hr")) (EVar "gr"))) (EApp (EApp (EVar "go") (EVar "h2")) (EVar "g2")))) (arm PWild () (EVar "True")))) (arm (PCon "TEff" (PVar "hr")) () (EMatch (EApp (EVar "peelQual") (EVar "goal")) (arm (PCon "TEff" (PVar "gr")) () (EApp (EApp (EApp (EApp (EVar "headRowTakes") (EVar "gctx")) (EVar "headIds")) (EVar "hr")) (EVar "gr"))) (arm PWild () (EVar "True")))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild) (PCon "TQual" PWild PWild)) () (EVar "True")))))) (EApp (EApp (EVar "go") (EVar "head0")) (EVar "goal0"))))
(DTypeSig false "headRowTakes" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))))
(DFunDef false "headRowTakes" ((PVar "gctx") (PVar "headIds") (PVar "headRow") (PVar "goalRow")) (EBlock (DoLet false false (PTuple (PVar "hAtoms") (PVar "hTails")) (EApp (EVar "rowFlat") (EVar "headRow"))) (DoLet false false (PTuple (PVar "gAtoms") (PVar "gTails")) (EApp (EVar "rowFlat") (EVar "goalRow"))) (DoExpr (EMatch (EVar "hTails") (arm (PList (PVar "cell")) ((GBool (EApp (EApp (EVar "containsI") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "headIds")))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "hAtoms")) (EVar "gAtoms"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "ELink") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EApp (EApp (EVar "rowOfMembers") (EVar "gctx")) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "gAtoms")) (EVar "hAtoms"))) (EVar "gTails"))))) (DoExpr (EVar "True"))) (EVar "False"))) (arm PWild () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "t")) (EApp (EApp (EVar "containsI") (EApp (EVar "effvarId") (EVar "t"))) (EVar "headIds")))) (EVar "hTails"))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "hAtoms")) (EVar "gAtoms")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "gAtoms")) (EVar "hAtoms")))) (EBinOp "==" (EApp (EVar "listLen") (EVar "hTails")) (EApp (EVar "listLen") (EVar "gTails")))) (EApp (EApp (EVar "allList") (ELam ((PVar "t")) (EApp (EApp (EVar "anyList") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "effvarId") (EVar "t")) (EApp (EVar "effvarId") (EVar "u"))))) (EVar "gTails")))) (EVar "hTails"))))))))
(DTypeSig true "reportHeadRowsDiffer" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "reportHeadRowsDiffer" ((PVar "sx") (PVar "iface") (PVar "tys") (PVar "goals")) (EMatch (EApp (EApp (EVar "implHeadScope") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys")) (arm (PTuple PWild PWild (PVar "heads")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TEffectLeak")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "instanceRowsDifferMsg") (EFieldAccess (EVar "iface") "irName")) (EVar "heads")) (EVar "goals"))))))
(DTypeSig true "reportHeadDiffers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "reportHeadDiffers" ((PVar "sx") (PVar "iface") (PVar "tys") (PVar "goals")) (EMatch (EApp (EApp (EVar "implHeadScope") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys")) (arm (PTuple PWild PWild (PVar "heads")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TEffectLeak")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "instanceHeadDiffersMsg") (EFieldAccess (EVar "iface") "irName")) (EVar "heads")) (EVar "goals"))))))
(DTypeSig false "headQualifierDebts" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "QualifierDebt")))))))
(DFunDef false "headQualifierDebts" ((PVar "mctx") (PVar "tys") (PVar "subst") (PVar "goals")) (EIf (EApp (EApp (EVar "anyList") (EVar "monoHasQualifier")) (EVar "goals")) (EApp (EApp (EVar "qualifierDebtsOf") (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqTyToMono") (EVar "mctx")) (EVar "subst"))) (EVar "tys"))) (EVar "goals")) (EListLit)))
(DTypeSig true "reportHeadQualifiers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "reportHeadQualifiers" ((PVar "sx") (PVar "iface") (PVar "tys") (PVar "subst") (PVar "goals")) (EBlock (DoLet false false (PVar "debts") (EApp (EApp (EApp (EApp (EVar "headQualifierDebts") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys")) (EVar "subst")) (EVar "goals"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (EVar "qualifierDebtHolds")) (EVar "debts"))) (EBlock (DoLet false false (PTuple PWild PWild (PVar "heads")) (EApp (EApp (EVar "implHeadScope") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TAuthority")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "instanceQualifiersDifferMsg") (EFieldAccess (EVar "iface") "irName")) (EVar "heads")) (EVar "goals"))))) (ELit LUnit)))))
(DTypeSig true "settleGoalQualifiers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "settleGoalQualifiers" ((PVar "sx") (PVar "scope") (PVar "iface") (PVar "goals")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settleQualifiersWithin") (EVar "sx")) (EVar "scope")) (EApp (EVar "noGoalsMet") (ELit LUnit))) (EVar "selectionDepth")) (EVar "iface")) (EVar "goals")))
(DTypeSig false "settleQualifiersWithin" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "GoalsMet") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "settleQualifiersWithin" ((PVar "sx") (PVar "scope") (PVar "met") (PVar "depth") (PVar "iface") (PVar "goals")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "monoHasAuthority")) (EVar "goals")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "firstMeeting") (EVar "met")) (EVar "depth")) (EVar "iface")) (EVar "goals")))) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "contextVectorsAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")) (EVar "scope")) (arm (PList) () (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "settleRowQualifiers") (EVar "sx")) (EVar "scope")) (EVar "met")) (EVar "depth")) (EVar "goals"))) (EVar "rows"))) (arm PWild ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "statedAsItStands") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")) (EVar "scope"))) (EApp (EApp (EVar "anyList") (EApp (EVar "rowTypesMatch") (EVar "goals"))) (EVar "rows"))))) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "settleRowQualifiers") (EVar "sx")) (EVar "scope")) (EVar "met")) (EVar "depth")) (EVar "goals"))) (EVar "rows"))) (arm (PList (PVar "given")) () (EApp (EApp (EVar "wantQualifierDebts") (EVar "sx")) (EApp (EApp (EVar "qualifierDebtsOf") (EVar "given")) (EVar "goals")))) (arm PWild () (ELit LUnit))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "settleRowQualifiers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "GoalsMet") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))))
(DFunDef false "settleRowQualifiers" ((PVar "sx") (PVar "scope") (PVar "met") (PVar "depth") (PVar "goals") (PVar "row")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PVar "heads") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EVar "goals")) (EVar "heads")) (arm (PCon "Some" (PVar "unifier")) () (EBlock (DoExpr (EApp (EApp (EVar "wantQualifierDebts") (EVar "sx")) (EApp (EApp (EApp (EVar "qualifierDebtsThrough") (EVar "unifier")) (EVar "heads")) (EVar "goals")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "iface") (PVar "vec"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settleQualifiersWithin") (EVar "sx")) (EVar "scope")) (EVar "met")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "iface")) (EVar "vec")))) (EApp (EApp (EApp (EVar "rowFollowUps") (EVar "sx")) (EVar "row")) (EVar "goals")))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "undecidedGoals" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "undecidedGoals" ((PVar "sx") (PVar "scope") (PVar "iface0") (PVar "goals0")) (ELetGroup ((lgb "met" (clause () (EApp (EVar "noGoalsMet") (ELit LUnit)))) (lgb "go" (clause ((PVar "depth") (PVar "iface") (PVar "goals")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "goalVectorClosed") (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "answersAsItStands") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")) (EVar "scope"))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "firstMeeting") (EVar "met")) (EVar "depth")) (EVar "iface")) (EVar "goals")))) (EListLit) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "goals") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals"))) (DoLet false true (PVar "holds") (ELam ((PVar "row")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals")) (EVar "row"))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "goalIsProjection") (EVar "goals")) (EVar "rows")) (EBinOp "&&" (EApp (EVar "monoVectorClosed") (EVar "goals")) (EApp (EApp (EVar "anyList") (EApp (EVar "rowHeadMatches") (EVar "goals"))) (EVar "rows")))) (EListLit) (EMatch (EApp (EApp (EVar "filterList") (EVar "holds")) (EVar "rows")) (arm PWild ((GBool (EApp (EVar "monoVectorClosed") (EVar "goals")))) (EVar "goals")) (arm (PList) () (EVar "goals")) (arm (PVar "held") () (EBinOp "|>" (EBinOp "|>" (EVar "held") (EApp (EVar "flatMap") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "rowFollowUps") (EVar "sx")) (EVar "row")) (EVar "goals"))))) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "below") (PVar "vec"))) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "below")) (EVar "vec")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "selectionDepth")) (EVar "iface0")) (EVar "goals0"))))
(DTypeSig true "selectionDepth" (TyCon "Int"))
(DFunDef false "selectionDepth" () (ELit (LInt 16)))
(DData Public "GoalsMet" () ((variant "GoalsMet" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "GoalMet"))))))) ())
(DData Public "GoalMet" () ((variant "GoalMet" (ConNamed (field "gmIface" (TyCon "IfaceRef")) (field "gmArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "gmDepth" (TyCon "Int")) (field "gmOpen" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig true "noGoalsMet" (TyFun (TyCon "Unit") (TyCon "GoalsMet")))
(DFunDef false "noGoalsMet" (PWild) (EApp (EVar "GoalsMet") (EApp (EVar "Ref") (EVar "omEmpty"))))
(DTypeSig true "firstMeeting" (TyFun (TyCon "GoalsMet") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "firstMeeting" ((PCon "GoalsMet" (PVar "table")) (PVar "depth") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "monoSizes") (EVar "args"))))) (ELit (LString "")))) (DoLet false false (PVar "open") (EApp (EVar "openIndexIds") (EVar "args"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "table") "value")))) (DoLet false true (PVar "covers") (ELam ((PVar "entry")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "entry") "gmDepth") (EVar "depth")) (EBinOp "==" (EFieldAccess (EVar "entry") "gmOpen") (EVar "open"))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "entry") "gmIface")) (EVar "iface"))) (EApp (EApp (EVar "walkMonosSame") (EFieldAccess (EVar "entry") "gmArgs")) (EVar "args"))))) (DoLet false false (PVar "isNew") (EApp (EVar "not") (EApp (EApp (EVar "anyListM") (EVar "covers")) (EVar "entries")))) (DoExpr (EIf (EVar "isNew") (EBlock (DoLet false false (PVar "entry") (ERecordCreate "GoalMet" ((fa "gmIface" (EVar "iface")) (fa "gmArgs" (EVar "args")) (fa "gmDepth" (EVar "depth")) (fa "gmOpen" (EVar "open"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "entry") (EVar "entries"))) (EFieldAccess (EVar "table") "value"))))) (ELit LUnit))) (DoExpr (EVar "isNew"))))
(DTypeSig true "rowFollowUps" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "rowFollowUps" ((PVar "sx") (PVar "row") (PVar "goals")) (EBlock (DoLet false false (PVar "reqs") (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "rs"))) () (EApp (EApp (EVar "filterMap") (ELam ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "requireArgs") (arm (PList) () (EVar "None")) (arm (PVar "args") () (EApp (EVar "Some") (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EFieldAccess (EVar "r") "requireHead")) (fa "irOrigin" (EFieldAccess (EVar "r") "requireOrigin")))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqTyToMono") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "args")))))))) (EVar "rs"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "supers") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "sup") (PVar "vec"))) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EVar "sup") (EVar "v")))) (EVar "vec")))) (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "goals")))) (DoExpr (EBinOp "++" (EVar "reqs") (EVar "supers")))))
(DTypeSig false "wantQualifierDebts" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "List") (TyCon "QualifierDebt")) (TyCon "Unit"))))
(DFunDef false "wantQualifierDebts" ((PVar "sx") (PVar "debts")) (EBlock (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "sx") "sxSite")) (EFieldAccess (EVar "sx") "sxModule"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "debt")) (EIf (EApp (EVar "not") (EApp (EVar "qualifierDebtHolds") (EVar "debt"))) (EMatch (EVar "debt") (arm (PCon "QualifierTop" (PVar "q")) () (EIf (EApp (EApp (EVar "authorityOpen") (EVar "mctx")) (EVar "q")) (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "q")))) (EVar "q")) (ELit LUnit))) (arm (PCon "QualifierSame" (PVar "a") (PVar "b")) () (EIf (EBinOp "||" (EApp (EApp (EVar "authorityOpen") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "authorityOpen") (EVar "mctx")) (EVar "b"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "b")) (EVar "a")))) (ELit LUnit)))) (ELit LUnit)))) (EVar "debts")))))
(DTypeSig false "authorityOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authorityOpen" ((PVar "mctx") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))))) (EApp (EVar "authVars") (EApp (EVar "authNorm") (EVar "q")))))
(DTypeSig true "implDictRoutesForRow" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Route"))))))))
(DFunDef false "implDictRoutesForRow" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "goals") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplReqRoutes") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "reqs")) (EApp (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "goals")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "legacyReturnReqRoutesForRow" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Mono") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Route"))))))))
(DFunDef false "legacyReturnReqRoutesForRow" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "resultMono") (PVar "row")) (EMatch (EApp (EVar "ieRowHeadTriple") (EApp (EVar "Some") (EVar "row"))) (arm (PCon "Some" (PTuple (PVar "headTy") (PVar "implTys") (PVar "reqs"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "headSubstWithParams") (EVar "headTy")) (EVar "implTys")) (EVar "resultMono")) (EListLit (EVar "resultMono"))) (arm (PCon "Some" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplReqRoutes") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "reqs")) (EApp (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EApp (EVar "ieRowIface") (EVar "row"))) (EListLit (EVar "resultMono"))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "headSubstWithParams" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))))
(DFunDef false "headSubstWithParams" ((PVar "headTy") (PVar "implTys") (PVar "resultMono") (PVar "paramMonos")) (EApp (EApp (EVar "map") (ELam ((PVar "headSub")) (EApp (EApp (EApp (EVar "augmentWithParams") (EVar "headSub")) (EVar "implTys")) (EVar "paramMonos")))) (EApp (EApp (EVar "matchTyMono") (EVar "headTy")) (EVar "resultMono"))))
(DTypeSig false "augmentWithParams" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "augmentWithParams" ((PVar "headSub") (PVar "implTys") (PVar "paramMonos")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "implTys")) (EApp (EVar "listLen") (EVar "paramMonos"))) (EBinOp ">" (EApp (EVar "listLen") (EVar "paramMonos")) (ELit (LInt 1)))) (EMatch (EApp (EApp (EVar "matchTyMonos") (EVar "implTys")) (EVar "paramMonos")) (arm (PCon "Some" (PVar "full")) () (EApp (EApp (EVar "mergeSubstPreferConcrete") (EVar "headSub")) (EVar "full"))) (arm (PCon "None") () (EVar "headSub"))) (EIf (EVar "otherwise") (EVar "headSub") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "matchEqPairs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Mono"))) (TyCon "Bool"))))
(DFunDef false "matchEqPairs" ((PVar "_mctx") (PList)) (EVar "True"))
(DFunDef false "matchEqPairs" ((PVar "mctx") (PVar "pairs0")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EApp (EVar "rigidSigPairs") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (EVar "pairs0"))) (DoLet false false (PVar "subst") (EApp (EVar "Ref") (EListLit))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "cohOverlapGo") (EVar "subst")) (EVar "pairs")) (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "matchEqMono") (EVar "subst")) (EApp (EVar "fst") (EVar "p"))) (EApp (EVar "snd") (EVar "p"))))) (EVar "pairs"))))))
(DTypeSig true "positionBindings" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "positionBindings" ((PList) (PList) (PVar "acc")) (EApp (EVar "Some") (EVar "acc")))
(DFunDef false "positionBindings" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EMatch (EApp (EApp (EVar "matchTyMono") (EVar "p")) (EVar "c")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EVar "positionBindings") (EVar "ps")) (EVar "cs")) (EBinOp "++" (EVar "acc") (EVar "s"))))))
(DFunDef false "positionBindings" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "repeatedBindings" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "repeatedBindings" ((PList) PWild) (EListLit))
(DFunDef false "repeatedBindings" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "k")) (EVar "seen")) (arm (PCon "Some" (PVar "first")) () (EBinOp "::" (ETuple (EVar "first") (EVar "v")) (EApp (EApp (EVar "repeatedBindings") (EVar "rest")) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EVar "repeatedBindings") (EVar "rest")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EVar "seen"))))))
(DTypeSig true "entail" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "EntailKind") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "entail" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") (PVar "kind")) (EBlock (DoLet false false (PVar "goal") (EApp (EApp (EApp (EApp (EVar "goalOfKind") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EVar "m")) (EVar "kind"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "entailAssum") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal")) (EVar "useScope")) (arm (PCon "Some" (PVar "given")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteAssumption") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "useScope")) (EVar "given"))) (DoLet false false (PVar "route") (EApp (EApp (EApp (EVar "givenEntryRoute") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "given")) (ELam ((PVar "dname")) (EApp (EApp (EVar "entailAssumRoute") (EVar "dname")) (EVar "kind"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericEntailment") (EVar "sx")) (EVar "kind")) (EVar "useScope")) (EVar "None")) (EVar "route")) (EListLit))) (DoExpr (ETuple (EVar "route") (EListLit))))) (arm (PCon "None") () (EMatch (EApp (EVar "headTyconMono") (EVar "m")) (arm (PCon "Some" (PVar "hk")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entailInst") (EVar "sx")) (EVar "name")) (EVar "m")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "headKeyTag") (EVar "hk"))) (EVar "kind"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entailOpenHead") (EVar "sx")) (EVar "name")) (EVar "goal")) (EVar "encl")) (EVar "useScope")) (EVar "kind")) (arm (PCon "Some" (PVar "result")) () (EVar "result")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "route") (EApp (EApp (EApp (EApp (EApp (EVar "entailFallback") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "kind"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericEntailment") (EVar "sx")) (EVar "kind")) (EVar "useScope")) (EVar "None")) (EVar "route")) (EListLit))) (DoExpr (ETuple (EVar "route") (EListLit)))))))))))))
(DTypeSig false "entailOpenHead" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "ClassPredicate")) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "EntailKind") (TyApp (TyCon "Option") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route")))))))))))
(DFunDef false "entailOpenHead" ((PVar "_sx") PWild (PCon "None") PWild PWild PWild) (EVar "None"))
(DFunDef false "entailOpenHead" ((PVar "sx") (PVar "name") (PCon "Some" (PVar "goal")) (PVar "encl") (PVar "useScope") (PVar "kind")) (ELet false (PVar "goals") (EFieldAccess (EVar "goal") "predicateArguments") (ELet false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EFieldAccess (EVar "goal") "predicateInterface")) (EVar "goals"))) (EApp (EApp (EApp (EVar "determinedGoalInstance") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "goal") "predicateInterface")) (EVar "goals")))) (ELam ((PVar "row")) (EMatch (EVar "kind") (arm (PCon "EKNestedTop" PWild PWild (PVar "walk") PWild) () (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nestedRowRoute") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "goals")) (EVar "walk")) (EVar "row")) (EListLit)))) (EApp (EVar "head") (EVar "goals")))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowSiteRoutes") (EVar "sx")) (EVar "name")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))))))))))
(DTypeSig false "rowSiteRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "rowSiteRoutes" ((PVar "sx") (PVar "name") (PVar "encl") (PVar "useScope") (PVar "goals") (PVar "row")) (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EVar "goals"))) (EApp (EApp (EApp (EApp (EApp (EVar "implDictRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))))
(DTypeSig false "noteNumericEntailment" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "EntailKind") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "IfaceRef")) (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Unit"))))))))
(DFunDef false "noteNumericEntailment" ((PVar "sx") (PCon "EKNumReturn" (PVar "predicate") PWild PWild (PVar "origin")) (PVar "scope") (PVar "selected") (PVar "route") (PVar "prereqs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTReturn")) (EVar "predicate")) (EVar "scope")) (EVar "origin")) (EVar "selected")) (EApp (EVar "Some") (EVar "route"))) (EVar "prereqs")))
(DFunDef false "noteNumericEntailment" ((PVar "sx") (PCon "EKPredicateOp" PWild (PVar "predicate")) (PVar "scope") (PVar "selected") (PVar "route") (PVar "prereqs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTArithmetic")) (EVar "predicate")) (EVar "scope")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "selected")) (EApp (EVar "Some") (EVar "route"))) (EVar "prereqs")))
(DFunDef false "noteNumericEntailment" ((PVar "_sx") PWild PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "entailAssum" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "ClassPredicate")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "GivenEntry"))))))
(DFunDef false "entailAssum" ((PVar "mctx") (PVar "goal") (PVar "useScope")) (EApp (EApp (EVar "$core.andThen") (EVar "goal")) (ELam ((PVar "p")) (EApp (EApp (EApp (EApp (EVar "givenFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "p") "predicateInterface")) (EFieldAccess (EVar "p") "predicateArguments")) (EVar "useScope")))))
(DTypeSig false "goalOfKind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "EntailKind") (TyApp (TyCon "Option") (TyCon "ClassPredicate")))))))
(DFunDef false "goalOfKind" ((PVar "mctx") (PVar "name") PWild (PCon "EKReturn" (PVar "fullMono") PWild)) (EApp (EApp (EApp (EApp (EVar "occurrenceGoalOf") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EListLit)))
(DFunDef false "goalOfKind" ((PVar "mctx") (PVar "name") PWild (PCon "EKArg" (PVar "fullMono") (PVar "omitted"))) (EApp (EApp (EApp (EApp (EVar "occurrenceGoalOf") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EVar "omitted")))
(DFunDef false "goalOfKind" ((PVar "_mctx") PWild PWild (PCon "EKNumReturn" (PVar "predicate") PWild PWild PWild)) (EApp (EVar "Some") (EVar "predicate")))
(DFunDef false "goalOfKind" ((PVar "_mctx") PWild PWild (PCon "EKPredicateOp" PWild (PVar "predicate"))) (EApp (EVar "Some") (EVar "predicate")))
(DFunDef false "goalOfKind" ((PVar "mctx") (PVar "name") (PVar "m") (PCon "EKOp" PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EApp (EApp (EVar "builtinIfaceRef") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "c"))) (fa "predicateArguments" (EListLit (EVar "m"))))))) (EApp (EVar "builtinClassOfMethod") (EVar "name"))))
(DFunDef false "goalOfKind" ((PVar "_mctx") PWild (PVar "m") (PCon "EKNestedTop" (PVar "iface") PWild PWild (PVar "rest"))) (EApp (EVar "Some") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EVar "iface")) (fa "predicateArguments" (EBinOp "::" (EVar "m") (EVar "rest")))))))
(DTypeSig false "entailAssumRoute" (TyFun (TyCon "String") (TyFun (TyCon "EntailKind") (TyCon "Route"))))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKReturn" PWild (PVar "isRp"))) (EIf (EVar "isRp") (EApp (EVar "RDictFwd") (EVar "dname")) (EApp (EVar "RDict") (EVar "dname"))))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKNumReturn" PWild PWild (PVar "isRp") PWild)) (EIf (EVar "isRp") (EApp (EVar "RDictFwd") (EVar "dname")) (EApp (EVar "RDict") (EVar "dname"))))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKNestedTop" PWild PWild PWild PWild)) (EApp (EVar "RDict") (EVar "dname")))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKArg" PWild PWild)) (EApp (EVar "RDict") (EVar "dname")))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKOp" PWild)) (EApp (EVar "RDict") (EVar "dname")))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKPredicateOp" PWild PWild)) (EApp (EVar "RDict") (EVar "dname")))
(DTypeSig false "selectReturnRow" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))))
(DFunDef false "selectReturnRow" ((PVar "sx") (PVar "env") (PVar "name") (PVar "goals")) (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByMethod") (EVar "sx")) (EVar "env")) (EVar "name")) (EVar "goals")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Some") (EVar "row"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodIfaceHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name"))) (ELam ((PVar "iface")) (EApp (EApp (EApp (EVar "determinedGoalInstance") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")))))))
(DTypeSig true "determinedGoalInstance" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow"))))))
(DFunDef false "determinedGoalInstance" ((PVar "_mctx") PWild (PList)) (EVar "None"))
(DFunDef false "determinedGoalInstance" ((PVar "mctx") (PVar "iface") (PCons (PVar "first") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "first")) (arm (PCon "TVar" (PVar "cell")) () (EBlock (DoLet false false (PVar "goals") (EBinOp "::" (EVar "first") (EVar "rest"))) (DoLet false false (PVar "filed") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "tyvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef") "value")))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "find") (EApp (EApp (EVar "determinedEntryAnswers") (EVar "iface")) (EVar "goals"))) (EVar "filed")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "entailInst" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "String") (TyFun (TyCon "EntailKind") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route")))))))))))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") PWild (PCon "EKReturn" (PVar "fullMono") PWild)) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ifaceParamMonos") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EVar "fullMono")) (arm (PCon "Some" (PVar "goals")) () (EMatch (EApp (EApp (EApp (EApp (EVar "selectReturnRow") (EVar "sx")) (EVar "env")) (EVar "name")) (EVar "goals")) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "routeKey") (EApp (EVar "rowRouteKey") (EVar "row"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EApp (EVar "implDictRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EVar "routeKey")) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EVar "goals"))) (EVar "routes"))))) (arm (PCon "None") () (ETuple (EVar "RNone") (EListLit))))) (arm (PCon "None") ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "methodEntryHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name"))))) (ETuple (EVar "RNone") (EListLit))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByMethod") (EVar "sx")) (EVar "env")) (EVar "name")) (EListLit (EVar "m"))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "routeKey") (EApp (EVar "rowRouteKey") (EVar "row"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EApp (EVar "legacyReturnReqRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "row"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EVar "routeKey")) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EListLit (EVar "m")))) (EVar "routes"))))) (arm (PCon "None") () (ETuple (EVar "RNone") (EListLit)))))))))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "_m") (PVar "encl") (PVar "useScope") PWild (PAs "kind" (PCon "EKNumReturn" (PVar "predicate") PWild PWild PWild))) (EBlock (DoLet false false (PVar "goals") (EFieldAccess (EVar "predicate") "predicateArguments")) (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EFieldAccess (EVar "predicate") "predicateInterface")) (EVar "goals")) (arm (PCon "Some" (PAs "row" (PCon "ImplRow" PWild PWild (PVar "selectedIface") PWild PWild PWild PWild))) () (EBlock (DoLet false false (PVar "sups") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EVar "goals"))) (DoLet false false (PVar "route") (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EListLit)) (EVar "sups"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EApp (EVar "implDictRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericEntailment") (EVar "sx")) (EVar "kind")) (EVar "useScope")) (EApp (EVar "Some") (EVar "selectedIface"))) (EVar "route")) (EVar "routes"))) (DoExpr (ETuple (EVar "route") (EVar "routes"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericEntailment") (EVar "sx")) (EVar "kind")) (EVar "useScope")) (EVar "None")) (EVar "RNone")) (EListLit))) (DoExpr (ETuple (EVar "RNone") (EListLit)))))))))
(DFunDef false "entailInst" ((PVar "sx") PWild (PVar "m") (PVar "encl") (PVar "useScope") PWild (PCon "EKNestedTop" (PVar "iface") PWild (PVar "walk") (PVar "rest"))) (EBlock (DoLet false false (PVar "goals") (EBinOp "::" (EVar "m") (EVar "rest"))) (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EVar "iface")) (EVar "goals")) (arm (PCon "Some" (PVar "row")) () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nestedRowRoute") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "goals")) (EVar "walk")) (EVar "row")) (EListLit))) (arm (PCon "None") () (ETuple (EVar "RNone") (EListLit)))))))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") (PVar "tag") (PCon "EKArg" (PVar "fullMono") (PVar "omitted"))) (EBlock (DoLet false false (PVar "goals") (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceVector") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EVar "m")) (EVar "fullMono")) (EVar "omitted"))) (DoLet false false (PTuple (PVar "siteKey") (PVar "selected")) (EApp (EApp (EApp (EVar "keyForSite") (EVar "sx")) (EVar "name")) (EVar "goals"))) (DoLet false false (PVar "dictName") (EIf (EApp (EApp (EApp (EVar "ieDefinesReqMethodAt") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "name")) (EApp (EVar "headTyconMono") (EVar "m"))) (EVar "name") (EApp (EVar "innerDefaultMethod") (EVar "name")))) (DoLet false false (PVar "subject") (EMatch (EVar "goals") (arm (PCons (PVar "g") PWild) () (EVar "g")) (arm (PList) () (EVar "m")))) (DoExpr (EMatch (EVar "siteKey") (arm (PCon "Some" (PVar "routeKey")) () (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EVar "routeKey")) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EVar "selected")) (EVar "encl")) (EVar "useScope")) (EVar "goals"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplDictRoutesForEncl") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "dictName")) (EVar "tag")) (EVar "subject")) (EVar "goals")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "determined") (EBinOp "|>" (EApp (EApp (EVar "methodIfaceHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EApp (EVar "flatMap") (ELam ((PVar "iface")) (EApp (EApp (EApp (EVar "determinedGoalInstance") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")))))) (DoExpr (EMatch (EVar "determined") (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowSiteRoutes") (EVar "sx")) (EVar "name")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))) (arm (PCon "None") () (ETuple (EVar "RNone") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplDictRoutesForEncl") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "dictName")) (EVar "tag")) (EVar "subject")) (EVar "goals"))))))))))))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") (PVar "tag") (PCon "EKOp" (PVar "isBinop"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stampOpRouteVal") (EVar "sx")) (EVar "isBinop")) (EVar "encl")) (EVar "useScope")) (EVar "name")) (EVar "m")) (EVar "tag")) (EListLit)))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") PWild (PCon "EKPredicateOp" PWild (PVar "predicate"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stampPredicateOpRouteVal") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "name")) (EVar "m")) (EVar "predicate")) (EListLit)))
(DTypeSig true "superRoutesAt" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ReqWalk") (TyApp (TyCon "List") (TyCon "Route")))))))))
(DFunDef false "superRoutesAt" ((PVar "sx") (PVar "iface") (PVar "encl") (PVar "useScope") (PVar "goals") (PVar "walk")) (EBlock (DoLet false false (PVar "supers") (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "goals"))) (DoLet false false (PVar "several") (EMatch (EVar "supers") (arm (PCons PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "superRouteAt") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "walk")) (EVar "several"))) (EVar "supers")))))
(DTypeSig false "superRouteAt" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Route"))))))))
(DFunDef false "superRouteAt" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "walk") (PVar "several") (PTuple (PVar "superIface") (PVar "superArgs"))) (EMatch (EVar "superArgs") (arm (PCon "Some" (PCons (PVar "g0") (PVar "gs"))) () (EBlock (DoLet false true (PVar "build") (ELam ((PVar "walkSx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "walkSx")) (EVar "superIface")) (EVar "encl")) (EVar "useScope")) (EVar "CommitSuper")) (EVar "g0")) (EVar "gs")) (EVar "walk")))) (DoExpr (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EIf (EVar "several") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superDictionary") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "walk")) (EVar "superIface")) (EBinOp "::" (EVar "g0") (EVar "gs"))) (EVar "build")) (EApp (EVar "build") (EVar "sx"))))))) (arm PWild () (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EVar "RNone")))))
(DTypeSig false "superDictionary" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "SiteCtx") (TyCon "Route")) (TyCon "Route")))))))))
(DFunDef false "superDictionary" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "walk") (PVar "iface") (PVar "goals") (PVar "build")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "superGoalKey") (EVar "walk")) (EVar "iface")) (EVar "goals"))) (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoLet false true (PVar "follow") (ELam ((PVar "walkSx")) (EListLit (EApp (EVar "build") (EVar "walkSx"))))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "RNone")) (EApp (EVar "head") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routesMemoized") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "iface")) (EVar "goals")) (EVar "None")) (EVar "key")) (EVar "memo")) (EVar "follow")))))))
(DTypeSig false "superGoalKey" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "superGoalKey" ((PCon "ReqWalk" PWild (PVar "fuel") PWild) (PVar "iface") (PVar "goals")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "intToString") (EApp (EVar "monoSizes") (EVar "goals")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "super ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fuel")))) (ELit (LString ""))))))
(DTypeSig false "nestedRowRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ReqWalk") (TyFun (TyCon "ImplRow") (TyCon "Route")))))))))
(DFunDef false "nestedRowRoute" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "m") (PVar "goals") (PVar "walk") (PAs "row" (PCon "ImplRow" PWild PWild (PVar "selectedIface") PWild PWild PWild PWild))) (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplRequiresRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "goals")) (EVar "walk")) (EVar "row"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superRoutesAt") (EVar "sx")) (EVar "selectedIface")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "walk"))))
(DTypeSig false "committedSuperRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Route"))))))))
(DFunDef false "committedSuperRoute" ((PVar "_sx") PWild PWild PWild PWild (PList)) (EVar "RNone"))
(DFunDef false "committedSuperRoute" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "iface") (PVar "walk") (PAs "goals" (PCons (PVar "m") PWild))) (EMatch (EApp (EApp (EApp (EApp (EVar "stableGoalReach") (EFieldAccess (EVar "sx") "sxModule")) (EListLit)) (EVar "iface")) (EVar "goals")) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EVar "rowHeadMatches") (EVar "goals")) (EVar "row")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nestedRowRoute") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "goals")) (EVar "walk")) (EVar "row"))) (arm PWild () (EVar "RNone"))))
(DTypeSig true "selectedCallSupers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Route")))))))))
(DFunDef false "selectedCallSupers" ((PVar "sx") (PVar "name") (PCon "Some" (PCon "ImplRow" PWild PWild (PVar "iface") PWild PWild (PVar "supplied") PWild)) (PVar "encl") (PVar "useScope") (PVar "goals")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "supplied")) (EListLit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superRoutesAt") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))))
(DFunDef false "selectedCallSupers" ((PVar "_sx") PWild (PCon "None") PWild PWild PWild) (EListLit))
(DTypeSig false "entailFallback" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Mono") (TyFun (TyCon "EntailKind") (TyCon "Route")))))))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKReturn" PWild PWild)) (EVar "RNone"))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKNumReturn" PWild PWild PWild PWild)) (EVar "RNone"))
(DFunDef false "entailFallback" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "m") (PCon "EKNestedTop" (PVar "iface") (PVar "policy") (PVar "walk") (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedRoute") (EVar "sx")) (EVar "encl")) (EVar "scope")) (EVar "iface")) (EVar "policy")) (EVar "walk")) (EBinOp "::" (EVar "m") (EVar "rest"))))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKArg" PWild PWild)) (EVar "RNone"))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKOp" PWild)) (EVar "RNone"))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKPredicateOp" PWild PWild)) (EVar "RNone"))
(DTypeSig true "routeOfD" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Undetermined") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ReqWalk") (TyCon "Route"))))))))))
(DFunDef false "routeOfD" ((PVar "sx") (PVar "iface") (PVar "encl") (PVar "useScope") (PVar "policy") (PVar "m") (PVar "rest") (PVar "walk")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entail") (EVar "sx")) (ELit (LString ""))) (EVar "m")) (EVar "encl")) (EVar "useScope")) (EApp (EApp (EApp (EApp (EVar "EKNestedTop") (EVar "iface")) (EVar "policy")) (EVar "walk")) (EVar "rest")))))
(DTypeSig false "undeterminedRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Undetermined") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Route")))))))))
(DFunDef false "undeterminedRoute" ((PVar "_sx") PWild PWild PWild (PCon "KeepNone") PWild PWild) (EVar "RNone"))
(DFunDef false "undeterminedRoute" ((PVar "sx") PWild (PVar "scope") PWild (PCon "CountImpls" (PVar "iface")) PWild (PVar "goal")) (EApp (EApp (EApp (EApp (EVar "routeUndeterminedTop") (EVar "sx")) (EVar "scope")) (EVar "iface")) (EVar "goal")))
(DFunDef false "undeterminedRoute" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "iface") (PCon "CommitSuper") (PVar "walk") (PVar "goal")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "committedSuperRoute") (EVar "sx")) (EVar "encl")) (EVar "scope")) (EVar "iface")) (EVar "walk")) (EVar "goal")))
(DTypeSig false "routeUndeterminedTop" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Route"))))))
(DFunDef false "routeUndeterminedTop" ((PVar "sx") (PVar "scope") (PVar "ifaceRef") (PVar "goal")) (EIf (EBinOp "==" (EFieldAccess (EVar "ifaceRef") "irName") (ELit (LString ""))) (EVar "RNone") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "goalReach") (EVar "goal")) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EFieldAccess (EVar "sx") "sxModule")) (EVar "omEmpty")) (EVar "goal")) (EApp (EApp (EApp (EVar "goalRows") (EFieldAccess (EVar "sx") "sxModule")) (EVar "ifaceRef")) (EVar "goal")))) (arm (PCon "ReachNone") () (EVar "RNone")) (arm (PCon "ReachOne" PWild) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EVar "goal"))) (EApp (EApp (EVar "goalsClosed") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal"))))) (EVar "RNone")) (arm (PCon "ReachOne" (PVar "row")) () (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedRowRoute") (EVar "sx")) (EVar "scope")) (EVar "ifaceRef")) (EVar "goal")) (EVar "row"))) (arm (PCon "ReachMany") () (EVar "RNone"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "undeterminedRowRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Route")))))))
(DFunDef false "undeterminedRowRoute" ((PVar "_sx") PWild PWild (PList) PWild) (EVar "RNone"))
(DFunDef false "undeterminedRowRoute" ((PVar "sx") (PVar "scope") (PVar "ifaceRef") (PCons (PVar "m") (PVar "rest")) (PVar "row")) (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplRequiresRoutesForRow") (EVar "sx")) (ELit (LString ""))) (EVar "scope")) (EVar "m")) (EBinOp "::" (EVar "m") (EVar "rest"))) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (EVar "row"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "superIface") PWild)) (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EApp (EApp (EApp (EApp (EVar "routeUndeterminedTop") (EVar "sx")) (EVar "scope")) (EVar "superIface")) (EBinOp "::" (EVar "m") (EVar "rest")))))) (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "ifaceRef")) (EListLit)))))
(DTypeSig false "argImplRequiresRoutesForRow" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ReqWalk") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "argImplRequiresRoutesForRow" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "m") (PVar "goals") (PVar "walk") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "goals")) (arm (PCon "ReqOn" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeWalkMemoized") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row")) (EVar "next")) (ELam ((PVar "walkSx")) (EMatch (EApp (EVar "ieRowHeadTriple") (EApp (EVar "Some") (EVar "row"))) (arm (PCon "Some" (PTuple (PVar "headTy") (PVar "itys") (PVar "reqs"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "headSubstWithParams") (EVar "headTy")) (EVar "itys")) (EVar "m")) (EVar "goals")) (arm (PCon "Some" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplReqRoutes") (EVar "walkSx")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "reqs")) (EVar "next"))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit)))))) (arm (PVar "cut") () (EApp (EApp (EVar "requiresRouteWalkCut") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "cut")))))
(DTypeSig false "requiresRouteWalkCut" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ReqStep") (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "requiresRouteWalkCut" ((PVar "gctx") PWild) (EIf (EApp (EApp (EVar "typeErrorsArmed") (EVar "gctx")) (ELit LUnit)) (EListLit) (EApp (EVar "panic") (ELit (LString "requires route walk reached a goal the solving walks did not accept")))))
(DTypeSig false "argImplDictRoutesForEncl" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "argImplDictRoutesForEncl" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "name") (PVar "_tag") (PVar "mono") (PVar "goals")) (EMatch (EApp (EVar "ieRowHeadTriple") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByMethod") (EVar "sx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "name")) (EVar "goals"))) (arm (PCon "Some" (PTuple (PVar "headTy") (PVar "implTys") (PVar "reqs"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "headSubstWithParams") (EVar "headTy")) (EVar "implTys")) (EVar "mono")) (EVar "goals")) (arm (PCon "Some" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplReqRoutes") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "reqs")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "argImplReqRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyCon "ReqWalk") (TyApp (TyCon "List") (TyCon "Route")))))))))
(DFunDef false "argImplReqRoutes" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "subst") (PVar "reqs") (PVar "walk")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PRec "Require" ((rf "requireHead" (PVar "rIface")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "ro"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "iface") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "rIface")) (fa "irOrigin" (EVar "ro"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argReqRoute") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "rargs")) (EVar "walk")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "reqs"))))
(DTypeSig false "argReqRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ReqWalk") (TyCon "Route")))))))))
(DFunDef false "argReqRoute" ((PVar "sx") PWild PWild PWild PWild (PList) PWild) (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EVar "RNone")))
(DFunDef false "argReqRoute" ((PVar "sx") (PVar "iface") (PVar "encl") (PVar "useScope") (PVar "subst") (PCons (PVar "arg") (PVar "more")) (PVar "walk")) (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EVar "KeepNone")) (EApp (EApp (EApp (EVar "reqTyToMono") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst")) (EVar "arg"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqTyToMono") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "more"))) (EVar "walk"))))
(DTypeSig true "directSuperGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "directSuperGoals" ((PVar "gctx") (PVar "iface") (PVar "goals")) (EMatch (EApp (EApp (EVar "superLookup") (EVar "gctx")) (EVar "iface")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "typarams") (PVar "supers"))) () (EApp (EApp (EVar "map") (ELam ((PVar "sup")) (ETuple (EApp (EVar "superIfaceRef") (EVar "sup")) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "goals")) (EApp (EVar "listLen") (EVar "typarams"))) (EApp (EApp (EVar "mapAll") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "lookupPos") (EVar "p")) (EVar "typarams")) (EVar "goals")))) (EApp (EVar "superParamsOf") (EVar "sup"))) (EVar "None"))))) (EVar "supers")))))
(DTypeSig true "superParamsOf" (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "superParamsOf" ((PRec "Super" ((rf "superParams" (PVar "params"))) true)) (EVar "params"))
(DTypeSig false "determinedEntryAnswers" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Bool")))))
(DFunDef false "determinedEntryAnswers" ((PVar "iface") (PVar "goals") (PTuple (PVar "row") (PVar "committed"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "row")) (EBinOp "==" (EApp (EVar "listLen") (EVar "committed")) (EApp (EVar "listLen") (EVar "goals")))) (EApp (EApp (EVar "allList") (ELam ((PVar "pair")) (EApp (EApp (EVar "cohEqMono") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zip") (EVar "committed")) (EVar "goals")))))
(DTypeSig true "goalRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "goalRows" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EVar "goalHeadCon") (EVar "args")) (arm (PCon "Some" (PVar "hk")) () (EBinOp "++" (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EApp (EVar "Some") (EVar "hk"))) (EVar "iface")) (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "None")) (EVar "iface")))) (arm (PCon "None") () (EApp (EApp (EVar "filterList") (EApp (EVar "ieRowOfIface") (EVar "iface"))) (EApp (EVar "ieRowsAll") (EVar "env"))))))))
(DTypeSig true "goalIsProjection" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyCon "Bool"))))
(DFunDef false "goalIsProjection" ((PVar "args") (PVar "rows")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "row"))) (EApp (EVar "listLen") (EVar "args"))))) (EVar "rows")))
(DTypeSig true "goalCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "goalCandidates" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PVar "rows")) (EBlock (DoLet false false (PVar "unifying") (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (EMatch (EApp (EApp (EApp (EApp (EVar "rowPrefixSubstRigid") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PVar "subst")) () (EListLit (ETuple (EVar "row") (EVar "subst")))) (arm (PCon "None") () (EListLit))))) (EVar "rows"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EApp (EApp (EApp (EVar "distinctPrefixes") (EApp (EVar "listLen") (EVar "args"))) (EVar "unifying")) (EListLit)) (EVar "unifying")))))
(DTypeSig false "rowPrefixSubstRigid" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))))
(DFunDef false "rowPrefixSubstRigid" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PVar "row")) (EApp (EApp (EVar "map") (ELam ((PVar "scratch")) (EUnOp "!" (EVar "scratch")))) (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row")))))
(DTypeSig false "distinctPrefixes" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))))
(DFunDef false "distinctPrefixes" (PWild (PList) (PVar "kept")) (EApp (EVar "reverse") (EVar "kept")))
(DFunDef false "distinctPrefixes" ((PVar "k") (PCons (PVar "cand") (PVar "rest")) (PVar "kept")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "take") (EVar "k")) (EApp (EVar "ieRowTys") (EApp (EVar "fst") (EVar "cand"))))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "seen")) (EApp (EApp (EVar "tyHeadEqV") (EVar "prefix")) (EApp (EApp (EVar "take") (EVar "k")) (EApp (EVar "ieRowTys") (EApp (EVar "fst") (EVar "seen"))))))) (EVar "kept")) (EApp (EApp (EApp (EVar "distinctPrefixes") (EVar "k")) (EVar "rest")) (EVar "kept")) (EApp (EApp (EApp (EVar "distinctPrefixes") (EVar "k")) (EVar "rest")) (EBinOp "::" (EVar "cand") (EVar "kept")))))))
(DTypeSig true "goalReach" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "GoalReach"))))
(DFunDef false "goalReach" (PWild (PList)) (EVar "ReachNone"))
(DFunDef false "goalReach" (PWild (PList (PTuple (PVar "row") PWild))) (EApp (EVar "ReachOne") (EVar "row")))
(DFunDef false "goalReach" ((PVar "args") (PVar "cands")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "cands"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "stableMinimum") (EVar "args")) (EVar "rows")) (EVar "row")))) (EVar "rows")) (arm (PCons (PVar "row") PWild) () (EApp (EVar "ReachOne") (EVar "row"))) (arm (PList) () (EVar "ReachMany"))))))
(DTypeSig false "stableMinimum" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplRow") (TyCon "Bool")))))
(DFunDef false "stableMinimum" ((PVar "args") (PVar "rows") (PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "rowTakesGoal") (EVar "args")) (EVar "row")) (EApp (EApp (EVar "allList") (ELam ((PVar "other")) (EApp (EApp (EVar "tySubsumesV") (EApp (EVar "ieRowTys") (EVar "other"))) (EApp (EVar "ieRowTys") (EVar "row"))))) (EVar "rows"))))
(DTypeSig true "rowCountsFor" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "rowCountsFor" ((PVar "args") (PVar "row")) (EMatch (EApp (EVar "ieRowTys") (EVar "row")) (arm (PCons (PVar "headTy") PWild) () (EBinOp "||" (EApp (EVar "not") (EApp (EVar "tyIsQualified") (EApp (EVar "headTySpineNode") (EVar "headTy")))) (EApp (EVar "goalFirstIsVariable") (EVar "args")))) (arm (PList) () (EVar "False"))))
(DTypeSig false "goalFirstIsVariable" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "goalFirstIsVariable" ((PCons (PVar "a") PWild)) (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DFunDef false "goalFirstIsVariable" ((PList)) (EVar "False"))
(DTypeSig false "tyIsQualified" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "tyIsQualified" ((PCon "TyEffect" PWild PWild PWild)) (EVar "True"))
(DFunDef false "tyIsQualified" ((PCon "TyConstrained" PWild PWild)) (EVar "True"))
(DFunDef false "tyIsQualified" ((PCon "TyQual" PWild PWild PWild)) (EVar "True"))
(DFunDef false "tyIsQualified" (PWild) (EVar "False"))
(DTypeSig true "freshRowHeads" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "freshRowHeads" ((PVar "mctx") (PVar "row")) (EApp (EVar "snd") (EApp (EApp (EVar "freshRowHeadsTvs") (EVar "mctx")) (EVar "row"))))
(DTypeSig true "hasOpenIndex" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "hasOpenIndex" ((PVar "types")) (EApp (EVar "isNonEmptyL") (EApp (EVar "openIndexIds") (EVar "types"))))
(DTypeSig false "openIndexIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openIndexIds" ((PVar "types")) (EBinOp "++" (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types"))) (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types")))))
(DTypeSig true "goalVectorClosed" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "goalVectorClosed" ((PVar "args")) (EBinOp "&&" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EVar "not") (EApp (EVar "hasOpenIndex") (EVar "args")))))
(DTypeSig true "freshRowHeadsTvs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "freshRowHeadsTvs" ((PVar "mctx") (PVar "row")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "openMalformedHead") (EVar "mctx")) (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "head")) (arm (PTuple (PVar "tvs") PWild (PVar "heads")) () (ETuple (EVar "tvs") (EVar "heads")))))))
(DTypeSig true "rowHeadMatches" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "rowHeadMatches" ((PVar "args") (PVar "row")) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args"))))
(DTypeSig true "rowTypesMatch" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "rowTypesMatch" ((PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "positionBindings") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (EListLit)) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "first") (PVar "again"))) (EApp (EApp (EVar "cohEqMono") (EVar "first")) (EVar "again")))) (EApp (EApp (EVar "repeatedBindings") (EVar "binds")) (EListLit)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "rowTakesGoal" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "rowTakesGoal" ((PVar "args") (PVar "row")) (EBinOp "||" (EApp (EApp (EVar "rowHeadMatches") (EVar "args")) (EVar "row")) (EBinOp "&&" (EApp (EVar "hasOpenIndex") (EVar "args")) (EApp (EApp (EVar "rowTypesMatch") (EVar "args")) (EVar "row")))))
(DTypeSig true "rowHeadMatchesByBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool")))))
(DFunDef false "rowHeadMatchesByBinding" ((PVar "mctx") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "positionBindings") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (EListLit)) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "matchEqPairs") (EVar "mctx")) (EApp (EApp (EVar "repeatedBindings") (EVar "binds")) (EListLit)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "stableGoalReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalReach"))))))
(DFunDef false "stableGoalReach" ((PVar "mctx") (PVar "chosen") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "rigidIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "chosen"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declared"))))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "goalReach") (EVar "args")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "c"))))) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))))))))
(DTypeSig true "implMatchesU" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "implMatchesU" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "implMatchesU" ((PVar "univ") (PVar "iface") (PCons (PVar "a0") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "bucketArgsMatch") (EApp (EApp (EApp (EVar "univConcreteBucket") (EVar "univ")) (EVar "iface")) (EApp (EVar "headTyconMono") (EVar "a0")))) (EBinOp "::" (EVar "a0") (EVar "rest"))) (EApp (EApp (EVar "bucketArgsMatch") (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (EBinOp "::" (EVar "a0") (EVar "rest")))))
(DTypeSig false "bucketArgsMatch" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "bucketArgsMatch" ((PVar "rows") (PVar "args")) (EApp (EApp (EVar "anyList") (EApp (EVar "rowHeadMatches") (EVar "args"))) (EVar "rows")))
(DTypeSig true "findMatchingImplReqsU" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require"))))))))))
(DFunDef false "findMatchingImplReqsU" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PList)) (EApp (EApp (EApp (EApp (EApp (EVar "firstReqMatch") (EVar "use")) (EVar "sx")) (EVar "iface")) (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (EListLit)))
(DFunDef false "findMatchingImplReqsU" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PCons (PVar "a0") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "concreteReqMatchByIface") (EVar "use")) (EVar "sx")) (EVar "iface")) (EBinOp "::" (EVar "a0") (EVar "rest"))) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "firstReqMatch") (EVar "use")) (EVar "sx")) (EVar "iface")) (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (EBinOp "::" (EVar "a0") (EVar "rest"))))))
(DTypeSig false "concreteReqMatchByIface" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require")))))))))
(DFunDef false "concreteReqMatchByIface" ((PVar "use") (PVar "sx") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "args"))) (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PCon "ImplRow" PWild PWild PWild (PVar "itys") (PVar "reqs") PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "use")) (EVar "sx")) (EVar "iface")) (EVar "itys")) (EVar "reqs")) (EVar "args")))))))
(DTypeSig true "heldRowReqs" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require")))))))))))
(DFunDef false "heldRowReqs" ((PVar "use") (PVar "sx") (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys")) (EVar "args")) (arm (PCon "HeadHolds" (PVar "subst")) () (EBlock (DoExpr (EMatch (EVar "use") (arm (PCon "JudgesHead") () (EApp (EApp (EApp (EApp (EApp (EVar "reportHeadQualifiers") (EVar "sx")) (EVar "iface")) (EVar "tys")) (EVar "subst")) (EVar "args"))) (arm (PCon "ReadsHead") () (ELit LUnit)))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "subst") (EVar "reqs")))))) (arm (PCon "HeadShapeDiffers") () (EVar "None")) (arm (PCon "HeadRowsDiffer") () (EMatch (EVar "use") (arm (PCon "JudgesHead") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (EVar "sx")) (EVar "iface")) (EVar "tys")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (ETuple (EListLit) (EListLit)))))) (arm (PCon "ReadsHead") () (EApp (EApp (EVar "map") (ELam ((PVar "subst")) (ETuple (EVar "subst") (EVar "reqs")))) (EApp (EApp (EVar "matchTyMonos") (EVar "tys")) (EVar "args"))))))))
(DTypeSig true "selectedHeadDiffers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "selectedHeadDiffers" ((PVar "sx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "row")) () (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadRowsDiffer") () (EVar "True")) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "headQualifiersHold") (EFieldAccess (EVar "sx") "sxModule")) (EVar "row")) (EVar "subst")) (EVar "args")))) (arm (PCon "HeadShapeDiffers") () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "rowHoldsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool")))))
(DFunDef false "rowHoldsAt" ((PVar "mctx") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EVar "mctx")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EApp (EApp (EApp (EVar "headQualifiersHold") (EVar "mctx")) (EVar "row")) (EVar "subst")) (EVar "args"))) (arm (POr (PCon "HeadRowsDiffer") (PCon "HeadShapeDiffers")) () (EVar "False"))))
(DTypeSig false "headQualifiersHold" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "headQualifiersHold" ((PVar "mctx") (PVar "row") (PVar "subst") (PVar "args")) (EApp (EApp (EVar "allList") (EVar "qualifierDebtHolds")) (EApp (EApp (EApp (EApp (EVar "headQualifierDebts") (EVar "mctx")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "subst")) (EVar "args"))))
(DTypeSig false "firstReqMatch" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require"))))))))))
(DFunDef false "firstReqMatch" ((PVar "use") (PVar "sx") (PVar "iface") (PVar "xs0") (PVar "args")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "use")) (EVar "sx")) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "args")) (arm (PCon "Some" (PVar "held")) () (EApp (EVar "Some") (EVar "held"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "univConcreteBucket" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "univConcreteBucket" ((PCon "ImplUniverse" (PVar "scope") (PVar "conc") PWild) (PVar "iface") (PCon "Some" (PVar "hk"))) (EApp (EApp (EVar "scopeRows") (EVar "scope")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyNTab") (EListLit (EApp (EVar "oblIfaceKey") (EVar "iface")) (EApp (EVar "dispHeadTab") (EVar "hk"))))) (EVar "conc"))))
(DFunDef false "univConcreteBucket" (PWild PWild (PCon "None")) (EListLit))
(DTypeSig true "univHeadless" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "univHeadless" ((PCon "ImplUniverse" (PVar "scope") PWild (PVar "hl")) (PVar "iface")) (EApp (EApp (EVar "scopeRows") (EVar "scope")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EVar "iface")))) (EVar "hl"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DispatchTrace" true) (mem "SelectionNote" true) (mem "TraceSink" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "GoalPayload" true) (mem "MethodReturnRequest" true) (mem "Obligation" true) (mem "PendingDictApp" true) (mem "PendingMethodDict" true) (mem "PredicateSlot" true) (mem "SiteKind" true) (mem "PredicateSlotArgs" true) (mem "EntailKind" true) (mem "GoalReach" true) (mem "HeadScope" true) (mem "HeadUse" true) (mem "ImplUniverse" true) (mem "NumericPredicateTraceEntry" true) (mem "NumericPredicateTraceStage" true) (mem "GivenEntry" true) (mem "QualifierDebt" true) (mem "ReqStep" true) (mem "RouteWalkEntry" true) (mem "SigVars" true) (mem "SiteCtx" true) (mem "Undetermined" true) (mem "WalkMemo" true) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "ImplRow" true) (mem "KeyEntry" true) (mem "ModuleCtx" false) (mem "ReqWalk" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true) (mem "effvarId" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "anyListM" false) (mem "authCellsIn" false) (mem "cohEqMono" false) (mem "cohOverlapGo" false) (mem "containsI" false) (mem "dedupI" false) (mem "effectCells" false) (mem "effvarIdOf" false) (mem "headsUnifier" false) (mem "headTyconMono" false) (mem "headTySpineNode" false) (mem "isBareTyvarMono" false) (mem "matchEqMono" false) (mem "matchTyMono" false) (mem "matchTyMonos" false) (mem "mergeSubstPreferConcrete" false) (mem "monoHasAuthority" false) (mem "mintMarks" false) (mem "monoHasQualifier" false) (mem "monoSizes" false) (mem "monoUnboundIds" false) (mem "monoVecSameGiven" false) (mem "monoVectorClosed" false) (mem "peelQual" false) (mem "qualifierDebtHolds" false) (mem "qualifierDebtsOf" false) (mem "qualifierDebtsThrough" false) (mem "rigidSigPairs" false) (mem "rowOfMembers" false) (mem "tyHeadEqV" false) (mem "tyStrictlyMoreSpecificV" false) (mem "tySubsumesV" false) (mem "tyvarId" false) (mem "walkMonosRenamed" false) (mem "walkMonosSame" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ambiguousOverlapMsg" false) (mem "instanceQualifiersDifferMsg" false) (mem "instanceRowsDifferMsg" false) (mem "instanceHeadDiffersMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAt" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" false) (mem "authDomainTop" false) (mem "authNorm" false) (mem "authTop" false) (mem "authvarId" false) (mem "authvarLevel" false) (mem "authVars" false) (mem "isClosedLevel" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "scopeRows" false) (mem "ieCandidatesForIface" false) (mem "ieCandidatesForMethod" false) (mem "ieDefinesReqMethodAt" false) (mem "ieIfaceHeadRows" false) (mem "ieRowHeadTriple" false) (mem "ieRowIface" false) (mem "ieRowOfEntry" false) (mem "ieRowOfIface" false) (mem "ieRowsAll" false) (mem "ieRowTys" false) (mem "keyEntryIface" false) (mem "originMethodName" false) (mem "sameIfaceDecl" false) (mem "superLookup" false) (mem "builtinClassOfMethod" false) (mem "builtinIfaceRef" false) (mem "dispHeadTab" false) (mem "oblIfaceKey" false) (mem "openMalformedHead" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Clash" true))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushAmbiguityAt" false) (mem "pushTypeErrorOnceAt" false) (mem "typeErrorsArmed" false) (mem "typesHere" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodAdmissionHere" false) (mem "methodEntryHere" false) (mem "methodIfaceHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "atomsEscape" false) (mem "wantAuthority" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "reqTyToMono" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "implHeadScope" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "answersAsItStands" false) (mem "contextVectorsAt" false) (mem "givenEntryRoute" false) (mem "givenFor" false) (mem "noteAssumption" false) (mem "statedAsItStands" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyTag" false) (mem "mregLookupK" false) (mem "regKeyNTab" false) (mem "regKeyOfTab" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true) (mem "innerNone" false) (mem "innerOfRoute" false) (mem "innerOr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Require" true) (mem "Route" true) (mem "Super" true) (mem "Ty" true) (mem "isFixedIntHead" false) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "orElseOpt" false))))
(DUse false (UseGroup ("types" "runtime_ops") ((mem "arithmeticTag" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("types" "superclass") ((mem "lookupPos" false) (mem "mapAll" false) (mem "superIfaceRef" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "reverse" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "noteNumericPredicateTrace" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "NumericPredicateTraceStage") (TyFun (TyCon "ClassPredicate") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "Option") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Unit"))))))))))
(DFunDef false "noteNumericPredicateTrace" ((PVar "gctx") (PVar "stage") (PVar "predicate") (PVar "scope") (PVar "origin") (PVar "selected") (PVar "route") (PVar "prereqs")) (EMatch (EFieldAccess (EVar "gctx") "trace") (arm (PCon "Some" (PVar "sink")) () (EIf (EFieldAccess (EVar "sink") "tsNumericPredicateEnabled") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sink") "tsNumericPredicateEntries")) (EBinOp "::" (ERecordCreate "NumericPredicateTraceEntry" ((fa "nptStage" (EVar "stage")) (fa "nptPredicate" (EVar "predicate")) (fa "nptScope" (EVar "scope")) (fa "nptOrigin" (EVar "origin")) (fa "nptSelectedInterface" (EVar "selected")) (fa "nptRoute" (EVar "route")) (fa "nptPrerequisites" (EVar "prereqs")))) (EFieldAccess (EFieldAccess (EVar "sink") "tsNumericPredicateEntries") "value"))) (ELit LUnit))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "requiresNonShrinkingFuel" (TyCon "Int"))
(DFunDef false "requiresNonShrinkingFuel" () (ELit (LInt 32)))
(DTypeSig false "newWalkMemo" (TyFun (TyCon "GraphCtx") (TyCon "WalkMemo")))
(DFunDef false "newWalkMemo" ((PVar "gctx")) (ERecordCreate "WalkMemo" ((fa "wmMarks" (EApp (EVar "mintMarks") (EVar "gctx"))) (fa "wmRoutes" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "wmJudged" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "wmSolved" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "wmFollowed" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "wmStopped" (EApp (EVar "Ref") (EVar "False"))))))
(DTypeSig true "reqWalkSeed" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "ReqWalk")))))
(DFunDef false "reqWalkSeed" ((PVar "gctx") (PVar "iface") (PVar "args")) (EApp (EApp (EApp (EVar "ReqWalk") (EListLit (ETuple (EVar "iface") (EVar "args") (EApp (EVar "monoSizes") (EVar "args"))))) (EVar "requiresNonShrinkingFuel")) (EApp (EVar "newWalkMemo") (EVar "gctx"))))
(DTypeSig true "reqWalkGoals" (TyFun (TyCon "ReqWalk") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "reqWalkGoals" ((PCon "ReqWalk" (PVar "path") PWild PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "iface") (PVar "args") PWild)) (ETuple (EVar "iface") (EVar "args")))) (EVar "path")))
(DTypeSig true "reqWalkStart" (TyFun (TyCon "GraphCtx") (TyCon "ReqWalk")))
(DFunDef false "reqWalkStart" ((PVar "gctx")) (EApp (EApp (EApp (EVar "ReqWalk") (EListLit)) (EVar "requiresNonShrinkingFuel")) (EApp (EVar "newWalkMemo") (EVar "gctx"))))
(DTypeSig true "reqWalkEnter" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "ReqStep")))))
(DFunDef false "reqWalkEnter" ((PCon "ReqWalk" PWild PWild (PVar "memo")) PWild PWild) (EIf (EFieldAccess (EFieldAccess (EVar "memo") "wmStopped") "value") (EVar "ReqStopped") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "reqWalkEnter" ((PCon "ReqWalk" (PVar "path") (PVar "fuel") (PVar "memo")) (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "monoSizes") (EVar "args"))) (DoExpr (EMatch (EVar "path") (arm (PList) () (EApp (EVar "ReqOn") (EApp (EApp (EApp (EVar "ReqWalk") (EListLit (ETuple (EVar "iface") (EVar "args") (EVar "size")))) (EVar "fuel")) (EVar "memo")))) (arm (PCons (PTuple (PVar "parentIface") (PVar "parentArgs") (PVar "parentSize")) PWild) () (EIf (EApp (EApp (EVar "anyListM") (EApp (EApp (EApp (EVar "sameWalkGoal") (EVar "iface")) (EVar "args")) (EVar "size"))) (EVar "path")) (EApp (EApp (EApp (EApp (EVar "ReqCycle") (EVar "parentIface")) (EVar "parentArgs")) (EVar "iface")) (EVar "args")) (EIf (EBinOp "<" (EVar "size") (EVar "parentSize")) (EApp (EVar "ReqOn") (EApp (EApp (EApp (EVar "ReqWalk") (EBinOp "::" (ETuple (EVar "iface") (EVar "args") (EVar "size")) (EVar "path"))) (EVar "fuel")) (EVar "memo"))) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmStopped")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "ReqDeep") (EVar "iface")) (EVar "args")))) (EApp (EVar "ReqOn") (EApp (EApp (EApp (EVar "ReqWalk") (EBinOp "::" (ETuple (EVar "iface") (EVar "args") (EVar "size")) (EVar "path"))) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "memo")))))))))))
(DTypeSig true "enteredGoalKey" (TyFun (TyCon "ReqWalk") (TyCon "String")))
(DFunDef false "enteredGoalKey" ((PCon "ReqWalk" (PCons (PTuple (PVar "iface") PWild (PVar "size")) PWild) (PVar "fuel") PWild)) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "iface") "irName")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "size")))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fuel")))) (ELit (LString ""))))))
(DFunDef false "enteredGoalKey" ((PCon "ReqWalk" (PList) (PVar "fuel") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "#")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fuel")))) (ELit (LString ""))))
(DTypeSig true "reqWalkMemo" (TyFun (TyCon "ReqWalk") (TyCon "WalkMemo")))
(DFunDef false "reqWalkMemo" ((PCon "ReqWalk" PWild PWild (PVar "memo"))) (EVar "memo"))
(DTypeSig false "routeWalkMemoized" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyFun (TyCon "ReqWalk") (TyFun (TyFun (TyCon "SiteCtx") (TyApp (TyCon "List") (TyCon "Route"))) (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "routeWalkMemoized" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "goals") (PVar "row") (PVar "walk")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routesMemoized") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "goals")) (EApp (EVar "Some") (EVar "row"))) (EApp (EVar "enteredGoalKey") (EVar "walk"))) (EApp (EVar "reqWalkMemo") (EVar "walk"))))
(DTypeSig false "routesMemoized" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyCon "WalkMemo") (TyFun (TyFun (TyCon "SiteCtx") (TyApp (TyCon "List") (TyCon "Route"))) (TyApp (TyCon "List") (TyCon "Route"))))))))))))
(DFunDef false "routesMemoized" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "iface") (PVar "goals") (PVar "row") (PVar "key") (PVar "memo") (PVar "follow")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmRoutes") "value")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeWalkRecorded") (EVar "sx")) (EVar "memo")) (EVar "iface")) (EVar "goals")) (EVar "row")) (EVar "encl")) (EVar "useScope")) (EVar "entries")) (arm (PCon "Some" (PVar "entry")) () (EBlock (DoExpr (EApp (EApp (EVar "noteInner") (EVar "sx")) (EFieldAccess (EVar "entry") "rweInner"))) (DoExpr (EFieldAccess (EVar "entry") "rweRoutes")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EVar "innerNone"))) (DoLet false false (PVar "routes") (EApp (EVar "follow") (ERecordUpdate (EVar "sx") ((fa "sxInner" (EApp (EVar "Some") (EVar "acc"))))))) (DoLet false false (PVar "inner") (EFieldAccess (EVar "acc") "value")) (DoExpr (EApp (EApp (EVar "noteInner") (EVar "sx")) (EVar "inner"))) (DoLet false false (PVar "entry") (ERecordCreate "RouteWalkEntry" ((fa "rweIface" (EVar "iface")) (fa "rweGoals" (EVar "goals")) (fa "rweRow" (EVar "row")) (fa "rweEncl" (EVar "encl")) (fa "rweScope" (EVar "useScope")) (fa "rweRoutes" (EVar "routes")) (fa "rweInner" (EVar "inner"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "memo") "wmRoutes")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "memo") "wmRoutes") "value"))))) (EFieldAccess (EFieldAccess (EVar "memo") "wmRoutes") "value")))) (DoExpr (EVar "routes"))))))))
(DTypeSig false "routeWalkRecorded" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "WalkMemo") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "RouteWalkEntry")) (TyApp (TyCon "Option") (TyCon "RouteWalkEntry")))))))))))
(DFunDef false "routeWalkRecorded" ((PVar "sx") (PVar "memo") (PVar "iface") (PVar "goals") (PVar "row") (PVar "encl") (PVar "useScope") (PVar "xs0")) (ELetGroup ((lgb "sameGoals" (clause ((PVar "recorded")) (EBinOp "||" (EApp (EApp (EVar "monoVecSameGiven") (EVar "recorded")) (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "walkMonosRenamed") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EFieldAccess (EVar "memo") "wmMarks")) (EVar "goals")) (EVar "recorded"))))) (lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "entry") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "entry") "rweEncl") (EVar "encl")) (EBinOp "==" (EFieldAccess (EVar "entry") "rweScope") (EVar "useScope"))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "entry") "rweIface")) (EVar "iface"))) (EApp (EVar "sameGoals") (EFieldAccess (EVar "entry") "rweGoals"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "rowRouteKey")) (EFieldAccess (EVar "entry") "rweRow")) (EApp (EApp (EMethodRef "map") (EVar "rowRouteKey")) (EVar "row")))) (EApp (EVar "Some") (EVar "entry")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "noteInner" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Inner") (TyCon "Unit"))))
(DFunDef false "noteInner" ((PVar "sx") (PVar "inner")) (EMatch (EFieldAccess (EVar "sx") "sxInner") (arm (PCon "Some" (PVar "acc")) () (EApp (EApp (EVar "$setRef") (EVar "acc")) (EApp (EApp (EVar "innerOr") (EFieldAccess (EVar "acc") "value")) (EVar "inner")))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "noteInnerRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "noteInnerRoute" ((PVar "sx") (PVar "r")) (EBlock (DoExpr (EApp (EApp (EVar "noteInner") (EVar "sx")) (EApp (EVar "innerOfRoute") (EVar "r")))) (DoExpr (EVar "r"))))
(DTypeSig false "sameWalkGoal" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Int")) (TyCon "Bool"))))))
(DFunDef false "sameWalkGoal" ((PVar "iface") (PVar "args") (PVar "size") (PTuple (PVar "otherIface") (PVar "otherArgs") (PVar "otherSize"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "otherSize") (EVar "size")) (EApp (EApp (EVar "sameIfaceDecl") (EVar "otherIface")) (EVar "iface"))) (EApp (EApp (EVar "monoVecSameGiven") (EVar "otherArgs")) (EVar "args"))))
(DTypeSig false "ifaceParamMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "ifaceParamMonos" ((PVar "mctx") (PVar "name") (PVar "fullMono")) (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EListLit)))
(DTypeSig true "occurrenceParamMonos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "occurrenceParamMonos" ((PVar "mctx") (PVar "name") (PVar "fullMono") (PVar "omitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "typarams") (PVar "mty") PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "subst")) (EApp (EApp (EMethodRef "map") (EApp (EVar "paramMonoOf") (EBinOp "++" (EVar "subst") (EVar "omitted")))) (EVar "typarams")))) (EApp (EApp (EVar "matchTyMono") (EVar "mty")) (EVar "fullMono"))))))))
(DTypeSig true "occurrenceVector" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "occurrenceVector" ((PVar "mctx") (PVar "name") (PVar "m") (PVar "fullMono") (PVar "omitted")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "name"))) (EListLit (EVar "m")) (EIf (EVar "otherwise") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EVar "omitted"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "paramMonoOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "String") (TyCon "Mono"))))
(DFunDef false "paramMonoOf" ((PVar "subst") (PVar "tp")) (EApp (EApp (EVar "optionOr") (EApp (EVar "TRigid") (EVar "tp"))) (EApp (EApp (EVar "lookupAssoc") (EVar "tp")) (EVar "subst"))))
(DTypeSig false "occurrenceGoalOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "ClassPredicate")))))))
(DFunDef false "occurrenceGoalOf" ((PVar "mctx") (PVar "name") (PVar "fullMono") (PVar "omitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "iface")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "occurrenceParamMonos") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EVar "omitted"))) (ELam ((PVar "args")) (EApp (EVar "Some") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EVar "iface")) (fa "predicateArguments" (EVar "args"))))))))))
(DTypeSig false "binopPrimitiveHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "binopPrimitiveHead" ((PVar "h")) (EApp (EApp (EVar "contains") (EVar "h")) (EListLit (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "String")) (ELit (LString "Bool")) (ELit (LString "Char")))))
(DTypeSig false "binopBuiltinHead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "binopBuiltinHead" ((PLit (LString "append")) (PVar "tag")) (EBinOp "||" (EApp (EVar "binopPrimitiveHead") (EVar "tag")) (EBinOp "==" (EVar "tag") (ELit (LString "List")))))
(DFunDef false "binopBuiltinHead" ((PVar "method") (PVar "tag")) (EBinOp "||" (EApp (EVar "binopPrimitiveHead") (EVar "tag")) (EBinOp "&&" (EApp (EVar "isFixedIntHead") (EVar "tag")) (EApp (EVar "isCompareMethod") (EVar "method")))))
(DTypeSig false "isBuiltinHead" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isBuiltinHead" ((PVar "isBinop") (PVar "method") (PVar "tag")) (EIf (EVar "isBinop") (EApp (EApp (EVar "binopBuiltinHead") (EVar "method")) (EVar "tag")) (EApp (EVar "binopPrimitiveHead") (EVar "tag"))))
(DTypeSig true "builtinOperandHead" (TyFun (TyCon "Bool") (TyFun (TyCon "SiteKind") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "builtinOperandHead" ((PVar "isBinop") (PVar "site") (PVar "method") (PVar "m")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "map") (EVar "headKeyTag")) (EApp (EVar "headTyconMono") (EVar "m")))) (ELam ((PVar "head")) (ELet false (PVar "builtin") (EMatch (EVar "site") (arm (PCon "SKPredicateOp" PWild) () (EApp (EVar "isSome") (EApp (EApp (EVar "predicateScalarRoute") (EVar "method")) (EVar "m")))) (arm PWild () (EApp (EApp (EApp (EVar "isBuiltinHead") (EVar "isBinop")) (EVar "method")) (EVar "head")))) (EIf (EVar "builtin") (EApp (EVar "Some") (EVar "head")) (EVar "None"))))))
(DTypeSig false "stampOpRouteVal" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "Route")))))))))
(DFunDef false "stampOpRouteVal" ((PVar "sx") (PVar "isBinop") (PVar "encl") (PVar "useScope") (PVar "method") (PVar "operandMono") (PVar "tag")) (EBlock (DoLet false false (PVar "isBuiltin") (EApp (EApp (EApp (EVar "isBuiltinHead") (EVar "isBinop")) (EVar "method")) (EVar "tag"))) (DoExpr (EIf (EVar "isBuiltin") (EIf (EBinOp "&&" (EVar "isBinop") (EApp (EVar "isCompareMethod") (EVar "method"))) (EApp (EVar "RScalar") (EIf (EApp (EVar "isTaggedFixedHead") (EVar "tag")) (ELit (LString "Int")) (EVar "tag"))) (EVar "RNone")) (EBlock (DoLet false false (PTuple (PVar "siteKey") (PVar "selected")) (EApp (EApp (EApp (EVar "keyForSite") (EVar "sx")) (EVar "method")) (EListLit (EVar "operandMono")))) (DoLet false false (PVar "dictMethod") (EIf (EVar "isBinop") (EIf (EApp (EApp (EApp (EVar "ieDefinesReqMethodAt") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "method")) (EApp (EVar "headTyconMono") (EVar "operandMono"))) (EVar "method") (EApp (EVar "innerDefaultMethod") (EVar "method"))) (EVar "method"))) (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplDictRoutesForEncl") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "dictMethod")) (EVar "tag")) (EVar "operandMono")) (EListLit (EVar "operandMono")))) (DoExpr (EMatch (EVar "siteKey") (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "reqs")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "method")) (EVar "selected")) (EVar "encl")) (EVar "useScope")) (EListLit (EVar "operandMono"))))) (arm (PCon "None") () (EVar "RNone")))))))))
(DTypeSig false "stampPredicateOpRouteVal" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "ClassPredicate") (TyCon "Route"))))))))
(DFunDef false "stampPredicateOpRouteVal" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "method") (PVar "operandMono") (PVar "predicate")) (EMatch (EApp (EApp (EVar "predicateScalarRoute") (EVar "method")) (EVar "operandMono")) (arm (PCon "Some" (PVar "route")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTArithmetic")) (EVar "predicate")) (EVar "useScope")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "None")) (EApp (EVar "Some") (EVar "route"))) (EListLit))) (DoExpr (EVar "route")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoLet false false (PVar "goals") (EFieldAccess (EVar "predicate") "predicateArguments")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EFieldAccess (EVar "predicate") "predicateInterface")) (EVar "goals")) (arm (PCon "Some" (PAs "row" (PCon "ImplRow" PWild PWild (PVar "selectedIface") PWild PWild PWild PWild))) () (EBlock (DoLet false false (PVar "reqs") (EApp (EApp (EApp (EApp (EApp (EVar "implDictRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))) (DoLet false false (PVar "key") (EApp (EVar "rowRouteKey") (EVar "row"))) (DoLet false false (PVar "route") (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "reqs")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "method")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTArithmetic")) (EVar "predicate")) (EVar "useScope")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EVar "Some") (EVar "selectedIface"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EListLit)) (EListLit)))) (EVar "reqs"))) (DoExpr (EVar "route")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "route") (EVar "RNone")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTArithmetic")) (EVar "predicate")) (EVar "useScope")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "None")) (EApp (EVar "Some") (EVar "route"))) (EListLit))) (DoExpr (EVar "route"))))))))))
(DTypeSig false "predicateScalarRoute" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "predicateScalarRoute" ((PVar "method") (PVar "operandMono")) (EMatch (EApp (EVar "arithmeticTag") (EVar "operandMono")) (arm (PCon "Some" (PLit (LString "Int"))) () (EApp (EVar "Some") (EApp (EVar "RScalar") (ELit (LString "Int"))))) (arm (PCon "Some" (PLit (LString "Float"))) () (EApp (EVar "Some") (EApp (EVar "RScalar") (ELit (LString "Float"))))) (arm (PCon "Some" (PVar "scalar")) () (EIf (EBinOp "==" (EVar "method") (ELit (LString "negate"))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "RScalar") (EVar "scalar"))))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "innerDefaultMethod" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "innerDefaultMethod" ((PVar "m")) (EIf (EApp (EApp (EVar "contains") (EVar "m")) (EListLit (ELit (LString "lt")) (ELit (LString "gt")) (ELit (LString "lte")) (ELit (LString "gte")) (ELit (LString "min")) (ELit (LString "max")))) (ELit (LString "compare")) (EVar "m")))
(DTypeSig false "isCompareMethod" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCompareMethod" ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EListLit (ELit (LString "eq")) (ELit (LString "lt")) (ELit (LString "gt")) (ELit (LString "lte")) (ELit (LString "gte")))))
(DTypeSig false "keyForSite" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))))
(DFunDef false "keyForSite" ((PVar "sx") (PVar "name") (PVar "goals")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoLet false false (PVar "selected") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByMethod") (EVar "sx")) (EVar "env")) (EVar "name")) (EVar "goals"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "rowRouteKey")) (EVar "selected")) (EVar "selected")))))
(DTypeSig true "rowRouteKey" (TyFun (TyCon "ImplRow") (TyCon "String")))
(DFunDef false "rowRouteKey" ((PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") PWild PWild PWild)) (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")) (EVar "tys")) (EVar "None")))
(DTypeSig true "goalHeadCon" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "goalHeadCon" ((PCons (PVar "g") PWild)) (EApp (EVar "headTyconMono") (EVar "g")))
(DFunDef false "goalHeadCon" ((PList)) (EVar "None"))
(DTypeSig false "pickMostSpecificEntry" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyApp (TyCon "Option") (TyCon "KeyEntry"))))))))
(DFunDef false "pickMostSpecificEntry" ((PVar "sx") (PVar "env") (PVar "iface") (PVar "goals") (PVar "entries")) (EBlock (DoLet false false (PVar "best") (EApp (EApp (EVar "findMostSpecificEntry") (EVar "entries")) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteSelection") (EVar "sx")) (EVar "env")) (EVar "iface")) (EVar "goals")) (EVar "entries")) (EVar "best"))) (DoExpr (EMatch (ETuple (EVar "best") (EVar "entries")) (arm (POr (PTuple (PCon "Some" PWild) PWild) (PTuple (PCon "None") (PList))) () (EVar "best")) (arm (PTuple (PCon "None") (PCons (PVar "e") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportAmbiguousOverlap") (EVar "sx")) (EVar "goals")) (EVar "entries"))) (DoExpr (EApp (EVar "Some") (EVar "e")))))))))
(DTypeSig false "noteSelection" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyFun (TyApp (TyCon "Option") (TyCon "KeyEntry")) (TyCon "Unit"))))))))
(DFunDef false "noteSelection" ((PVar "sx") (PVar "env") (PVar "iface") (PVar "goals") (PVar "entries") (PVar "best")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph") "trace") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "sink")) () (EMatch (ETuple (EFieldAccess (EVar "sink") "tsDispatch") (EVar "iface")) (arm (PTuple (PCon "Some" (PVar "trace")) (PCon "Some" (PVar "named"))) () (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "notes") (EFieldAccess (EFieldAccess (EVar "trace") "dtSelections") "value")) (DoLet false false (PVar "note") (ERecordCreate "SelectionNote" ((fa "snIface" (EVar "named")) (fa "snArgs" (EVar "goals")) (fa "snCandidates" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EApp (EApp (EVar "ieRowOfEntry") (EVar "env")) (EApp (EVar "Some") (EVar "entry"))))) (EVar "entries"))) (fa "snChosen" (EApp (EApp (EVar "ieRowOfEntry") (EVar "env")) (EVar "best")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "trace") "dtSelections")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EBinOp "::" (EVar "note") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "notes"))))) (EVar "notes")))))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "reportAmbiguousOverlap" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyCon "Unit")))))
(DFunDef false "reportAmbiguousOverlap" ((PVar "sx") (PVar "goals") (PVar "cands")) (EMatch (EApp (EVar "candsOneIface") (EVar "cands")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "iface")) () (EApp (EApp (EApp (EApp (EVar "reportOverlapForIface") (EVar "sx")) (EVar "iface")) (EVar "goals")) (EVar "cands")))))
(DTypeSig false "reportOverlapForIface" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyCon "Unit"))))))
(DFunDef false "reportOverlapForIface" ((PVar "sx") (PVar "iface") (PVar "goals") (PVar "cands")) (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "Some") (EApp (EApp (EVar "AmbiguousGoal") (EVar "iface")) (EVar "goals")))) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "ambiguousOverlapMsg") (EVar "iface")) (EApp (EApp (EVar "typesHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals"))) (EVar "cands"))))
(DTypeSig true "goalsClosed" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "goalsClosed" ((PVar "mctx") (PVar "goals")) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "goals"))))
(DTypeSig false "candsOneIface" (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "candsOneIface" ((PList)) (EVar "None"))
(DFunDef false "candsOneIface" ((PCons (PCon "KeyEntry" PWild PWild PWild PWild (PVar "ifn") PWild PWild PWild) (PVar "rest"))) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "keyEntryIface") (EVar "e")) (EVar "ifn")))) (EVar "rest")) (EApp (EVar "Some") (EVar "ifn")) (EVar "None")))
(DTypeSig false "findMostSpecificEntry" (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyApp (TyCon "Option") (TyCon "KeyEntry")))))
(DFunDef false "findMostSpecificEntry" ((PList) PWild) (EVar "None"))
(DFunDef false "findMostSpecificEntry" ((PCons (PVar "c") (PVar "cs")) (PVar "all")) (EIf (EApp (EApp (EVar "entryCoversAllOthers") (EVar "c")) (EDictApp "all")) (EApp (EVar "Some") (EVar "c")) (EIf (EVar "otherwise") (EApp (EApp (EVar "findMostSpecificEntry") (EVar "cs")) (EDictApp "all")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "entryCoversAllOthers" (TyFun (TyCon "KeyEntry") (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyCon "Bool"))))
(DFunDef false "entryCoversAllOthers" ((PVar "cand") (PVar "all")) (EApp (EApp (EVar "allList") (EApp (EVar "entryCovers") (EVar "cand"))) (EDictApp "all")))
(DTypeSig false "entryCovers" (TyFun (TyCon "KeyEntry") (TyFun (TyCon "KeyEntry") (TyCon "Bool"))))
(DFunDef false "entryCovers" ((PCon "KeyEntry" PWild PWild PWild PWild PWild (PVar "candTys") PWild PWild) (PCon "KeyEntry" PWild PWild PWild PWild PWild (PVar "otherTys") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "tyHeadEqV") (EVar "candTys")) (EVar "otherTys")) (EApp (EApp (EVar "tyStrictlyMoreSpecificV") (EVar "candTys")) (EVar "otherTys"))))
(DTypeSig true "ieSelectRowByIface" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))))
(DFunDef false "ieSelectRowByIface" ((PVar "sx") (PVar "env") (PVar "iface") (PVar "goals")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectableHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals"))) (ELam ((PVar "head")) (EApp (EApp (EVar "ieRowOfEntry") (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "pickMostSpecificEntry") (EVar "sx")) (EVar "env")) (EApp (EVar "Some") (EVar "iface"))) (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "ieCandidatesForIface") (EVar "env")) (EVar "head")) (EVar "iface")) (EVar "goals")))))))
(DTypeSig true "selectableHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "HeadKey"))))))
(DFunDef false "selectableHead" ((PVar "mctx") (PVar "goals")) (EMatch (EApp (EVar "goalHeadCon") (EVar "goals")) (arm (PCon "Some" (PVar "hk")) () (EApp (EVar "Some") (EApp (EVar "Some") (EVar "hk")))) (arm (PCon "None") ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "allList") (EVar "isBareTyvarMono")) (EVar "goals"))) (EApp (EApp (EVar "allVarsQuantified") (EVar "mctx")) (EVar "goals"))))) (EApp (EVar "Some") (EVar "None"))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "allVarsQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "allVarsQuantified" ((PVar "mctx") (PVar "goals")) (EApp (EApp (EVar "allList") (ELam ((PVar "i")) (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value"))))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "goals"))))
(DTypeSig false "ieSelectRowByMethod" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))))
(DFunDef false "ieSelectRowByMethod" ((PVar "sx") (PVar "env") (PVar "name") (PVar "goals")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectableHead") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals"))) (ELam ((PVar "head")) (ELet false (PVar "admitted") (EApp (EApp (EVar "methodAdmissionHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EApp (EApp (EVar "ieRowOfEntry") (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "pickMostSpecificEntry") (EVar "sx")) (EVar "env")) (EApp (EVar "admittedAlone") (EVar "admitted"))) (EVar "goals")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ieCandidatesForMethod") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "env")) (EVar "head")) (EApp (EApp (EVar "originMethodName") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name"))) (EVar "admitted")) (EVar "goals"))))))))
(DTypeSig false "admittedAlone" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyApp (TyCon "Option") (TyCon "IfaceRef"))))
(DFunDef false "admittedAlone" ((PCon "Some" (PList (PVar "iface")))) (EApp (EVar "Some") (EVar "iface")))
(DFunDef false "admittedAlone" (PWild) (EVar "None"))
(DTypeSig true "selectedRowReqMatch" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require"))))))))
(DFunDef false "selectedRowReqMatch" ((PVar "mctx") (PVar "goals") (PCon "ImplRow" PWild PWild PWild (PVar "itys") (PVar "reqs") PWild PWild)) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EVar "mctx")) (EVar "itys")) (EVar "goals")) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EVar "Some") (ETuple (EVar "subst") (EVar "reqs")))) (arm (POr (PCon "HeadShapeDiffers") (PCon "HeadRowsDiffer")) () (EVar "None"))))
(DTypeSig true "openRowReqMatch" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require"))))))))
(DFunDef false "openRowReqMatch" ((PVar "mctx") (PVar "goals") (PAs "row" (PCon "ImplRow" PWild PWild PWild (PVar "itys") (PVar "reqs") PWild PWild))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "rowTakesGoal") (EVar "goals")) (EVar "row"))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple PWild (PVar "headSig") (PVar "heads")) (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "itys"))) (DoLet false false (PVar "headIds") (EApp (EApp (EMethodRef "map") (EVar "effvarIdOf")) (EFieldAccess (EVar "headSig") "svRows"))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "head") (PVar "goal"))) (EApp (EApp (EApp (EApp (EVar "rowsAgree") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "headIds")) (EVar "head")) (EVar "goal")))) (EApp (EApp (EVar "zip") (EVar "heads")) (EVar "goals")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "binds")) (ETuple (EBinOp "++" (EApp (EVar "headRowBindings") (EVar "headSig")) (EVar "binds")) (EVar "reqs")))) (EApp (EApp (EApp (EVar "positionBindings") (EVar "itys")) (EVar "goals")) (EListLit))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "headScopeAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "HeadScope")))))
(DFunDef false "headScopeAt" ((PVar "mctx") (PVar "tys") (PVar "goals")) (EMatch (EApp (EApp (EVar "matchTyMonos") (EVar "tys")) (EVar "goals")) (arm (PCon "None") () (EVar "HeadShapeDiffers")) (arm (PCon "Some" (PVar "subst")) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "tyWritesRow")) (EVar "tys"))) (EApp (EVar "HeadHolds") (EVar "subst")) (EMatch (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "tys")) (arm (PTuple PWild (PVar "headSig") (PVar "heads")) () (EBlock (DoLet false false (PVar "headIds") (EApp (EApp (EMethodRef "map") (EVar "effvarIdOf")) (EFieldAccess (EVar "headSig") "svRows"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EApp (EApp (EApp (EVar "rowsAgree") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "headIds")) (EApp (EVar "fst") (EVar "p"))) (EApp (EVar "snd") (EVar "p"))))) (EApp (EApp (EVar "zip") (EVar "heads")) (EVar "goals"))) (EApp (EVar "HeadHolds") (EBinOp "++" (EApp (EVar "headRowBindings") (EVar "headSig")) (EVar "subst"))) (EVar "HeadRowsDiffer"))))))))))
(DTypeSig false "headRowBindings" (TyFun (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))
(DFunDef false "headRowBindings" ((PVar "headSig")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "fst") (EVar "r")) (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "r")))))))) (EFieldAccess (EVar "headSig") "svRows")))
(DTypeSig false "tyWritesRow" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "tyWritesRow" ((PCon "TyFun" PWild PWild)) (EVar "True"))
(DFunDef false "tyWritesRow" ((PCon "TyEffect" PWild PWild PWild)) (EVar "True"))
(DFunDef false "tyWritesRow" ((PCon "TyRow" PWild PWild PWild)) (EVar "True"))
(DFunDef false "tyWritesRow" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "tyWritesRow") (EVar "a")) (EApp (EVar "tyWritesRow") (EVar "b"))))
(DFunDef false "tyWritesRow" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EVar "tyWritesRow")) (EVar "ts")))
(DFunDef false "tyWritesRow" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "tyWritesRow") (EVar "t")))
(DFunDef false "tyWritesRow" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyWritesRow") (EVar "t")))
(DFunDef false "tyWritesRow" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyWritesRow") (EVar "t")))
(DFunDef false "tyWritesRow" ((PCon "TyVar" PWild)) (EVar "False"))
(DFunDef false "tyWritesRow" ((PRec "TyCon" ((rf "tyConName" PWild)) false)) (EVar "False"))
(DFunDef false "tyWritesRow" ((PCon "TyAuth" PWild PWild)) (EVar "False"))
(DTypeSig false "rowsAgree" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))))
(DFunDef false "rowsAgree" ((PVar "gctx") (PVar "headIds") (PVar "head0") (PVar "goal0")) (ELetGroup ((lgb "go" (clause ((PVar "head") (PVar "goal")) (EMatch (EApp (EVar "peelQual") (EVar "head")) (arm (PCon "TApp" (PVar "h1") (PVar "h2")) () (EMatch (EApp (EVar "peelQual") (EVar "goal")) (arm (PCon "TApp" (PVar "g1") (PVar "g2")) () (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "h1")) (EVar "g1")) (EApp (EApp (EVar "go") (EVar "h2")) (EVar "g2")))) (arm PWild () (EVar "True")))) (arm (PCon "TFun" (PVar "h1") (PVar "hr") (PVar "h2")) () (EMatch (EApp (EVar "peelQual") (EVar "goal")) (arm (PCon "TFun" (PVar "g1") (PVar "gr") (PVar "g2")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "go") (EVar "h1")) (EVar "g1")) (EApp (EApp (EApp (EApp (EVar "headRowTakes") (EVar "gctx")) (EVar "headIds")) (EVar "hr")) (EVar "gr"))) (EApp (EApp (EVar "go") (EVar "h2")) (EVar "g2")))) (arm PWild () (EVar "True")))) (arm (PCon "TEff" (PVar "hr")) () (EMatch (EApp (EVar "peelQual") (EVar "goal")) (arm (PCon "TEff" (PVar "gr")) () (EApp (EApp (EApp (EApp (EVar "headRowTakes") (EVar "gctx")) (EVar "headIds")) (EVar "hr")) (EVar "gr"))) (arm PWild () (EVar "True")))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild) (PCon "TQual" PWild PWild)) () (EVar "True")))))) (EApp (EApp (EVar "go") (EVar "head0")) (EVar "goal0"))))
(DTypeSig false "headRowTakes" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))))
(DFunDef false "headRowTakes" ((PVar "gctx") (PVar "headIds") (PVar "headRow") (PVar "goalRow")) (EBlock (DoLet false false (PTuple (PVar "hAtoms") (PVar "hTails")) (EApp (EVar "rowFlat") (EVar "headRow"))) (DoLet false false (PTuple (PVar "gAtoms") (PVar "gTails")) (EApp (EVar "rowFlat") (EVar "goalRow"))) (DoExpr (EMatch (EVar "hTails") (arm (PList (PVar "cell")) ((GBool (EApp (EApp (EVar "containsI") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "headIds")))) (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "hAtoms")) (EVar "gAtoms"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "ELink") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EApp (EApp (EVar "rowOfMembers") (EVar "gctx")) (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "gAtoms")) (EVar "hAtoms"))) (EVar "gTails"))))) (DoExpr (EVar "True"))) (EVar "False"))) (arm PWild () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "t")) (EApp (EApp (EVar "containsI") (EApp (EVar "effvarId") (EVar "t"))) (EVar "headIds")))) (EVar "hTails"))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "hAtoms")) (EVar "gAtoms")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EVar "gAtoms")) (EVar "hAtoms")))) (EBinOp "==" (EApp (EVar "listLen") (EVar "hTails")) (EApp (EVar "listLen") (EVar "gTails")))) (EApp (EApp (EVar "allList") (ELam ((PVar "t")) (EApp (EApp (EVar "anyList") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "effvarId") (EVar "t")) (EApp (EVar "effvarId") (EVar "u"))))) (EVar "gTails")))) (EVar "hTails"))))))))
(DTypeSig true "reportHeadRowsDiffer" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "reportHeadRowsDiffer" ((PVar "sx") (PVar "iface") (PVar "tys") (PVar "goals")) (EMatch (EApp (EApp (EVar "implHeadScope") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys")) (arm (PTuple PWild PWild (PVar "heads")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TEffectLeak")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "instanceRowsDifferMsg") (EFieldAccess (EVar "iface") "irName")) (EVar "heads")) (EVar "goals"))))))
(DTypeSig true "reportHeadDiffers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "reportHeadDiffers" ((PVar "sx") (PVar "iface") (PVar "tys") (PVar "goals")) (EMatch (EApp (EApp (EVar "implHeadScope") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys")) (arm (PTuple PWild PWild (PVar "heads")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TEffectLeak")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "instanceHeadDiffersMsg") (EFieldAccess (EVar "iface") "irName")) (EVar "heads")) (EVar "goals"))))))
(DTypeSig false "headQualifierDebts" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "QualifierDebt")))))))
(DFunDef false "headQualifierDebts" ((PVar "mctx") (PVar "tys") (PVar "subst") (PVar "goals")) (EIf (EApp (EApp (EVar "anyList") (EVar "monoHasQualifier")) (EVar "goals")) (EApp (EApp (EVar "qualifierDebtsOf") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqTyToMono") (EVar "mctx")) (EVar "subst"))) (EVar "tys"))) (EVar "goals")) (EListLit)))
(DTypeSig true "reportHeadQualifiers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "reportHeadQualifiers" ((PVar "sx") (PVar "iface") (PVar "tys") (PVar "subst") (PVar "goals")) (EBlock (DoLet false false (PVar "debts") (EApp (EApp (EApp (EApp (EVar "headQualifierDebts") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys")) (EVar "subst")) (EVar "goals"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "allList") (EVar "qualifierDebtHolds")) (EVar "debts"))) (EBlock (DoLet false false (PTuple PWild PWild (PVar "heads")) (EApp (EApp (EVar "implHeadScope") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "TAuthority")) (EFieldAccess (EVar "sx") "sxSite")) (EApp (EApp (EApp (EVar "instanceQualifiersDifferMsg") (EFieldAccess (EVar "iface") "irName")) (EVar "heads")) (EVar "goals"))))) (ELit LUnit)))))
(DTypeSig true "settleGoalQualifiers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "settleGoalQualifiers" ((PVar "sx") (PVar "scope") (PVar "iface") (PVar "goals")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settleQualifiersWithin") (EVar "sx")) (EVar "scope")) (EApp (EVar "noGoalsMet") (ELit LUnit))) (EVar "selectionDepth")) (EVar "iface")) (EVar "goals")))
(DTypeSig false "settleQualifiersWithin" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "GoalsMet") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "settleQualifiersWithin" ((PVar "sx") (PVar "scope") (PVar "met") (PVar "depth") (PVar "iface") (PVar "goals")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "monoHasAuthority")) (EVar "goals")))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "firstMeeting") (EVar "met")) (EVar "depth")) (EVar "iface")) (EVar "goals")))) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "contextVectorsAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")) (EVar "scope")) (arm (PList) () (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "settleRowQualifiers") (EVar "sx")) (EVar "scope")) (EVar "met")) (EVar "depth")) (EVar "goals"))) (EVar "rows"))) (arm PWild ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "statedAsItStands") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")) (EVar "scope"))) (EApp (EApp (EVar "anyList") (EApp (EVar "rowTypesMatch") (EVar "goals"))) (EVar "rows"))))) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "settleRowQualifiers") (EVar "sx")) (EVar "scope")) (EVar "met")) (EVar "depth")) (EVar "goals"))) (EVar "rows"))) (arm (PList (PVar "given")) () (EApp (EApp (EVar "wantQualifierDebts") (EVar "sx")) (EApp (EApp (EVar "qualifierDebtsOf") (EVar "given")) (EVar "goals")))) (arm PWild () (ELit LUnit))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "settleRowQualifiers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "GoalsMet") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))))
(DFunDef false "settleRowQualifiers" ((PVar "sx") (PVar "scope") (PVar "met") (PVar "depth") (PVar "goals") (PVar "row")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PVar "heads") (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row"))) (DoLet false false (PVar "rigidIds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EVar "goals")) (EVar "heads")) (arm (PCon "Some" (PVar "unifier")) () (EBlock (DoExpr (EApp (EApp (EVar "wantQualifierDebts") (EVar "sx")) (EApp (EApp (EApp (EVar "qualifierDebtsThrough") (EVar "unifier")) (EVar "heads")) (EVar "goals")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "iface") (PVar "vec"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settleQualifiersWithin") (EVar "sx")) (EVar "scope")) (EVar "met")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "iface")) (EVar "vec")))) (EApp (EApp (EApp (EVar "rowFollowUps") (EVar "sx")) (EVar "row")) (EVar "goals")))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "undecidedGoals" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "undecidedGoals" ((PVar "sx") (PVar "scope") (PVar "iface0") (PVar "goals0")) (ELetGroup ((lgb "met" (clause () (EApp (EVar "noGoalsMet") (ELit LUnit)))) (lgb "go" (clause ((PVar "depth") (PVar "iface") (PVar "goals")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "goalVectorClosed") (EVar "goals")) (EApp (EApp (EApp (EApp (EVar "answersAsItStands") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")) (EVar "scope"))) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "firstMeeting") (EVar "met")) (EVar "depth")) (EVar "iface")) (EVar "goals")))) (EListLit) (EIf (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EVar "goals") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "goalRows") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals"))) (DoLet false true (PVar "holds") (ELam ((PVar "row")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals")) (EVar "row"))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "goalIsProjection") (EVar "goals")) (EVar "rows")) (EBinOp "&&" (EApp (EVar "monoVectorClosed") (EVar "goals")) (EApp (EApp (EVar "anyList") (EApp (EVar "rowHeadMatches") (EVar "goals"))) (EVar "rows")))) (EListLit) (EMatch (EApp (EApp (EVar "filterList") (EVar "holds")) (EVar "rows")) (arm PWild ((GBool (EApp (EVar "monoVectorClosed") (EVar "goals")))) (EVar "goals")) (arm (PList) () (EVar "goals")) (arm (PVar "held") () (EBinOp "|>" (EBinOp "|>" (EVar "held") (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "rowFollowUps") (EVar "sx")) (EVar "row")) (EVar "goals"))))) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "below") (PVar "vec"))) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "below")) (EVar "vec")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "selectionDepth")) (EVar "iface0")) (EVar "goals0"))))
(DTypeSig true "selectionDepth" (TyCon "Int"))
(DFunDef false "selectionDepth" () (ELit (LInt 16)))
(DData Public "GoalsMet" () ((variant "GoalsMet" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "GoalMet"))))))) ())
(DData Public "GoalMet" () ((variant "GoalMet" (ConNamed (field "gmIface" (TyCon "IfaceRef")) (field "gmArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "gmDepth" (TyCon "Int")) (field "gmOpen" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig true "noGoalsMet" (TyFun (TyCon "Unit") (TyCon "GoalsMet")))
(DFunDef false "noGoalsMet" (PWild) (EApp (EVar "GoalsMet") (EApp (EVar "Ref") (EVar "omEmpty"))))
(DTypeSig true "firstMeeting" (TyFun (TyCon "GoalsMet") (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "firstMeeting" ((PCon "GoalsMet" (PVar "table")) (PVar "depth") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "monoSizes") (EVar "args"))))) (ELit (LString "")))) (DoLet false false (PVar "open") (EApp (EVar "openIndexIds") (EVar "args"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "table") "value")))) (DoLet false true (PVar "covers") (ELam ((PVar "entry")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "entry") "gmDepth") (EVar "depth")) (EBinOp "==" (EFieldAccess (EVar "entry") "gmOpen") (EVar "open"))) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "entry") "gmIface")) (EVar "iface"))) (EApp (EApp (EVar "walkMonosSame") (EFieldAccess (EVar "entry") "gmArgs")) (EVar "args"))))) (DoLet false false (PVar "isNew") (EApp (EVar "not") (EApp (EApp (EVar "anyListM") (EVar "covers")) (EVar "entries")))) (DoExpr (EIf (EVar "isNew") (EBlock (DoLet false false (PVar "entry") (ERecordCreate "GoalMet" ((fa "gmIface" (EVar "iface")) (fa "gmArgs" (EVar "args")) (fa "gmDepth" (EVar "depth")) (fa "gmOpen" (EVar "open"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "entry") (EVar "entries"))) (EFieldAccess (EVar "table") "value"))))) (ELit LUnit))) (DoExpr (EVar "isNew"))))
(DTypeSig true "rowFollowUps" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))))
(DFunDef false "rowFollowUps" ((PVar "sx") (PVar "row") (PVar "goals")) (EBlock (DoLet false false (PVar "reqs") (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "rs"))) () (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "requireArgs") (arm (PList) () (EVar "None")) (arm (PVar "args") () (EApp (EVar "Some") (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EFieldAccess (EVar "r") "requireHead")) (fa "irOrigin" (EFieldAccess (EVar "r") "requireOrigin")))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqTyToMono") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "args")))))))) (EVar "rs"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "supers") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "sup") (PVar "vec"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EVar "sup") (EVar "v")))) (EVar "vec")))) (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "goals")))) (DoExpr (EBinOp "++" (EVar "reqs") (EVar "supers")))))
(DTypeSig false "wantQualifierDebts" (TyFun (TyCon "SiteCtx") (TyFun (TyApp (TyCon "List") (TyCon "QualifierDebt")) (TyCon "Unit"))))
(DFunDef false "wantQualifierDebts" ((PVar "sx") (PVar "debts")) (EBlock (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAt") (EFieldAccess (EVar "sx") "sxSite")) (EFieldAccess (EVar "sx") "sxModule"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "debt")) (EIf (EApp (EVar "not") (EApp (EVar "qualifierDebtHolds") (EVar "debt"))) (EMatch (EVar "debt") (arm (PCon "QualifierTop" (PVar "q")) () (EIf (EApp (EApp (EVar "authorityOpen") (EVar "mctx")) (EVar "q")) (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "q")))) (EVar "q")) (ELit LUnit))) (arm (PCon "QualifierSame" (PVar "a") (PVar "b")) () (EIf (EBinOp "||" (EApp (EApp (EVar "authorityOpen") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "authorityOpen") (EVar "mctx")) (EVar "b"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "b")) (EVar "a")))) (ELit LUnit)))) (ELit LUnit)))) (EVar "debts")))))
(DTypeSig false "authorityOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "authorityOpen" ((PVar "mctx") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))))) (EApp (EVar "authVars") (EApp (EVar "authNorm") (EVar "q")))))
(DTypeSig true "implDictRoutesForRow" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Route"))))))))
(DFunDef false "implDictRoutesForRow" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "goals") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goals")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplReqRoutes") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "reqs")) (EApp (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "goals")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "legacyReturnReqRoutesForRow" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Mono") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Route"))))))))
(DFunDef false "legacyReturnReqRoutesForRow" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "resultMono") (PVar "row")) (EMatch (EApp (EVar "ieRowHeadTriple") (EApp (EVar "Some") (EVar "row"))) (arm (PCon "Some" (PTuple (PVar "headTy") (PVar "implTys") (PVar "reqs"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "headSubstWithParams") (EVar "headTy")) (EVar "implTys")) (EVar "resultMono")) (EListLit (EVar "resultMono"))) (arm (PCon "Some" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplReqRoutes") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "reqs")) (EApp (EApp (EApp (EVar "reqWalkSeed") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EApp (EVar "ieRowIface") (EVar "row"))) (EListLit (EVar "resultMono"))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "headSubstWithParams" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))))
(DFunDef false "headSubstWithParams" ((PVar "headTy") (PVar "implTys") (PVar "resultMono") (PVar "paramMonos")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "headSub")) (EApp (EApp (EApp (EVar "augmentWithParams") (EVar "headSub")) (EVar "implTys")) (EVar "paramMonos")))) (EApp (EApp (EVar "matchTyMono") (EVar "headTy")) (EVar "resultMono"))))
(DTypeSig false "augmentWithParams" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "augmentWithParams" ((PVar "headSub") (PVar "implTys") (PVar "paramMonos")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "implTys")) (EApp (EVar "listLen") (EVar "paramMonos"))) (EBinOp ">" (EApp (EVar "listLen") (EVar "paramMonos")) (ELit (LInt 1)))) (EMatch (EApp (EApp (EVar "matchTyMonos") (EVar "implTys")) (EVar "paramMonos")) (arm (PCon "Some" (PVar "full")) () (EApp (EApp (EVar "mergeSubstPreferConcrete") (EVar "headSub")) (EVar "full"))) (arm (PCon "None") () (EVar "headSub"))) (EIf (EVar "otherwise") (EVar "headSub") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "matchEqPairs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Mono"))) (TyCon "Bool"))))
(DFunDef false "matchEqPairs" ((PVar "_mctx") (PList)) (EVar "True"))
(DFunDef false "matchEqPairs" ((PVar "mctx") (PVar "pairs0")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EApp (EVar "rigidSigPairs") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (EVar "pairs0"))) (DoLet false false (PVar "subst") (EApp (EVar "Ref") (EListLit))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "cohOverlapGo") (EVar "subst")) (EVar "pairs")) (EApp (EApp (EVar "allList") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "matchEqMono") (EVar "subst")) (EApp (EVar "fst") (EVar "p"))) (EApp (EVar "snd") (EVar "p"))))) (EVar "pairs"))))))
(DTypeSig true "positionBindings" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "positionBindings" ((PList) (PList) (PVar "acc")) (EApp (EVar "Some") (EVar "acc")))
(DFunDef false "positionBindings" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EMatch (EApp (EApp (EVar "matchTyMono") (EVar "p")) (EVar "c")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EVar "positionBindings") (EVar "ps")) (EVar "cs")) (EBinOp "++" (EVar "acc") (EVar "s"))))))
(DFunDef false "positionBindings" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "repeatedBindings" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "repeatedBindings" ((PList) PWild) (EListLit))
(DFunDef false "repeatedBindings" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "seen")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "k")) (EVar "seen")) (arm (PCon "Some" (PVar "first")) () (EBinOp "::" (ETuple (EVar "first") (EVar "v")) (EApp (EApp (EVar "repeatedBindings") (EVar "rest")) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EVar "repeatedBindings") (EVar "rest")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EVar "seen"))))))
(DTypeSig true "entail" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "EntailKind") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "entail" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") (PVar "kind")) (EBlock (DoLet false false (PVar "goal") (EApp (EApp (EApp (EApp (EVar "goalOfKind") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EVar "m")) (EVar "kind"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "entailAssum") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal")) (EVar "useScope")) (arm (PCon "Some" (PVar "given")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteAssumption") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "useScope")) (EVar "given"))) (DoLet false false (PVar "route") (EApp (EApp (EApp (EVar "givenEntryRoute") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "given")) (ELam ((PVar "dname")) (EApp (EApp (EVar "entailAssumRoute") (EVar "dname")) (EVar "kind"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericEntailment") (EVar "sx")) (EVar "kind")) (EVar "useScope")) (EVar "None")) (EVar "route")) (EListLit))) (DoExpr (ETuple (EVar "route") (EListLit))))) (arm (PCon "None") () (EMatch (EApp (EVar "headTyconMono") (EVar "m")) (arm (PCon "Some" (PVar "hk")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entailInst") (EVar "sx")) (EVar "name")) (EVar "m")) (EVar "encl")) (EVar "useScope")) (EApp (EVar "headKeyTag") (EVar "hk"))) (EVar "kind"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entailOpenHead") (EVar "sx")) (EVar "name")) (EVar "goal")) (EVar "encl")) (EVar "useScope")) (EVar "kind")) (arm (PCon "Some" (PVar "result")) () (EVar "result")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "route") (EApp (EApp (EApp (EApp (EApp (EVar "entailFallback") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "kind"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericEntailment") (EVar "sx")) (EVar "kind")) (EVar "useScope")) (EVar "None")) (EVar "route")) (EListLit))) (DoExpr (ETuple (EVar "route") (EListLit)))))))))))))
(DTypeSig false "entailOpenHead" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "ClassPredicate")) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "EntailKind") (TyApp (TyCon "Option") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route")))))))))))
(DFunDef false "entailOpenHead" ((PVar "_sx") PWild (PCon "None") PWild PWild PWild) (EVar "None"))
(DFunDef false "entailOpenHead" ((PVar "sx") (PVar "name") (PCon "Some" (PVar "goal")) (PVar "encl") (PVar "useScope") (PVar "kind")) (ELet false (PVar "goals") (EFieldAccess (EVar "goal") "predicateArguments") (ELet false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EFieldAccess (EVar "goal") "predicateInterface")) (EVar "goals"))) (EApp (EApp (EApp (EVar "determinedGoalInstance") (EFieldAccess (EVar "sx") "sxModule")) (EFieldAccess (EVar "goal") "predicateInterface")) (EVar "goals")))) (ELam ((PVar "row")) (EMatch (EVar "kind") (arm (PCon "EKNestedTop" PWild PWild (PVar "walk") PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nestedRowRoute") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "goals")) (EVar "walk")) (EVar "row")) (EListLit)))) (EApp (EVar "head") (EVar "goals")))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowSiteRoutes") (EVar "sx")) (EVar "name")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))))))))))
(DTypeSig false "rowSiteRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "rowSiteRoutes" ((PVar "sx") (PVar "name") (PVar "encl") (PVar "useScope") (PVar "goals") (PVar "row")) (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EVar "goals"))) (EApp (EApp (EApp (EApp (EApp (EVar "implDictRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))))
(DTypeSig false "noteNumericEntailment" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "EntailKind") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "Option") (TyCon "IfaceRef")) (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Unit"))))))))
(DFunDef false "noteNumericEntailment" ((PVar "sx") (PCon "EKNumReturn" (PVar "predicate") PWild PWild (PVar "origin")) (PVar "scope") (PVar "selected") (PVar "route") (PVar "prereqs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTReturn")) (EVar "predicate")) (EVar "scope")) (EVar "origin")) (EVar "selected")) (EApp (EVar "Some") (EVar "route"))) (EVar "prereqs")))
(DFunDef false "noteNumericEntailment" ((PVar "sx") (PCon "EKPredicateOp" PWild (PVar "predicate")) (PVar "scope") (PVar "selected") (PVar "route") (PVar "prereqs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericPredicateTrace") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "NPTArithmetic")) (EVar "predicate")) (EVar "scope")) (EFieldAccess (EVar "sx") "sxSite")) (EVar "selected")) (EApp (EVar "Some") (EVar "route"))) (EVar "prereqs")))
(DFunDef false "noteNumericEntailment" ((PVar "_sx") PWild PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "entailAssum" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "ClassPredicate")) (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "GivenEntry"))))))
(DFunDef false "entailAssum" ((PVar "mctx") (PVar "goal") (PVar "useScope")) (EApp (EApp (EVar "$core.andThen") (EVar "goal")) (ELam ((PVar "p")) (EApp (EApp (EApp (EApp (EVar "givenFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "p") "predicateInterface")) (EFieldAccess (EVar "p") "predicateArguments")) (EVar "useScope")))))
(DTypeSig false "goalOfKind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "EntailKind") (TyApp (TyCon "Option") (TyCon "ClassPredicate")))))))
(DFunDef false "goalOfKind" ((PVar "mctx") (PVar "name") PWild (PCon "EKReturn" (PVar "fullMono") PWild)) (EApp (EApp (EApp (EApp (EVar "occurrenceGoalOf") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EListLit)))
(DFunDef false "goalOfKind" ((PVar "mctx") (PVar "name") PWild (PCon "EKArg" (PVar "fullMono") (PVar "omitted"))) (EApp (EApp (EApp (EApp (EVar "occurrenceGoalOf") (EVar "mctx")) (EVar "name")) (EVar "fullMono")) (EVar "omitted")))
(DFunDef false "goalOfKind" ((PVar "_mctx") PWild PWild (PCon "EKNumReturn" (PVar "predicate") PWild PWild PWild)) (EApp (EVar "Some") (EVar "predicate")))
(DFunDef false "goalOfKind" ((PVar "_mctx") PWild PWild (PCon "EKPredicateOp" PWild (PVar "predicate"))) (EApp (EVar "Some") (EVar "predicate")))
(DFunDef false "goalOfKind" ((PVar "mctx") (PVar "name") (PVar "m") (PCon "EKOp" PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EApp (EApp (EVar "builtinIfaceRef") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "c"))) (fa "predicateArguments" (EListLit (EVar "m"))))))) (EApp (EVar "builtinClassOfMethod") (EVar "name"))))
(DFunDef false "goalOfKind" ((PVar "_mctx") PWild (PVar "m") (PCon "EKNestedTop" (PVar "iface") PWild PWild (PVar "rest"))) (EApp (EVar "Some") (ERecordCreate "ClassPredicate" ((fa "predicateInterface" (EVar "iface")) (fa "predicateArguments" (EBinOp "::" (EVar "m") (EVar "rest")))))))
(DTypeSig false "entailAssumRoute" (TyFun (TyCon "String") (TyFun (TyCon "EntailKind") (TyCon "Route"))))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKReturn" PWild (PVar "isRp"))) (EIf (EVar "isRp") (EApp (EVar "RDictFwd") (EVar "dname")) (EApp (EVar "RDict") (EVar "dname"))))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKNumReturn" PWild PWild (PVar "isRp") PWild)) (EIf (EVar "isRp") (EApp (EVar "RDictFwd") (EVar "dname")) (EApp (EVar "RDict") (EVar "dname"))))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKNestedTop" PWild PWild PWild PWild)) (EApp (EVar "RDict") (EVar "dname")))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKArg" PWild PWild)) (EApp (EVar "RDict") (EVar "dname")))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKOp" PWild)) (EApp (EVar "RDict") (EVar "dname")))
(DFunDef false "entailAssumRoute" ((PVar "dname") (PCon "EKPredicateOp" PWild PWild)) (EApp (EVar "RDict") (EVar "dname")))
(DTypeSig false "selectReturnRow" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))))
(DFunDef false "selectReturnRow" ((PVar "sx") (PVar "env") (PVar "name") (PVar "goals")) (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByMethod") (EVar "sx")) (EVar "env")) (EVar "name")) (EVar "goals")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Some") (EVar "row"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodIfaceHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name"))) (ELam ((PVar "iface")) (EApp (EApp (EApp (EVar "determinedGoalInstance") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")))))))
(DTypeSig true "determinedGoalInstance" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "ImplRow"))))))
(DFunDef false "determinedGoalInstance" ((PVar "_mctx") PWild (PList)) (EVar "None"))
(DFunDef false "determinedGoalInstance" ((PVar "mctx") (PVar "iface") (PCons (PVar "first") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "first")) (arm (PCon "TVar" (PVar "cell")) () (EBlock (DoLet false false (PVar "goals") (EBinOp "::" (EVar "first") (EVar "rest"))) (DoLet false false (PVar "filed") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "tyvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "determinedRowsRef") "value")))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EDictApp "find") (EApp (EApp (EVar "determinedEntryAnswers") (EVar "iface")) (EVar "goals"))) (EVar "filed")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "entailInst" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "String") (TyFun (TyCon "EntailKind") (TyTuple (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route")))))))))))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") PWild (PCon "EKReturn" (PVar "fullMono") PWild)) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ifaceParamMonos") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EVar "fullMono")) (arm (PCon "Some" (PVar "goals")) () (EMatch (EApp (EApp (EApp (EApp (EVar "selectReturnRow") (EVar "sx")) (EVar "env")) (EVar "name")) (EVar "goals")) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "routeKey") (EApp (EVar "rowRouteKey") (EVar "row"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EApp (EVar "implDictRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EVar "routeKey")) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EVar "goals"))) (EVar "routes"))))) (arm (PCon "None") () (ETuple (EVar "RNone") (EListLit))))) (arm (PCon "None") ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "methodEntryHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name"))))) (ETuple (EVar "RNone") (EListLit))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByMethod") (EVar "sx")) (EVar "env")) (EVar "name")) (EListLit (EVar "m"))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "routeKey") (EApp (EVar "rowRouteKey") (EVar "row"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EApp (EVar "legacyReturnReqRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "row"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EVar "routeKey")) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EListLit (EVar "m")))) (EVar "routes"))))) (arm (PCon "None") () (ETuple (EVar "RNone") (EListLit)))))))))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "_m") (PVar "encl") (PVar "useScope") PWild (PAs "kind" (PCon "EKNumReturn" (PVar "predicate") PWild PWild PWild))) (EBlock (DoLet false false (PVar "goals") (EFieldAccess (EVar "predicate") "predicateArguments")) (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EFieldAccess (EVar "predicate") "predicateInterface")) (EVar "goals")) (arm (PCon "Some" (PAs "row" (PCon "ImplRow" PWild PWild (PVar "selectedIface") PWild PWild PWild PWild))) () (EBlock (DoLet false false (PVar "sups") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EApp (EVar "Some") (EVar "row"))) (EVar "encl")) (EVar "useScope")) (EVar "goals"))) (DoLet false false (PVar "route") (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EListLit)) (EVar "sups"))) (DoLet false false (PVar "routes") (EApp (EApp (EApp (EApp (EApp (EVar "implDictRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericEntailment") (EVar "sx")) (EVar "kind")) (EVar "useScope")) (EApp (EVar "Some") (EVar "selectedIface"))) (EVar "route")) (EVar "routes"))) (DoExpr (ETuple (EVar "route") (EVar "routes"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteNumericEntailment") (EVar "sx")) (EVar "kind")) (EVar "useScope")) (EVar "None")) (EVar "RNone")) (EListLit))) (DoExpr (ETuple (EVar "RNone") (EListLit)))))))))
(DFunDef false "entailInst" ((PVar "sx") PWild (PVar "m") (PVar "encl") (PVar "useScope") PWild (PCon "EKNestedTop" (PVar "iface") PWild (PVar "walk") (PVar "rest"))) (EBlock (DoLet false false (PVar "goals") (EBinOp "::" (EVar "m") (EVar "rest"))) (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EVar "env")) (EVar "iface")) (EVar "goals")) (arm (PCon "Some" (PVar "row")) () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nestedRowRoute") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "goals")) (EVar "walk")) (EVar "row")) (EListLit))) (arm (PCon "None") () (ETuple (EVar "RNone") (EListLit)))))))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") (PVar "tag") (PCon "EKArg" (PVar "fullMono") (PVar "omitted"))) (EBlock (DoLet false false (PVar "goals") (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceVector") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EVar "m")) (EVar "fullMono")) (EVar "omitted"))) (DoLet false false (PTuple (PVar "siteKey") (PVar "selected")) (EApp (EApp (EApp (EVar "keyForSite") (EVar "sx")) (EVar "name")) (EVar "goals"))) (DoLet false false (PVar "dictName") (EIf (EApp (EApp (EApp (EVar "ieDefinesReqMethodAt") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "name")) (EApp (EVar "headTyconMono") (EVar "m"))) (EVar "name") (EApp (EVar "innerDefaultMethod") (EVar "name")))) (DoLet false false (PVar "subject") (EMatch (EVar "goals") (arm (PCons (PVar "g") PWild) () (EVar "g")) (arm (PList) () (EVar "m")))) (DoExpr (EMatch (EVar "siteKey") (arm (PCon "Some" (PVar "routeKey")) () (ETuple (EApp (EApp (EApp (EVar "instanceRoute") (EVar "routeKey")) (EListLit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectedCallSupers") (EVar "sx")) (EVar "name")) (EVar "selected")) (EVar "encl")) (EVar "useScope")) (EVar "goals"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplDictRoutesForEncl") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "dictName")) (EVar "tag")) (EVar "subject")) (EVar "goals")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "determined") (EBinOp "|>" (EApp (EApp (EVar "methodIfaceHere") (EFieldAccess (EVar "sx") "sxModule")) (EVar "name")) (EApp (EDictApp "flatMap") (ELam ((PVar "iface")) (EApp (EApp (EApp (EVar "determinedGoalInstance") (EFieldAccess (EVar "sx") "sxModule")) (EVar "iface")) (EVar "goals")))))) (DoExpr (EMatch (EVar "determined") (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowSiteRoutes") (EVar "sx")) (EVar "name")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row"))) (arm (PCon "None") () (ETuple (EVar "RNone") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplDictRoutesForEncl") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "dictName")) (EVar "tag")) (EVar "subject")) (EVar "goals"))))))))))))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") (PVar "tag") (PCon "EKOp" (PVar "isBinop"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stampOpRouteVal") (EVar "sx")) (EVar "isBinop")) (EVar "encl")) (EVar "useScope")) (EVar "name")) (EVar "m")) (EVar "tag")) (EListLit)))
(DFunDef false "entailInst" ((PVar "sx") (PVar "name") (PVar "m") (PVar "encl") (PVar "useScope") PWild (PCon "EKPredicateOp" PWild (PVar "predicate"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stampPredicateOpRouteVal") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "name")) (EVar "m")) (EVar "predicate")) (EListLit)))
(DTypeSig true "superRoutesAt" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ReqWalk") (TyApp (TyCon "List") (TyCon "Route")))))))))
(DFunDef false "superRoutesAt" ((PVar "sx") (PVar "iface") (PVar "encl") (PVar "useScope") (PVar "goals") (PVar "walk")) (EBlock (DoLet false false (PVar "supers") (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "iface")) (EVar "goals"))) (DoLet false false (PVar "several") (EMatch (EVar "supers") (arm (PCons PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "superRouteAt") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "walk")) (EVar "several"))) (EVar "supers")))))
(DTypeSig false "superRouteAt" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))) (TyCon "Route"))))))))
(DFunDef false "superRouteAt" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "walk") (PVar "several") (PTuple (PVar "superIface") (PVar "superArgs"))) (EMatch (EVar "superArgs") (arm (PCon "Some" (PCons (PVar "g0") (PVar "gs"))) () (EBlock (DoLet false true (PVar "build") (ELam ((PVar "walkSx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "walkSx")) (EVar "superIface")) (EVar "encl")) (EVar "useScope")) (EVar "CommitSuper")) (EVar "g0")) (EVar "gs")) (EVar "walk")))) (DoExpr (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EIf (EVar "several") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superDictionary") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "walk")) (EVar "superIface")) (EBinOp "::" (EVar "g0") (EVar "gs"))) (EVar "build")) (EApp (EVar "build") (EVar "sx"))))))) (arm PWild () (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EVar "RNone")))))
(DTypeSig false "superDictionary" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "SiteCtx") (TyCon "Route")) (TyCon "Route")))))))))
(DFunDef false "superDictionary" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "walk") (PVar "iface") (PVar "goals") (PVar "build")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "superGoalKey") (EVar "walk")) (EVar "iface")) (EVar "goals"))) (DoLet false false (PVar "memo") (EApp (EVar "reqWalkMemo") (EVar "walk"))) (DoLet false true (PVar "follow") (ELam ((PVar "walkSx")) (EListLit (EApp (EVar "build") (EVar "walkSx"))))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "RNone")) (EApp (EVar "head") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routesMemoized") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "iface")) (EVar "goals")) (EVar "None")) (EVar "key")) (EVar "memo")) (EVar "follow")))))))
(DTypeSig false "superGoalKey" (TyFun (TyCon "ReqWalk") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "superGoalKey" ((PCon "ReqWalk" PWild (PVar "fuel") PWild) (PVar "iface") (PVar "goals")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "intToString") (EApp (EVar "monoSizes") (EVar "goals")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "super ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fuel")))) (ELit (LString ""))))))
(DTypeSig false "nestedRowRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ReqWalk") (TyFun (TyCon "ImplRow") (TyCon "Route")))))))))
(DFunDef false "nestedRowRoute" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "m") (PVar "goals") (PVar "walk") (PAs "row" (PCon "ImplRow" PWild PWild (PVar "selectedIface") PWild PWild PWild PWild))) (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplRequiresRoutesForRow") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "goals")) (EVar "walk")) (EVar "row"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superRoutesAt") (EVar "sx")) (EVar "selectedIface")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "walk"))))
(DTypeSig false "committedSuperRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Route"))))))))
(DFunDef false "committedSuperRoute" ((PVar "_sx") PWild PWild PWild PWild (PList)) (EVar "RNone"))
(DFunDef false "committedSuperRoute" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "iface") (PVar "walk") (PAs "goals" (PCons (PVar "m") PWild))) (EMatch (EApp (EApp (EApp (EApp (EVar "stableGoalReach") (EFieldAccess (EVar "sx") "sxModule")) (EListLit)) (EVar "iface")) (EVar "goals")) (arm (PCon "ReachOne" (PVar "row")) ((GBool (EApp (EApp (EVar "rowHeadMatches") (EVar "goals")) (EVar "row")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nestedRowRoute") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "m")) (EVar "goals")) (EVar "walk")) (EVar "row"))) (arm PWild () (EVar "RNone"))))
(DTypeSig true "selectedCallSupers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Route")))))))))
(DFunDef false "selectedCallSupers" ((PVar "sx") (PVar "name") (PCon "Some" (PCon "ImplRow" PWild PWild (PVar "iface") PWild PWild (PVar "supplied") PWild)) (PVar "encl") (PVar "useScope") (PVar "goals")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "supplied")) (EListLit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "superRoutesAt") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))))
(DFunDef false "selectedCallSupers" ((PVar "_sx") PWild (PCon "None") PWild PWild PWild) (EListLit))
(DTypeSig false "entailFallback" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Mono") (TyFun (TyCon "EntailKind") (TyCon "Route")))))))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKReturn" PWild PWild)) (EVar "RNone"))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKNumReturn" PWild PWild PWild PWild)) (EVar "RNone"))
(DFunDef false "entailFallback" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "m") (PCon "EKNestedTop" (PVar "iface") (PVar "policy") (PVar "walk") (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedRoute") (EVar "sx")) (EVar "encl")) (EVar "scope")) (EVar "iface")) (EVar "policy")) (EVar "walk")) (EBinOp "::" (EVar "m") (EVar "rest"))))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKArg" PWild PWild)) (EVar "RNone"))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKOp" PWild)) (EVar "RNone"))
(DFunDef false "entailFallback" ((PVar "_sx") PWild PWild PWild (PCon "EKPredicateOp" PWild PWild)) (EVar "RNone"))
(DTypeSig true "routeOfD" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Undetermined") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ReqWalk") (TyCon "Route"))))))))))
(DFunDef false "routeOfD" ((PVar "sx") (PVar "iface") (PVar "encl") (PVar "useScope") (PVar "policy") (PVar "m") (PVar "rest") (PVar "walk")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entail") (EVar "sx")) (ELit (LString ""))) (EVar "m")) (EVar "encl")) (EVar "useScope")) (EApp (EApp (EApp (EApp (EVar "EKNestedTop") (EVar "iface")) (EVar "policy")) (EVar "walk")) (EVar "rest")))))
(DTypeSig false "undeterminedRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Undetermined") (TyFun (TyCon "ReqWalk") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Route")))))))))
(DFunDef false "undeterminedRoute" ((PVar "_sx") PWild PWild PWild (PCon "KeepNone") PWild PWild) (EVar "RNone"))
(DFunDef false "undeterminedRoute" ((PVar "sx") PWild (PVar "scope") PWild (PCon "CountImpls" (PVar "iface")) PWild (PVar "goal")) (EApp (EApp (EApp (EApp (EVar "routeUndeterminedTop") (EVar "sx")) (EVar "scope")) (EVar "iface")) (EVar "goal")))
(DFunDef false "undeterminedRoute" ((PVar "sx") (PVar "encl") (PVar "scope") (PVar "iface") (PCon "CommitSuper") (PVar "walk") (PVar "goal")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "committedSuperRoute") (EVar "sx")) (EVar "encl")) (EVar "scope")) (EVar "iface")) (EVar "walk")) (EVar "goal")))
(DTypeSig false "routeUndeterminedTop" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Route"))))))
(DFunDef false "routeUndeterminedTop" ((PVar "sx") (PVar "scope") (PVar "ifaceRef") (PVar "goal")) (EIf (EBinOp "==" (EFieldAccess (EVar "ifaceRef") "irName") (ELit (LString ""))) (EVar "RNone") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "goalReach") (EVar "goal")) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EFieldAccess (EVar "sx") "sxModule")) (EVar "omEmpty")) (EVar "goal")) (EApp (EApp (EApp (EVar "goalRows") (EFieldAccess (EVar "sx") "sxModule")) (EVar "ifaceRef")) (EVar "goal")))) (arm (PCon "ReachNone") () (EVar "RNone")) (arm (PCon "ReachOne" PWild) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "monoVectorClosed") (EVar "goal"))) (EApp (EApp (EVar "goalsClosed") (EFieldAccess (EVar "sx") "sxModule")) (EVar "goal"))))) (EVar "RNone")) (arm (PCon "ReachOne" (PVar "row")) () (EApp (EApp (EApp (EApp (EApp (EVar "undeterminedRowRoute") (EVar "sx")) (EVar "scope")) (EVar "ifaceRef")) (EVar "goal")) (EVar "row"))) (arm (PCon "ReachMany") () (EVar "RNone"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "undeterminedRowRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Route")))))))
(DFunDef false "undeterminedRowRoute" ((PVar "_sx") PWild PWild (PList) PWild) (EVar "RNone"))
(DFunDef false "undeterminedRowRoute" ((PVar "sx") (PVar "scope") (PVar "ifaceRef") (PCons (PVar "m") (PVar "rest")) (PVar "row")) (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "rowRouteKey") (EVar "row"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplRequiresRoutesForRow") (EVar "sx")) (ELit (LString ""))) (EVar "scope")) (EVar "m")) (EBinOp "::" (EVar "m") (EVar "rest"))) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph"))) (EVar "row"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "superIface") PWild)) (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EApp (EApp (EApp (EApp (EVar "routeUndeterminedTop") (EVar "sx")) (EVar "scope")) (EVar "superIface")) (EBinOp "::" (EVar "m") (EVar "rest")))))) (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "ifaceRef")) (EListLit)))))
(DTypeSig false "argImplRequiresRoutesForRow" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ReqWalk") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "argImplRequiresRoutesForRow" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "m") (PVar "goals") (PVar "walk") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EApp (EVar "ieRowIface") (EVar "row"))) (EVar "goals")) (arm (PCon "ReqOn" (PVar "next")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeWalkMemoized") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "goals")) (EVar "row")) (EVar "next")) (ELam ((PVar "walkSx")) (EMatch (EApp (EVar "ieRowHeadTriple") (EApp (EVar "Some") (EVar "row"))) (arm (PCon "Some" (PTuple (PVar "headTy") (PVar "itys") (PVar "reqs"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "headSubstWithParams") (EVar "headTy")) (EVar "itys")) (EVar "m")) (EVar "goals")) (arm (PCon "Some" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplReqRoutes") (EVar "walkSx")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "reqs")) (EVar "next"))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit)))))) (arm (PVar "cut") () (EApp (EApp (EVar "requiresRouteWalkCut") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")) (EVar "cut")))))
(DTypeSig false "requiresRouteWalkCut" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ReqStep") (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "requiresRouteWalkCut" ((PVar "gctx") PWild) (EIf (EApp (EApp (EVar "typeErrorsArmed") (EVar "gctx")) (ELit LUnit)) (EListLit) (EApp (EVar "panic") (ELit (LString "requires route walk reached a goal the solving walks did not accept")))))
(DTypeSig false "argImplDictRoutesForEncl" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Route"))))))))))
(DFunDef false "argImplDictRoutesForEncl" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "name") (PVar "_tag") (PVar "mono") (PVar "goals")) (EMatch (EApp (EVar "ieRowHeadTriple") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByMethod") (EVar "sx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "name")) (EVar "goals"))) (arm (PCon "Some" (PTuple (PVar "headTy") (PVar "implTys") (PVar "reqs"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "headSubstWithParams") (EVar "headTy")) (EVar "implTys")) (EVar "mono")) (EVar "goals")) (arm (PCon "Some" (PVar "subst")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argImplReqRoutes") (EVar "sx")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "reqs")) (EApp (EVar "reqWalkStart") (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcGraph")))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "argImplReqRoutes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyCon "ReqWalk") (TyApp (TyCon "List") (TyCon "Route")))))))))
(DFunDef false "argImplReqRoutes" ((PVar "sx") (PVar "encl") (PVar "useScope") (PVar "subst") (PVar "reqs") (PVar "walk")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PRec "Require" ((rf "requireHead" (PVar "rIface")) (rf "requireArgs" (PVar "rargs")) (rf "requireOrigin" (PVar "ro"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "iface") (ERecordCreate "IfaceRef" ((fa "irName" (EVar "rIface")) (fa "irOrigin" (EVar "ro"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argReqRoute") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EVar "subst")) (EVar "rargs")) (EVar "walk")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "reqs"))))
(DTypeSig false "argReqRoute" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "ScopeId") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ReqWalk") (TyCon "Route")))))))))
(DFunDef false "argReqRoute" ((PVar "sx") PWild PWild PWild PWild (PList) PWild) (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EVar "RNone")))
(DFunDef false "argReqRoute" ((PVar "sx") (PVar "iface") (PVar "encl") (PVar "useScope") (PVar "subst") (PCons (PVar "arg") (PVar "more")) (PVar "walk")) (EApp (EApp (EVar "noteInnerRoute") (EVar "sx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeOfD") (EVar "sx")) (EVar "iface")) (EVar "encl")) (EVar "useScope")) (EVar "KeepNone")) (EApp (EApp (EApp (EVar "reqTyToMono") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst")) (EVar "arg"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqTyToMono") (EFieldAccess (EVar "sx") "sxModule")) (EVar "subst"))) (EVar "more"))) (EVar "walk"))))
(DTypeSig true "directSuperGoals" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))))
(DFunDef false "directSuperGoals" ((PVar "gctx") (PVar "iface") (PVar "goals")) (EMatch (EApp (EApp (EVar "superLookup") (EVar "gctx")) (EVar "iface")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "typarams") (PVar "supers"))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "sup")) (ETuple (EApp (EVar "superIfaceRef") (EVar "sup")) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "goals")) (EApp (EVar "listLen") (EVar "typarams"))) (EApp (EApp (EVar "mapAll") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "lookupPos") (EVar "p")) (EVar "typarams")) (EVar "goals")))) (EApp (EVar "superParamsOf") (EVar "sup"))) (EVar "None"))))) (EVar "supers")))))
(DTypeSig true "superParamsOf" (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "superParamsOf" ((PRec "Super" ((rf "superParams" (PVar "params"))) true)) (EVar "params"))
(DTypeSig false "determinedEntryAnswers" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Bool")))))
(DFunDef false "determinedEntryAnswers" ((PVar "iface") (PVar "goals") (PTuple (PVar "row") (PVar "committed"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "row")) (EBinOp "==" (EApp (EVar "listLen") (EVar "committed")) (EApp (EVar "listLen") (EVar "goals")))) (EApp (EApp (EVar "allList") (ELam ((PVar "pair")) (EApp (EApp (EVar "cohEqMono") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zip") (EVar "committed")) (EVar "goals")))))
(DTypeSig true "goalRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "goalRows" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EMatch (EApp (EVar "goalHeadCon") (EVar "args")) (arm (PCon "Some" (PVar "hk")) () (EBinOp "++" (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EApp (EVar "Some") (EVar "hk"))) (EVar "iface")) (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "None")) (EVar "iface")))) (arm (PCon "None") () (EApp (EApp (EVar "filterList") (EApp (EVar "ieRowOfIface") (EVar "iface"))) (EApp (EVar "ieRowsAll") (EVar "env"))))))))
(DTypeSig true "goalIsProjection" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyCon "Bool"))))
(DFunDef false "goalIsProjection" ((PVar "args") (PVar "rows")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "row"))) (EApp (EVar "listLen") (EVar "args"))))) (EVar "rows")))
(DTypeSig true "goalCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))))))
(DFunDef false "goalCandidates" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PVar "rows")) (EBlock (DoLet false false (PVar "unifying") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (EMatch (EApp (EApp (EApp (EApp (EVar "rowPrefixSubstRigid") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PVar "subst")) () (EListLit (ETuple (EVar "row") (EVar "subst")))) (arm (PCon "None") () (EListLit))))) (EVar "rows"))) (DoExpr (EIf (EApp (EApp (EVar "goalIsProjection") (EVar "args")) (EVar "rows")) (EApp (EApp (EApp (EVar "distinctPrefixes") (EApp (EVar "listLen") (EVar "args"))) (EVar "unifying")) (EListLit)) (EVar "unifying")))))
(DTypeSig false "rowPrefixSubstRigid" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))))
(DFunDef false "rowPrefixSubstRigid" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PVar "row")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "scratch")) (EUnOp "!" (EVar "scratch")))) (EApp (EApp (EApp (EApp (EVar "headsUnifier") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EVar "freshRowHeads") (EVar "mctx")) (EVar "row")))))
(DTypeSig false "distinctPrefixes" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))))))))
(DFunDef false "distinctPrefixes" (PWild (PList) (PVar "kept")) (EApp (EVar "reverse") (EVar "kept")))
(DFunDef false "distinctPrefixes" ((PVar "k") (PCons (PVar "cand") (PVar "rest")) (PVar "kept")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "take") (EVar "k")) (EApp (EVar "ieRowTys") (EApp (EVar "fst") (EVar "cand"))))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "seen")) (EApp (EApp (EVar "tyHeadEqV") (EVar "prefix")) (EApp (EApp (EVar "take") (EVar "k")) (EApp (EVar "ieRowTys") (EApp (EVar "fst") (EVar "seen"))))))) (EVar "kept")) (EApp (EApp (EApp (EVar "distinctPrefixes") (EVar "k")) (EVar "rest")) (EVar "kept")) (EApp (EApp (EApp (EVar "distinctPrefixes") (EVar "k")) (EVar "rest")) (EBinOp "::" (EVar "cand") (EVar "kept")))))))
(DTypeSig true "goalReach" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))) (TyCon "GoalReach"))))
(DFunDef false "goalReach" (PWild (PList)) (EVar "ReachNone"))
(DFunDef false "goalReach" (PWild (PList (PTuple (PVar "row") PWild))) (EApp (EVar "ReachOne") (EVar "row")))
(DFunDef false "goalReach" ((PVar "args") (PVar "cands")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "cands"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "stableMinimum") (EVar "args")) (EVar "rows")) (EVar "row")))) (EVar "rows")) (arm (PCons (PVar "row") PWild) () (EApp (EVar "ReachOne") (EVar "row"))) (arm (PList) () (EVar "ReachMany"))))))
(DTypeSig false "stableMinimum" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplRow") (TyCon "Bool")))))
(DFunDef false "stableMinimum" ((PVar "args") (PVar "rows") (PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "rowTakesGoal") (EVar "args")) (EVar "row")) (EApp (EApp (EVar "allList") (ELam ((PVar "other")) (EApp (EApp (EVar "tySubsumesV") (EApp (EVar "ieRowTys") (EVar "other"))) (EApp (EVar "ieRowTys") (EVar "row"))))) (EVar "rows"))))
(DTypeSig true "rowCountsFor" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "rowCountsFor" ((PVar "args") (PVar "row")) (EMatch (EApp (EVar "ieRowTys") (EVar "row")) (arm (PCons (PVar "headTy") PWild) () (EBinOp "||" (EApp (EVar "not") (EApp (EVar "tyIsQualified") (EApp (EVar "headTySpineNode") (EVar "headTy")))) (EApp (EVar "goalFirstIsVariable") (EVar "args")))) (arm (PList) () (EVar "False"))))
(DTypeSig false "goalFirstIsVariable" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "goalFirstIsVariable" ((PCons (PVar "a") PWild)) (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DFunDef false "goalFirstIsVariable" ((PList)) (EVar "False"))
(DTypeSig false "tyIsQualified" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "tyIsQualified" ((PCon "TyEffect" PWild PWild PWild)) (EVar "True"))
(DFunDef false "tyIsQualified" ((PCon "TyConstrained" PWild PWild)) (EVar "True"))
(DFunDef false "tyIsQualified" ((PCon "TyQual" PWild PWild PWild)) (EVar "True"))
(DFunDef false "tyIsQualified" (PWild) (EVar "False"))
(DTypeSig true "freshRowHeads" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "freshRowHeads" ((PVar "mctx") (PVar "row")) (EApp (EVar "snd") (EApp (EApp (EVar "freshRowHeadsTvs") (EVar "mctx")) (EVar "row"))))
(DTypeSig true "hasOpenIndex" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "hasOpenIndex" ((PVar "types")) (EApp (EVar "isNonEmptyL") (EApp (EVar "openIndexIds") (EVar "types"))))
(DTypeSig false "openIndexIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openIndexIds" ((PVar "types")) (EBinOp "++" (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types"))) (EApp (EVar "IdMap.keys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "IdMap.empty")) (EVar "types")))))
(DTypeSig true "goalVectorClosed" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "goalVectorClosed" ((PVar "args")) (EBinOp "&&" (EApp (EVar "monoVectorClosed") (EVar "args")) (EApp (EVar "not") (EApp (EVar "hasOpenIndex") (EVar "args")))))
(DTypeSig true "freshRowHeadsTvs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "freshRowHeadsTvs" ((PVar "mctx") (PVar "row")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "openMalformedHead") (EVar "mctx")) (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EVar "implHeadScope") (EVar "mctx")) (EVar "head")) (arm (PTuple (PVar "tvs") PWild (PVar "heads")) () (ETuple (EVar "tvs") (EVar "heads")))))))
(DTypeSig true "rowHeadMatches" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "rowHeadMatches" ((PVar "args") (PVar "row")) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args"))))
(DTypeSig true "rowTypesMatch" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "rowTypesMatch" ((PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "positionBindings") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (EListLit)) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "first") (PVar "again"))) (EApp (EApp (EVar "cohEqMono") (EVar "first")) (EVar "again")))) (EApp (EApp (EVar "repeatedBindings") (EVar "binds")) (EListLit)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "rowTakesGoal" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "rowTakesGoal" ((PVar "args") (PVar "row")) (EBinOp "||" (EApp (EApp (EVar "rowHeadMatches") (EVar "args")) (EVar "row")) (EBinOp "&&" (EApp (EVar "hasOpenIndex") (EVar "args")) (EApp (EApp (EVar "rowTypesMatch") (EVar "args")) (EVar "row")))))
(DTypeSig true "rowHeadMatchesByBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool")))))
(DFunDef false "rowHeadMatchesByBinding" ((PVar "mctx") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "positionBindings") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (EListLit)) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "matchEqPairs") (EVar "mctx")) (EApp (EApp (EVar "repeatedBindings") (EVar "binds")) (EListLit)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "stableGoalReach" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "GoalReach"))))))
(DFunDef false "stableGoalReach" ((PVar "mctx") (PVar "chosen") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "declared") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value")) (DoLet false false (PVar "rigidIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "chosen"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "declared"))))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "goalReach") (EVar "args")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "rowCountsFor") (EVar "args")) (EApp (EVar "fst") (EVar "c"))))) (EApp (EApp (EApp (EApp (EVar "goalCandidates") (EVar "mctx")) (EVar "rigidIds")) (EVar "args")) (EApp (EApp (EApp (EVar "goalRows") (EVar "mctx")) (EVar "iface")) (EVar "args"))))))))
(DTypeSig true "implMatchesU" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "implMatchesU" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "implMatchesU" ((PVar "univ") (PVar "iface") (PCons (PVar "a0") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "bucketArgsMatch") (EApp (EApp (EApp (EVar "univConcreteBucket") (EVar "univ")) (EVar "iface")) (EApp (EVar "headTyconMono") (EVar "a0")))) (EBinOp "::" (EVar "a0") (EVar "rest"))) (EApp (EApp (EVar "bucketArgsMatch") (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (EBinOp "::" (EVar "a0") (EVar "rest")))))
(DTypeSig false "bucketArgsMatch" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "bucketArgsMatch" ((PVar "rows") (PVar "args")) (EApp (EApp (EVar "anyList") (EApp (EVar "rowHeadMatches") (EVar "args"))) (EVar "rows")))
(DTypeSig true "findMatchingImplReqsU" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require"))))))))))
(DFunDef false "findMatchingImplReqsU" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PList)) (EApp (EApp (EApp (EApp (EApp (EVar "firstReqMatch") (EVar "use")) (EVar "sx")) (EVar "iface")) (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (EListLit)))
(DFunDef false "findMatchingImplReqsU" ((PVar "use") (PVar "sx") (PVar "univ") (PVar "iface") (PCons (PVar "a0") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "concreteReqMatchByIface") (EVar "use")) (EVar "sx")) (EVar "iface")) (EBinOp "::" (EVar "a0") (EVar "rest"))) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "firstReqMatch") (EVar "use")) (EVar "sx")) (EVar "iface")) (EApp (EApp (EVar "univHeadless") (EVar "univ")) (EVar "iface"))) (EBinOp "::" (EVar "a0") (EVar "rest"))))))
(DTypeSig false "concreteReqMatchByIface" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require")))))))))
(DFunDef false "concreteReqMatchByIface" ((PVar "use") (PVar "sx") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "args"))) (ELam ((PVar "row")) (EMatch (EVar "row") (arm (PCon "ImplRow" PWild PWild PWild (PVar "itys") (PVar "reqs") PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "use")) (EVar "sx")) (EVar "iface")) (EVar "itys")) (EVar "reqs")) (EVar "args")))))))
(DTypeSig true "heldRowReqs" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require")))))))))))
(DFunDef false "heldRowReqs" ((PVar "use") (PVar "sx") (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys")) (EVar "args")) (arm (PCon "HeadHolds" (PVar "subst")) () (EBlock (DoExpr (EMatch (EVar "use") (arm (PCon "JudgesHead") () (EApp (EApp (EApp (EApp (EApp (EVar "reportHeadQualifiers") (EVar "sx")) (EVar "iface")) (EVar "tys")) (EVar "subst")) (EVar "args"))) (arm (PCon "ReadsHead") () (ELit LUnit)))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "subst") (EVar "reqs")))))) (arm (PCon "HeadShapeDiffers") () (EVar "None")) (arm (PCon "HeadRowsDiffer") () (EMatch (EVar "use") (arm (PCon "JudgesHead") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportHeadRowsDiffer") (EVar "sx")) (EVar "iface")) (EVar "tys")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (ETuple (EListLit) (EListLit)))))) (arm (PCon "ReadsHead") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "subst")) (ETuple (EVar "subst") (EVar "reqs")))) (EApp (EApp (EVar "matchTyMonos") (EVar "tys")) (EVar "args"))))))))
(DTypeSig true "selectedHeadDiffers" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "selectedHeadDiffers" ((PVar "sx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EApp (EVar "ieSelectRowByIface") (EVar "sx")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "sx") "sxModule") "mcCells") "bodyImplEnvRef") "value")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "row")) () (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EFieldAccess (EVar "sx") "sxModule")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadRowsDiffer") () (EVar "True")) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "headQualifiersHold") (EFieldAccess (EVar "sx") "sxModule")) (EVar "row")) (EVar "subst")) (EVar "args")))) (arm (PCon "HeadShapeDiffers") () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "rowHoldsAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyCon "Bool")))))
(DFunDef false "rowHoldsAt" ((PVar "mctx") (PVar "args") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "headScopeAt") (EVar "mctx")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")) (arm (PCon "HeadHolds" (PVar "subst")) () (EApp (EApp (EApp (EApp (EVar "headQualifiersHold") (EVar "mctx")) (EVar "row")) (EVar "subst")) (EVar "args"))) (arm (POr (PCon "HeadRowsDiffer") (PCon "HeadShapeDiffers")) () (EVar "False"))))
(DTypeSig false "headQualifiersHold" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "headQualifiersHold" ((PVar "mctx") (PVar "row") (PVar "subst") (PVar "args")) (EApp (EApp (EVar "allList") (EVar "qualifierDebtHolds")) (EApp (EApp (EApp (EApp (EVar "headQualifierDebts") (EVar "mctx")) (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "subst")) (EVar "args"))))
(DTypeSig false "firstReqMatch" (TyFun (TyCon "HeadUse") (TyFun (TyCon "SiteCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Require"))))))))))
(DFunDef false "firstReqMatch" ((PVar "use") (PVar "sx") (PVar "iface") (PVar "xs0") (PVar "args")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "use")) (EVar "sx")) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "args")) (arm (PCon "Some" (PVar "held")) () (EApp (EVar "Some") (EVar "held"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "univConcreteBucket" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "univConcreteBucket" ((PCon "ImplUniverse" (PVar "scope") (PVar "conc") PWild) (PVar "iface") (PCon "Some" (PVar "hk"))) (EApp (EApp (EVar "scopeRows") (EVar "scope")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyNTab") (EListLit (EApp (EVar "oblIfaceKey") (EVar "iface")) (EApp (EVar "dispHeadTab") (EVar "hk"))))) (EVar "conc"))))
(DFunDef false "univConcreteBucket" (PWild PWild (PCon "None")) (EListLit))
(DTypeSig true "univHeadless" (TyFun (TyCon "ImplUniverse") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "univHeadless" ((PCon "ImplUniverse" (PVar "scope") PWild (PVar "hl")) (PVar "iface")) (EApp (EApp (EVar "scopeRows") (EVar "scope")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyOfTab") (EApp (EVar "oblIfaceKey") (EVar "iface")))) (EVar "hl"))))
