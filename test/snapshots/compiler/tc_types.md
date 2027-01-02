# META
source_lines=971
stages=DESUGAR,MARK
# SOURCE
-- Typechecker data declarations and state records: every `data` and `type`
-- the checker shares across its stages, with the key format of its grant records.  No
-- cells, no inference.
--
-- Closure rule: this module may not import `types.typecheck`, nor any later
-- `tc_infer_*` or `tc_solve` module.  Everything here sits below them.

import types.tc_mark_sets.{MarkSets(..), ModuleMarking(..)}
import types.tc_goals.{
  Obligation(..), EvCell(..), SiteCell(..), ObligationSite(..), UObligation(..)
}
import types.tc_slots.{
  CDeclaredPrefix(..), MethodPredicateSlot(..), MethodRowUniverse(..),
  PredicateSlot(..), ScopeGivens(..), MethodSchemeRow(..)
}
import types.tc_trace.{
  AssumptionTraceEntry(..), MethodReturnTraceEntry(..),
  NumericPredicateTraceEntry(..)
}
import types.tc_decl_envs.{
  AliasOccurrence, DeclEnvs(..), ImplRow(..), BuiltinClasses(..),
  RecordInfo(..), AliasTable(..), ImplEnv(..), ImplUniverse(..),
  InvocationBasis(..), Kind(..), MethodEntry(..), MethodScope(..), Polarity(..)
}
import types.tc_boundary_goals.{
  LiveGoal(..), AnnotatedGoal(..), GoalBoundary(..), HeldWrittenGoal(..),
  StatedContext(..), UnusedGoal(..)
}
import types.tc_grant_state.{GrantState(..)}
import types.tc_held.{
  PendingBinder(..), JoinContext(..), AbsorptionEvent(..), CheckedArms(..),
  FileBoundCandidate(..), HeldFieldRead(..), LitLocs(..), LiveMembers(..),
  OpenEffectScope(..), OwnCall(..), WholeLabelRead(..), Windowed(..),
  PendingEscape(..)
}
import types.tc_slot_tables.{FunSlotTable, QualTable, PredicateSlotIndex}
import types.tc_bindings.{LocalBinder(..), ModuleSeed(..), EnvBinding(..)}
import frontend.ast.{
  ImplSource, BinderId(..), NameRef(..), SiblingPair(..), Ty(..), UsePath,
  Route(..), EvId(..), EvTable, Expr(..), Loc(..), Variant(..), DataVis(..),
  Decl(..), TabKey(..)
}
import types.repr.{IfaceRef(..), Mono(..), Scheme(..), VecObl(..)}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import hash_map as HM
import support.name_index.{NameIndex}
import support.util.{lookupAssoc}
import map.{Map}
import types.effect_rows.{Atom(..), EffRow(..), Effvar(..)}
import types.effect_authority.{Authority(..), Authvar(..)}
import types.effect_domain.{Param(..)}
import types.effect_infer.{AlphaBinder(..)}
import types.effect_solver.{SummarySolver}
import types.evidence.{ScopeId(..)}
import types.evidence_complete.{Inner(..)}
import types.registry.{SpellingPop}
import types.scopes.{ScopeCursor(..), ScopeStore}
import types.report_sites.{ReportSites}
import types.publish.{TcDiag(..), PubScheme(..)}
import types.runtime_types.{BinderTypeTable}
import frontend.exhaust.{Oracle}
import types.stored_reads.{StoredTable}

-- One graph drive's state: the cross-module accumulators (`crossRun`), the graph
-- lineage (`graphRun`), the drive's configuration and trace sink, the graph-derived
-- tables, and the sticky type-error pair.  `graphPreamble` mints it (`mintGraphCtx`)
-- from the drive's inputs, the admitted map its driver computed, and the process's
-- `Interners`: every field is the drive's own, except the lineage objects of
-- `graphRun` and the extern catalog `builtinExternNamesRef`, which are the
-- interners' (those of the record most recently minted or restored).
--
-- NO TRAILING `--` comment on any field below (#829/[T-PERRUN-COMMENTS] corrupts
-- this header shape) — field prose lives on the reader, e.g. `dispatchIdxScoped`.
public export data GraphCtx = GraphCtx {
  crossRun : CrossRun,
  graphRun : GraphRun,
  effectDomains : Ref (List (String, Param)),
  effectDomainIndex : Ref (OrdMap Param),
  -- The drive's configuration, built once per drive by `graphPreamble` (`tcConfigOf`)
  -- after the effect domains its IO join reads.
  config : Ref TcConfig,
  -- The drive's trace sink, `diTrace` of its inputs (`None`: every trace off).
  trace : Option TraceSink,
  -- The ids of the modules resolve rejected (`DriveInputs.diRejected`), fixed at the
  -- mint: a method nothing binds in one is a diagnostic, in any other a panic.
  graphRejected : List String,
  -- The alias occurrences with arguments in each module's heads, contexts and method
  -- types (`DriveInputs.diAliasOccurrences`), fixed at the mint.
  graphAliasOccurrences : OrdMap (List AliasOccurrence),
  declEnvsRef : Ref DeclEnvs,
  abstractRecordTypesRef : Ref (OrdMap Unit),
  argDispatchIdxByIdRef : Ref (List ((IfaceRef, String), Int)),
  dictEligibleRef : Ref (List String),
  dictEligibleSetRef : Ref (OrdMap Unit),
  builtinExternNamesRef : Ref (OrdMap Unit),
  promotionHarvestRef : Ref (OrdMap (List String)),
  mainSchemeRef : Ref (Option Scheme),
  -- The graph's mark sets (`markSetsOf`), written by the Module-arm driver
  -- preambles and read by `checkBodyImpl` to mark each module's groups on the
  -- schedule.  `None` until a preamble has run; a Module arm reading `None` is a
  -- driver that skipped its preamble, and fails loud.
  markSetsRef : Ref (Option MarkSets),
  -- Armed by every recorded type error (`recordTypeError`), read by
  -- `typeErrorsArmed` and `driveOutputsNow`; the diagnostics behind it, newest first, each with its module.
  typeErrorsSticky : Ref Bool,
  typeErrorsStickyDiags : Ref (List (String, TcDiag)),
}

-- The typechecker's configuration for one drive: immutable, built once by
-- `graphPreamble` from the selected profile and the driver inputs.  `tcIoJoin` is
-- what `IO` joins (`ioJoinAtoms`) and `tcIoJoinProfile` the name of the profile it
-- was taken from (`""` for none).  The next two are the stdlib ownership of
-- `DriveInputs`, copied at the same point.  `tcKey` digests the profile name and
-- both ownership fields once, at construction (profile, flat flag, then the
-- sorted owned module ids joined by `,`, separated by newlines); the chain
-- memo keys on it, so a hit is only served to the configuration it was
-- computed under.  `tcSibling` is `DriveInputs.diSibling`; `tcKey` leaves it out,
-- because what a module's interface records does not depend on who imports it.
public export data TcConfig = TcConfig {
  tcIoJoin : List Atom,
  tcIoJoinProfile : String,
  tcStdlibOwned : OrdMap Unit,
  tcFlatEntryIsStdlib : Bool,
  -- `DriveInputs.diIncrements`. `tcKey` leaves it out: it decides only where
  -- an increment may declare an impl and that its open exports are left to the
  -- session, and an increment's check is served to no other drive.
  tcIncrements : OrdMap Unit,
  tcKey : String,
  tcSibling : List SiblingPair,
}

-- One instance selection (DICT section 3, rule inst): the goal, the impls whose heads match
-- it in declaration order, and the most specific of them, absent when there is none.
public export data SelectionNote = SelectionNote {
  snIface : IfaceRef,
  snArgs : List Mono,
  snCandidates : List ImplRow,
  snChosen : Option ImplRow,
}

-- What a drain calls for each module once the module's stamp steps have run: the
-- module's record, the selections made in it, latest first, and its goals, whose cells
-- hold their final routes.  The recorder is supplied with the sink, so the drain names no
-- reader of the evidence (`tc_dispatch_evidence`).
export type DispatchRecorder = ModuleCtx -> List SelectionNote -> List Obligation -> Unit

-- What the source calls the parts of a declaration whose body is checked in a scope: its
-- type variables, by the names its signature or head writes, and for an impl's method the
-- impl's head and what wrote it.
public export data DeclarationNote = DeclarationNote {
  dnVars : List (String, Mono),
  dnImpl : Option (List Ty, ImplSource),
}

public export data DispatchTrace = DispatchTrace {
  dtRecorder : DispatchRecorder,
  -- by the id of the module each was made in
  dtSelections : Ref (OrdMap (List SelectionNote)),
  -- by the ordinal of the scope each is about
  dtDeclarations : Ref (Map Int DeclarationNote),
}

-- The trace gates and buffers a test builds before a drive and reads after it.
-- A gate is a plain `Bool` fixed when the sink is built; each buffer is a `Ref` so a
-- `note*` call appends in place.
public export data TraceSink = TraceSink {
  tsAssumptionEnabled : Bool,
  tsAssumptionEntries : Ref (List AssumptionTraceEntry),
  tsNumericPredicateEnabled : Bool,
  tsNumericPredicateEntries : Ref (List NumericPredicateTraceEntry),
  tsMethodReturnEnabled : Bool,
  tsMethodReturnEntries : Ref (List MethodReturnTraceEntry),
  tsDispatch : Option DispatchTrace,
}

-- The two tables below are lists read by first match, once per occurrence; each
-- keeps a memo of the answers it gave, which a whole-table write empties and a
-- row added in front updates, so a lookup answers what a scan of the list
-- would.

-- Replace a module's declared-prefix table.
export
setFunConstraintDeclared : ModuleCells -> List (String, CDeclaredPrefix) -> Unit
setFunConstraintDeclared cells rows =
  cells.funConstraintDeclaredRef := rows
  cells.funConstraintDeclaredMemoRef := omEmpty

-- Add a row in front of a module's declared-prefix table.
export
addFunConstraintDeclared : ModuleCells -> String -> CDeclaredPrefix -> Unit
addFunConstraintDeclared cells name prefix =
  cells.funConstraintDeclaredRef :=
    (name, prefix) :: cells.funConstraintDeclaredRef.value
  cells.funConstraintDeclaredMemoRef :=
    omInsert name (Some prefix) cells.funConstraintDeclaredMemoRef.value

-- The first row of [name] in a module's declared-prefix table.
export
funConstraintDeclaredFor : ModuleCells -> String -> Option CDeclaredPrefix
funConstraintDeclaredFor cells name =
  match omLookup name cells.funConstraintDeclaredMemoRef.value
    Some found => found
    None =>
      let found = lookupAssoc name cells.funConstraintDeclaredRef.value
      cells.funConstraintDeclaredMemoRef :=
        omInsert name found cells.funConstraintDeclaredMemoRef.value
      found

-- Replace a module's method predicate-slot table: [answered] holds the keys whose
-- answer is known whatever [rows] says.
export
setMethodPredicateSlots : ModuleCells ->
  List (String, List MethodPredicateSlot) ->
  OrdMap (Option (List MethodPredicateSlot)) ->
  Unit
setMethodPredicateSlots cells rows answered =
  cells.methodPredicateSlotsRef := rows
  cells.methodPredicateSlotsMemoRef := answered

-- The first row of [key] in a module's method predicate-slot table.
export
methodPredicateSlotsFor : ModuleCells ->
  String ->
  Option (List MethodPredicateSlot)
methodPredicateSlotsFor cells key =
  match omLookup key cells.methodPredicateSlotsMemoRef.value
    Some found => found
    None =>
      let found = lookupAssoc key cells.methodPredicateSlotsRef.value
      cells.methodPredicateSlotsMemoRef :=
        omInsert key found cells.methodPredicateSlotsMemoRef.value
      found

-- An extern that binds a C symbol: its name, its module, and the heads of its
-- argument types and result.
public export data ForeignSymbol = ForeignSymbol {
  fsExtern : String,
  fsModule : String,
  fsHeads : (List String, String),
}

-- What one drive accumulates across its modules.  `freshCrossRun` constructs the record and
-- `mintGraphCtx` installs it, so what survives a module is what this record holds, and what
-- a drive clears is the same: an accumulator cannot be added to one without the other.
--
-- It is a record of cells and not of values, so that growing one table does not copy the
-- record.
public export data CrossRun = CrossRun {
  -- The method rows of every interface a module of the drive has read, built once for
  -- the drive (`growMethodRows`).
  universeMethodRowsRef : Ref MethodRowUniverse,
  universeMethodDispatchIdxByIdRef : Ref (List ((IfaceRef, String), Int)),  -- the dispatch index of each interface's method; a module reads its own copy, `methodDispatchIdxByIdRef`
  -- Every registered head's parameters and constructors, from every module
  -- the universe has registered (the prelude's included), keyed by identity
  -- and read by `tyCarries`; a head absent here is abstract.
  universeDataCtors : Ref (List (TabKey, (DataVis, List String, List Variant))),
  -- Every public constructor's elaborated scheme and every public record's
  -- `RecordInfo`, one population per table, keyed by declaration identity and
  -- indexed by spelling (`SpellingPop`).  Grown only by `appendDataUniverse`, at
  -- the end of each module's arm in ordinal order, so module k reads exactly the
  -- public rows of the modules before it.  The constructor population is the base
  -- of every Module-arm dataEnv (`withCtors`), the record population seeds
  -- `recordPopRef` (`loadDataUniverse`).
  universeCtorPop : Ref (SpellingPop Scheme),
  universeRecordPop : Ref (SpellingPop RecordInfo),
  -- Stage K answers these questions, each projected at the READING module's own
  -- ordinal: `declEnvsRef.deOwnersBefore` (field owners), `deKindsBefore` (data
  -- param kinds, filled by `kindPublicDataDecl`, a PEER of `publicDataDecl` that also
  -- admits `VisAbstract` and public `DNewtype`, because no other pass publishes those
  -- decls' kinds), `deIfaces` (required methods through `ceRequiredAt`, which
  -- `implCompletenessMsgsOfMap` calls, and parameter kinds through `ceSlotKindsAt`),
  -- `deData.deAliases` (`aliasUniverseAt`; a copy would silently carry
  -- `rejectCyclicAliases`' per-module deletions), `deModules` and `deImpls`
  -- (`ieUniverse`, the single answer to "what impls exist" on the Module path).
  -- Do not add a cross-run copy beside stage K (design law L1): that is two answers
  -- to one question, and the copy is the one whose population depends on
  -- marshalling order.
  -- Constructor and record rows are folded into one population per namespace
  -- instead, because their payload is elaborated and stage K is syntactic.
  builtinClassesRef : Ref BuiltinClasses,  -- #1446 P1 + #1539 / DICT §8 I7: the four operator/literal classes' identities and presence, read off the PRELUDE's own DInterface decls — see seedBuiltinClasses
  -- one cross-run row per function, one carrier element per dictionary
  -- slot.  The bare table deliberately stores `PSArgsUnknown`; only the source-exact
  -- qualified table may transport signature-instantiation vectors across modules.
  crossModuleFunPredicateSlotsRef : Ref FunSlotTable,
  crossModuleFunPredicateSlotsQualRef : Ref (QualTable (List PredicateSlot)),
  crossModuleFunConstraintDeclaredRef : Ref (List (String, CDeclaredPrefix)),
  crossModuleFunConstraintDeclaredQualRef : Ref (QualTable CDeclaredPrefix),
  crossModuleMethodPredicateSlotsRef : Ref (List (String, List MethodPredicateSlot)),
  crossModuleMethodPredicateSlotsQualRef : Ref (QualTable (List MethodPredicateSlot)),
  coreSchemeObligationsRef : Ref (OrdMap (List VecObl)),  -- #673: core's OWN schemeObligationsRef, snapshotted after the core pass (see declaredCrossModuleObls)
  crossModuleSchemeOblsQualRef : Ref (QualTable (List VecObl)),  -- #1114/#845: every USER module's schemeObligationsRef, (mid, name)-attributed (see attributeModuleSchemeObls)
  -- Each module's initialisation order (`tc_init.initOrder`), newest row first: the
  -- prelude's under `core`, from the core pass or the prelude interface, then each
  -- module's as its check ends or as a tree record replays it.
  initOrdersRef : Ref (List (String, List String)),
  -- What storing a definition without parameters reads of its dictionaries, for the
  -- initialisation rules of the modules after its own: the prelude's rows from the core
  -- pass or the prelude interface, then each module's as its initialisation step runs in
  -- the drain or as its interface is applied.
  storedReadsRef : Ref StoredTable,
  -- The first extern met for each C symbol, in a checked or a served module: one
  -- symbol is one C function, so a later extern that binds it has to declare the
  -- same signature.
  foreignSymbolsRef : Ref (OrdMap ForeignSymbol),
}

-- Where a module's entries begin in the graph's channels: the length of each as the module
-- starts (`recordModuleStart`).  Modules are checked one at a time, so a module's entries
-- are the contiguous stretch after its marks, which `moduleWindow` cuts.
public export data GraphMarks = GraphMarks { mGoals : Int, mNumlit : Int }

-- The state that outlives a module: the channels a module's goals wait in until they are
-- drained, and the counters that keep the id of every type and effect variable unique across
-- the graph, so that an entry one module records never names a variable of another.
-- `graphLineageRun` mints it once for a graph.
--
-- `funPredicateSlotsRef` is not here but in `ModuleCells`: it is keyed by a binding's bare
-- name, which two modules can share, and is seeded from and written back to `CrossRun`'s
-- tables.
public export data GraphRun = GraphRun {
  tyvarCounter : Ref Int,
  effvarCounter : Ref Int,
  -- The quantified authority ids of every constructor scheme that are
  -- EXISTENTIAL (a binder written on the constructor, not the head); keyed by
  -- the id itself, so a same-named constructor in another module cannot
  -- answer.  It lives with the id counter: a record or scheme the universe
  -- seeds into a later module carries cells minted here, and their ids must
  -- still answer there.
  ctorExistentialsRef : Ref (Map Int Unit),
  -- The ids of every authority variable minted pattern-ranging, kept beside
  -- the counter for the same reason: an instantiation checks that such an id
  -- still has its cell (`freshInferenceAuthvar`).
  patternAuthIdsRef : Ref (Map Int Unit),
  -- The aliases whose own right-hand side was refused, by `aliasNode`: `judgeAliases`
  -- adds a module's, and a use of one says nothing of what is inside it.
  refusedAliasesRef : Ref (OrdMap Unit),
  -- set once any constructor with an existential binder is registered, so a
  -- program without one pays nothing per pattern
  anyExistentialsRef : Ref Bool,
  -- the goals that wait for their evidence, newest first (`Obligation`, `GoalKind`)
  goals : Ref (List Obligation),
  -- the numeric literals, apart from `goals` because one is defaulted and not solved
  numlitRefs : Ref (List (Mono, Ref (Option Float), Int, Ref Route)),
  -- the numlit channel's length, maintained by `pushNumlit` beside every write, so a
  -- mark is O(1) — the goals channel's `goalsN`, for the one other windowed channel
  numlitN : Ref Int,
  -- The given environment, by the ordinal of the scope each given is declared in.  A goal reads the scopes on its own chain and no other (`givensOnChain`), so a
  -- given of a sibling scope, or of another module, never answers it.
  gGiven : Ref (Map Int ScopeGivens),
  moduleRanges : Ref (List (String, GraphMarks)),
  -- one `StampCtx` per module that finished elaborating, newest first; `drainStampQueue`
  -- reads them in module order at graph end
  stampCtxs : Ref (List StampCtx),
  -- the channel's length, maintained by `pushGoal`, so a mark is
  -- O(1) — `goalsMark` is taken at every `let` and SCC bracket
  goalsN : Ref Int,
  -- The ordinal source for this run's evidence ids.  Graph-global and
  -- monotone, so `EvId <module> <ordinal>` is unique across the whole run without a
  -- per-module reset — see `freshEvId`.
  evCounter : Ref Int,
  -- The counter's value when this graph lineage began (`graphLineageRun`).  Every
  -- array indexed by ordinal holds only ordinals from here up, so an id below it is
  -- from an earlier graph.
  evBase : Int,
  -- The ordinal below which every method cell has been judged complete
  -- (`judgeEvidence`).  Each drain judges the cells minted since the last one and
  -- raises it to `evCounter`, so a module drained at its own end has its holes
  -- reported once.
  evJudged : Ref Int,
  -- The ordinal ranges [lo, hi) a recording module's own drain judged ahead of the
  -- watermark above; the drain that reaches them skips them (`unjudgedRanges`).
  evScopedJudged : Ref (List (Int, Int)),
  -- The solved evidence, one entry per goal, appended by the graph-end
  -- drain as each module's stampers finish.  It is a SECOND RENDERING of the routes
  -- the stampers wrote into their cells, read back from those same cells, never an
  -- independently-derived answer.
  evTable : Ref EvTable,
  -- The method-occurrence cells, indexed by the node's evidence ORDINAL less
  -- `evBase`, so a stamper's lookup is O(1) and the array spans one lineage, not the
  -- process.  Sized by doubling as ids are minted.  `graphLineageRun` starts it empty.
  evCells : Ref (Array (Option EvCell)),
  -- The operator, literal and record-head site cells with the id each was minted
  -- under, indexed exactly as `evCells` is (ordinal less `evBase`, doubled as ids
  -- are minted, empty after a reset).
  siteCells : Ref (Array (Option (EvId, SiteCell))),
  scopeStore : ScopeStore,
  -- Dictionary-abstracted local bindings (`registerLocalAbs`).  Graph-owned so a
  -- renamed binder's spelling depends only on this elaboration; `graphLineageRun`
  -- carries it, clearing only its quantified ids.
  localAbs : LocalAbsState,
  -- The authorities each occurrence of an authority-quantified binding was
  -- granted, and each binder's own authority parameters (`GrantState`).
  grants : GrantState,
  -- Each binder inference has typed since the last drain, newest first, with the
  -- type cell still live; `materializeBinderTypes` reads them into `binderRows`.
  binderPending : Ref (List PendingBinder),
  -- The runtime-type table this graph publishes (`types/runtime_types.mdk`),
  -- holding only materialized rows, so a memo snapshot of it shares no cell.
  binderRows : Ref BinderTypeTable,
  -- The ordinals added to `binderRows` since a module record last read the graph.
  binderLog : Ref (List Int),
  -- The variables non-generalized top-level members left open at their module's
  -- end (DICT-SEMANTICS §6.2 T2).  No exported binding holds one
  -- (`closeExports`), so only the module's test sibling can still ground it.
  -- Every drain empties it.
  liveRoots : Ref (List Mono),
  -- The goals boundaries held on those variables without judging them, for the
  -- drain's verdict (`judgeLiveGoals`).  Every drain empties it.
  liveGoals : Ref (List LiveGoal),
}

-- What one graph run hands the next: the evidence-ordinal counter, the binder-name
-- state and the grant state, as the objects of the run most recently minted (not copies),
-- so the next lineage continues from the counter's value at the next mint.
-- `lnTyvarHigh` and `lnEffvarHigh` are the highest type- and effect-variable
-- counters any drive that serves module interfaces ended at.  Such a drive starts
-- its counters there, so no variable it mints shares an id with a variable an
-- interface it serves was recorded with.
public export data Lineage = Lineage {
  lnEvCounter : Ref Int,
  lnLocalAbs : LocalAbsState,
  lnGrants : GrantState,
  lnTyvarHigh : Ref Int,
  lnEffvarHigh : Ref Int,
}

-- The process's interners: what outlives a drive on purpose.  The evidence lineage
-- keeps ids and local binder names unique across the drives of a long-lived
-- process; the builtin extern catalog is the union of every catalog a drive built,
-- because a later drive with a shorter runtime list must not exempt the FFI guards.
-- Both are the objects of the graph record most recently minted or restored.
public export data Interners = Interners {
  lineage : Lineage,
  externCatalog : Ref (OrdMap Unit),
}

-- A produced-value join recorded before any alternative had a shape: the
-- variable standing for its result, the alternatives, the inference level it
-- was recorded at, and the construct and row collector its services are built
-- from.  The services themselves are not stored: the call that settles the join
-- rebuilds them with its own `DynCtx`, so a join settled inside a non-covariant
-- slot reads that slot, while its construct is the one it was recorded under.
public export data PendingJoin = PendingJoin {
  pjResult : Mono,
  pjValues : List (Option Loc, Mono),
  pjLevel : Int,
  pjContext : JoinContext,
  pjCollector : DynCtx -> List EffRow -> EffRow,
}

-- The match oracle and the warnings list a module's check starts from
-- (`seedCheckRunOver`): the oracle built from the module's decls and an empty list.
public export data CheckRunSeed = CheckRunSeed {
  crsOracle : Oracle,
  crsWarnings : List TcDiag,
}

-- One module's state: its cells, the graph record it is checked in, and the span of
-- the construct around the check.  `checkBodyImpl` mints it once per module
-- (`freshModuleCtx`) and returns it, so the constructor is the reset: a new per-module
-- field cannot be added without appearing in `freshModuleCtx`, nor without a class in
-- the module-field partition (`moduleCtxFrom`, `moduleCellsFrom`).  The drivers hand
-- the record to every reader after the module (the graph-level diagnostics, and
-- `driveOutputsNow`, which freezes `lastInvocationOps`' view); every reader receives
-- it as a parameter, or through `DynCtx.dcModule` / `SiteCtx.sxModule`.  The span
-- changes at every construct, so the record a construct copies holds three fields and
-- the cells are one value every copy shares.
public export data ModuleCtx = ModuleCtx {
  -- The module's cells, shared by every copy of the record: a construct's copy
  -- (`mctxAt`) replaces the span and keeps this one value.
  mcCells : ModuleCells,
  -- The graph record of the drive the module is checked in: the record the driver
  -- passes to the module's mint, never read from a cell.  A memo stores a record whose
  -- graph is the memo's own detached snapshot, and a hit re-points it at the hitting
  -- drive's record, so no stored record keeps a drive's graph alive.
  mcGraph : GraphCtx,
  -- The span of the innermost construct around the check: the `ELoc` the walk is
  -- inside, or the span a construct without one names for its own checks (`mctxAt`).
  -- A construct hands its sub-walk an updated copy, so the span is gone when the
  -- sub-walk returns.  `None` outside every construct: a mint starts with none, a
  -- whole-record copy takes its run record's (none), and a post-inference pass
  -- runs in a module-level record.
  mcLoc : Option Loc,
  -- The span of the body being held to its declared type (`dynJudging`), where
  -- `mcLoc` is only the value that body returns.  `None` everywhere else.
  mcJudged : Option Loc,
}

-- The cells of one module's state (`ModuleCtx.mcCells`).  It is a record of cells and not of
-- values, because the accumulators grow at every diagnostic, goal and binder and a record of
-- values would be copied at each.  A `Windowed` field is a value whose own fields are cells.
--
-- The fields after `markingRef` are the module's inputs and tables.  `checkBodyImpl`
-- writes each before any read, except `currentModuleRef`, `matchOracle` and
-- `matchWarnings`, which the mint sets: the module id, and the `CheckRunSeed` (or, on a
-- path that does not seed, the previous record's oracle and warnings).
public export data ModuleCells = ModuleCells {
  currentScope : Ref ScopeCursor,
  -- S2-DECL (d): method occurrences whose bare spelling has two or more
  -- admitted declarations in this module's scope — (name, the occurrence's
  -- instantiated method type, its location), checked by `checkAdmittedOccObls`
  -- once the receiver has grounded.  See `recordImplObligation`.
  admittedOccObls : Ref (List (String, Mono, Option Loc)),
  curEffect : Ref (List EffRow),
  effectSummaries : SummarySolver ObligationSite,
  -- joins of alternatives that had no shape yet, newest first, decided when
  -- the binding scope they were recorded in closes (`resolvePendingJoins`)
  pendingJoinsRef : Ref (List PendingJoin),
  -- the root id of each unshaped result in `pendingJoinsRef`, and perhaps of
  -- joins since decided; `bindVar` moves an id with its root (`takeJoinsShapedBy`)
  pendingJoinRoots : Ref (Map Int Unit),
  fileValueFlows : Windowed (Option Loc, Mono, Mono),
  -- the effect scopes now open, innermost first
  openEffectScopes : Ref (List OpenEffectScope),
  -- file bounds whose row was still open when their expression was met,
  -- newest first; held until the outermost effect scope closes
  -- (`finishFileValueScope`)
  fileBoundCandidates : Ref (List FileBoundCandidate),
  -- those whose row the outermost effect scope left open too, newest first: a
  -- row no binding owns is solved once every body of the module is inferred
  -- (`settleModuleFileBounds`)
  moduleBoundCandidates : Ref (List FileBoundCandidate),
  -- the calls made inside a function's body, newest first; read when the module
  -- closes, once every function's row is settled (`settleModuleFileBounds`)
  ownCalls : Ref (List OwnCall),
  rigidEffvarsRef : Ref (Map Int Unit),
  rigidAuthvarsRef : Ref (Map Int Unit),
  -- Effect provenance: for each (binding, label key), the sites in that
  -- binding that performed the label, newest first, so a failure about the
  -- label's authority or its presence points at the call rather than at the
  -- body or its last arm (`effectSiteOf`).  Keyed `fn\tlabelKey`; the bodies
  -- of one method share a key, and their spans tell them apart.
  effectSitesRef : Ref (OrdMap (List (Authority, Option Loc))),
  -- The rows performed while no more than an open tail, newest first, each with
  -- its binding: a failure about a row solved once the module is inferred points
  -- at the call that performed it (`openSiteOf`).
  openRowSites : Ref (List (String, EffRow, Loc)),
  -- Binding names for which the scoped solver already reported a row
  -- failure, so the retained post-hoc escape walk does not report the same
  -- leak a second time.
  rowFailureReportedRef : Ref (OrdMap Unit),
  -- Every recorded (code, location, message) triple: the same diagnostic at
  -- the same span is one diagnostic, however many checks derive it.
  typeErrorKeySetRef : Ref (OrdMap Unit),
  -- Existential cells reported as escaping their scope: an obligation over
  -- one is a consequence of the escape, not a second defect.
  escapedExistentialsRef : Ref (Map Int Unit),
  -- Every cell a pattern opened for an existential binder: a report naming
  -- one says what it is (the authority of the value the arm opened), not
  -- what a signature binder is (an authority the caller chooses).
  openedAuthvarsRef : Ref (Map Int Unit),
  -- Index variables an index equality substituted a determined term for
  -- (`unifyIndex`): a report reads such a variable as the written bound it
  -- stands for, not as a bound the scope solved.
  indexSubstitutedRef : Ref (Map Int Unit),
  -- Authority variables an argument extended on the right (`base ++ suffix`),
  -- and those an interpolation hid behind a `display` that is not the
  -- prelude's (`noteArgumentShape`): what a report of a failed bound over
  -- one says the fix is, which the two terms alone do not show.
  extendedBindersRef : Ref (Map Int Unit),
  displayHiddenBindersRef : Ref (Map Int Unit),
  -- The existential cells the pattern site currently being inferred opened,
  -- parked per pattern site exactly as `patLitPending` is (`takePatLits`).
  openedExistentialsRef : Ref (List (Ref Authvar)),
  openedExistentialsStackRef : Ref (List (List (Ref Authvar))),
  recordPopRef : Ref (SpellingPop RecordInfo),
  fieldOwnersRef : Ref (OrdMap (List String)),
  dataParamKindsRef : Ref (List (TabKey, List Kind)),
  dataParamNameIndexRef : Ref (OrdMap (List (TabKey, List Kind))),  -- #2158: dataParamKindsRef's rows bucketed by `tabKeyName`, each bucket in the list's order (`tabNameIndex`), kept in lockstep at every write site (freshModuleCtx / declEnvSeedDataUniverse / recordParamKinds) so `noImplHintFor`'s bare-name membership test and a head's kind lookup (`kindScopeOf`) are O(log n) instead of an O(n) scan. Same bare-name semantics as `tabHasName` — collapses TkIdent/TkBare and module identity by design.
  dataParamPolarityIdxRef : Ref (OrdMap (List (TabKey, List Polarity))),  -- dataParamPolarityRef's entries by bare type name, in table order; written only through the polarity table writers in types/invocation_basis.mdk
  dataParamPolarityRef : Ref (List (TabKey, List Polarity)),  -- #1119 D-2: `dataParamKindsRef`'s VARIANCE twin — same key, same prepend/first-match discipline.  Written ONLY through the polarity table writers in types/invocation_basis.mdk; read through `paramPolaritiesOf` (which seeds the two write channels).
  dataParamRowAtomsRef : Ref (OrdMap (List (TabKey, List (Option (List Atom))))),  -- #2110: the atom-guarantee twin of the two above: per KRow parameter, the atoms this declaration charges at every occurrence of that parameter a value performs, `None` when it performs it nowhere.  Bucketed by `tabKeyName`, each bucket newest first (`tabNameIndexOnto`).  Read ONLY through `paramRowAtomsOf`.
  aliasTableRef : Ref AliasTable,
  numLitFromIntAnchorRef : Ref (Option MethodSchemeRow),  -- Identity-selected PRELUDE `Num.fromInt` descriptor.  Scheme, predicate identity/vector source, and method slots come from this one row.
  bodyImplEnvRef : Ref ImplEnv,
  malformedHeadsRef : Ref (Option (List (IfaceRef, List Ty))),  -- the opened heads (`openedHead`) of the impls in scope whose own check rejects them, found at the first goal that asks (`malformedHeads`)
  methodAliasEntriesRef : Ref (NameIndex MethodEntry),  -- #1386: the alias method spellings (`A.mth`, a member alias's local) this module's imports supply, each to its declaration's entry — see `aliasQualifiedMethodEntries`
  methodScopeCtxRef : Ref (Option (List Decl, List UsePath, Int)),  -- #2563: this module's decls, its imports and its ordinal, the inputs `methodScopeHere` reads at
  methodScopeMemoRef : Ref (Option (String, MethodScope), HM.HashMap String MethodScope),  -- #2563: `methodScopeAt`'s answers for the spellings this module has read  The first half is the last spelling read and its answer: one occurrence asks about its name several times in a row.
  aliasMethodOriginsRef : Ref (NameIndex String),  -- The alias-qualified method spellings this module's imports bring into scope (`import m as A` ⇒ `A.mth`, `import m.{mth as loc}` ⇒ `loc`), each mapped to the ORIGIN method name.  A projection of the same candidate rows that supply `methodAliasEntriesRef`, before the supply's per-key decision (which drops ambiguous and unresolvable keys; see `aliasMethodSpellings`), so this table is a superset of the supply's key set; read through `originMethodName`.
  implObls : Windowed UObligation,  -- the impl channel: `checkCallObligationsU` defers a goal of it that is not ground
  poisonedVars : Ref (Map Int Unit),  -- read through `isPoisoned`, written through `poisonVars`
  deferrableVarIds : Ref (Map Int Unit),  -- #838 I2: QUANTIFIED (forwarded) var ids of every generalized scheme — `undeterminedGoalExempt` defers a goal on these into the scheme
  liveMembersRef : Ref LiveMembers,  -- the types of the module's closed top-level members that generalization left a variable open in: a later group can still ground it (DICT-SEMANTICS §6.2 T2), so no boundary judges a goal on it (`liveMemberIds`)
  quiescentGoalsRef : Ref (List (GoalBoundary, UObligation)),  -- the goals on such a variable, newest first, each with its boundary (`judgeQuiescentGoals`)
  heldLiveGoalsRef : Ref (List (GoalBoundary, UObligation)),  -- the goals a boundary held without a verdict because it owns none of their variables and one is such a variable, newest first, each with that boundary (`recordLiveRoots`)
  heldWrittenGoals : Windowed HeldWrittenGoal,  -- the goals over a written context's variables that were open at its binder's close, newest first (`settleWrittenGoals`)
  annotatedGoalsRef : Ref (List AnnotatedGoal),  -- the goals that an annotation's predicates answer but for rows and authorities, newest first (`settleWrittenGoals`)
  unusedLocalGoalsRef : Ref (List UnusedGoal),  -- the goals nothing in the module answers, of the local bindings of the member being inferred that nothing has used so far (`refuseUnanswerable`)
  determinedRowsRef : Ref (Map Int (List (ImplRow, List Mono))),  -- the instance a determination commit or a boundary's verdict chose, with the goal's arguments, filed under the variable heading the goal (`fileDeterminedRow`)
  declaredSigVarIds : Ref (OrdMap Unit),  -- every variable a closed binder declares, which `matchEqPairs` and determination hold rigid: a top-level signature's, an impl head's, a method's and a generalized local's quantified variables (an annotated local's included), and a default body's receiver variables; `declareRigidVars` adds them. An expression annotation's variables are held only at their own close (`checkWrittenContext`)
  tupleCallCandidates : Ref (List (Mono, String, Option (Loc, String))),
  numlitVarLocs : Ref (Map (List Int) Unit),  -- the span of every literal (`locSpanKey`), for `numlitReframeLoc`
  patLitPending : Ref (List (Mono, Int, Option Loc)),  -- integer literal PATTERNS inferred since the enclosing pattern site began, awaiting `settlePatLits`
  patLitOpen : Ref (List Mono),  -- the types of `patLitDeferred` that were variables when `openPatLits` last read them
  patLitDeferred : Ref (List (Mono, Int, Option Loc)),  -- integer literal patterns whose scrutinee type was still unknown at their site (`settlePatLitsGo`)
  matchChecksDeferred : Ref (List (Mono, CheckedArms, Option Loc)),  -- matches whose scrutinee type was unknown after their arms (`checkDeferredMatches`)
  wholeLabelReads : Ref (List String, OrdMap WholeLabelRead),  -- each place a text authority still open was read as a whole path or program label, by where it is (`locKey`), and the places whose scope has not closed (`keepWholeLabelRead`)
  bindersWarned : Ref (OrdMap Unit),  -- where each binding with a refutable pattern already warned about is (`locKey`)
  indexDiscardsHeld : Ref (List (Mono, ModuleCtx, Expr)),  -- statements that assign to an index of a container whose type was unknown where they stand, each with its container's type (`settleIndexDiscards`)
  fieldReadsHeld : Ref (List HeldFieldRead),  -- field reads and record updates whose receiver type was unknown where they stand while several record types declare the field, newest first (`settleFieldReads`)
  numlitRanges : Ref (List (Mono, Int, Option Loc)),  -- every source integer literal's (var, value, loc), for the fixed-width range check (`checkFixedWidthLiterals`)
  wideLitRanges : Ref (List (Mono, String, Int, Int, Bool, Option Loc)),  -- every wide literal's (var, lexeme, halves, negated, loc), for `checkWideLiterals`
  numlitOpen : Ref (Map Int LitLocs),  -- the literals whose type is still an unbound variable and that no arithmetic operator has reached, filed under that variable's root id; `bindVar` moves or drops a class as it binds its root (`moveOpenLits`)
  numlitOpLocs : Ref (Map (List Int) Unit),
  numlitCtxTags : Ref (Map (List Int) JoinContext),  -- by `locSpanKey`, the last join to reach the literal
  localBindRefs : Ref (List LocalBinder),
  localSchemesOut : Ref (List (String, PubScheme, Option Loc)),  -- each local with the context its binder generalized under; not frozen
  ctorsOut : Ref (SpellingPop Scheme),  -- the constructors the module's bodies were checked against
  seedOut : Ref ModuleSeed,
  funPredicateSlotsRef : Ref (List (String, List PredicateSlot)),
  funPredicateSlotsIdxRef : Ref PredicateSlotIndex,  -- first-wins index over funPredicateSlotsRef; written only through setFunPredicateSlots, setModulePredicateSlots, or alongside the cons at setFunConstraintEntry
  statedContextRef : Ref (Map Int StatedContext),  -- the predicates each binder's declaration gives its body, by the body scope's ordinal; written only through stateContext
  funConstraintDeclaredRef : Ref (List (String, CDeclaredPrefix)),
  funConstraintDeclaredMemoRef : Ref (OrdMap (Option CDeclaredPrefix)),  -- first-match lookups over funConstraintDeclaredRef; written only through setFunConstraintDeclared, addFunConstraintDeclared and funConstraintDeclaredFor
  currentImportDefinersRef : Ref (OrdMap String),
  currentImportOriginsRef : Ref (OrdMap String),
  importedSchemeOblsRef : Ref (OrdMap (List VecObl)),  -- #1114/#845: this module's imported bindings' scheme contexts, keyed by LOCAL spelling (see importedSchemeOblEntries)
  obls : Windowed UObligation,  -- the call channel: a constrained callee's instantiated obligations (`recordCallObligations`)
  absorptions : Windowed AbsorptionEvent,  -- the atoms the row unifier absorbed into an open tail, windowed per body as `obls` is
  -- keyed by a binding's name and its `stampTopScope` id, so a `where` helper's
  -- obligations never answer for a top-level binding of its name
  schemeObligationsRef : Ref (List ((String, Int), List VecObl)),
  -- each top-level value binder's `stampTopScope` id, set once per
  -- module (checkBodyImpl) right after stamping.  registerSchemeObligations reads
  -- it to tag a top-level member's obligations with its binding id.
  schemeDefIdsRef : Ref (OrdMap Int),
  methodPredicateSlotsRef : Ref (List (String, List MethodPredicateSlot)),
  methodPredicateSlotsMemoRef : Ref (OrdMap (Option (List MethodPredicateSlot))),  -- first-match lookups over methodPredicateSlotsRef; written only through setMethodPredicateSlots, tc_decls.setMethodPredicateSlotEntry and methodPredicateSlotsFor
  currentFn : Ref String,
  residualUnivRef : Ref ImplUniverse,
  promotedRef : Ref (List String),
  fieldOwnerModulesRef : Ref (OrdMap (List String)),  -- #1597: field-owner KEY → declaring module ids, graph-global — see fieldOwnerReachable
  fieldOwnerReachRef : Ref (OrdMap Unit),  -- #1597: the module ids THIS module can reach through DUse — see declEnvSeedDataUniverse
  typeErrors : Windowed TcDiag,  -- the diagnostics to print, newest first
  typeErrorMsgSetRef : Ref (OrdMap Unit),  -- #2068: membership INDEX over typeErrors' rendered messages and message-at-site keys — see recordTypeError
  typeErrorSitesRef : Ref (OrdMap ReportSites),  -- where each message was reported, by message and help (`helpedKey`) — see recordTypeError
  exprPartsRef : Ref (Map Int (List (Loc, Loc))),  -- a span that poses one goal with others of its expression, by where it starts, with a span that stands for them all — see noteExprPart
  ambiguitySitesRef : Ref (OrdMap Bool),  -- the spans holding a `T-AMBIGUOUS-INSTANCE`, each with whether its message names the goal (`pushAmbiguityAt`)
  ambiguityVarsRef : Ref (Map Int Unit),  -- the boundary-owned variables a boundary has reported a `T-AMBIGUOUS-INSTANCE` on (`pushBoundaryAmbiguity`)
  errorsDetected : Ref Int,  -- how many errors were found, printed or not, which is what control reads (`erredDuring`)
  explainedSpans : Ref (List String),  -- the spans (`locKey`) of goals left unreported beside the diagnostic of the impl they may have wanted — see `noteMalformedImplAnswer`
  performingLocals : Ref (List (BinderId, String)),  -- the locals that keep one type for the sole reason that evaluating their right-hand side performs — see `localIsValue`
  occursCheckFailed : Ref Bool,
  currentLevel : Ref Int,
  markingRef : Ref (Option ModuleMarking),
  standaloneValuesRef : Ref (OrdMap Unit),
  methodDispatchIdxByIdRef : Ref (List ((IfaceRef, String), Int)),
  matchOracle : Ref Oracle,
  matchWarnings : Ref (List TcDiag),
  sigNameSetRef : Ref (OrdMap Unit),
  sigTyMapRef : Ref (OrdMap Ty),
  -- The module whose body `checkBodyImpl` is inferring.  Read by `recordTypeError` to tag each residual diagnostic with its
  -- module, since a `Loc` carries no file on the elaborate path and the graph's
  -- residual would otherwise be unattributable.
  currentModuleRef : Ref String,
  -- The module's constructors and variance table, read by `driveOutputsNow` into
  -- `DriveOutputs` — see `InvocationView`; read through `invocationViewOf`.
  invocationBasisRef : Ref InvocationBasis,
  -- The module's own rows of the constructor and record populations, as
  -- `appendDataUniverse` registered them: what a recorded interface replays.
  ownPopsRef : Ref (SpellingPop Scheme, SpellingPop RecordInfo),
}

-- The type environment.  Every occurrence of a variable is looked up in it, and it holds the
-- prelude and every import, so its tables are persistent maps: an insert shares the rest,
-- and an enclosing environment stays valid.  An insert replaces the entry of an equal key, so
-- an inner binding shadows an outer one.
--
-- [teAlphaLets] are the `let`s of the function body in scope, each with its right-hand side:
-- the effect analysis reads them to find the known prefix of a path or a program named by a
-- local (`let dest = "idp.example.com/page"`, then `fetch dest`).  It holds only a plain
-- variable, or a single clause without arguments, and only of the same function: a literal
-- that passes through a helper has no known prefix.
--
-- [teIsLocal] says of a name whether it denotes a local of the body now.  A local that has
-- gone out of scope is absent, because the environment is restored on return.  Only
-- `extendLocalVar` and `extendLocalVars` set it; a top-level binding, an interface method
-- and a constructor are added by `extendVar` and `extendVars`.
--
-- [teCopiedBase] is the base of the nearest variant update around, where a dotted path in
-- it made the parser write copies of the base.
public export data TcEnv = TcEnv {
  teVars : OrdMap EnvBinding,
  teCtors : SpellingPop Scheme,
  teAlphaLets : List (String, AlphaBinder),
  teIsLocal : OrdMap Bool,
  teCopiedBase : Option CopiedBase,
  teDyn : DynCtx,
}

-- The base of `C { base | a.b = e }`, whose expansion reads `base.a`.  The update takes only
-- a base that holds a `C`, so a field of a copy of it is a field of `C`, whose name and
-- record these are.
public export data CopiedBase = CopiedBase {
  cbBase : Expr,
  cbCtor : String,
  cbRecord : RecordInfo,
}

-- A chain lowered from a `do` block: the block's place, whether the block is a `defer`'s,
-- the chain itself, and whether each of the block's two reports was made, so that a later mismatch
-- in the same chain is reported plainly.  The `EDoOrigin` arm mints it, and a nested chain
-- mints its own.
public export data DoCtx = DoCtx {
  doLoc : Loc,
  doDeferred : Bool,
  doChain : Expr,
  doReported : Ref Bool,
  doUnitReported : Ref Bool,  -- whether a `Unit` statement of the block was reported
}

-- The state of one top-level binding group, minted by `processSCC` and carried
-- to the group's inference in `dcGroup`; nothing outside the group can reach it.
--   gcPendingEscapes — the retained post-hoc escape walk's findings, held until
--     the group's solver scope has closed, so the scoped report (located at the
--     call) wins and the walk adds only what the solver did not see.
--   gcBodyRows — each member's signature up to the arrow its body runs at
--     (`bodySpine`), with the row the body performs.
--   gcDeferredEscapes — each member with the atoms its body performs at an
--     authority the walk could not yet read.  The walk says nothing of them;
--     the solver's report reads them to learn the body performed the label.
--   gcDeclared — each member with the variables its signature names
--     (`smDeclaredVars`, as it stands when the group's signatures have been
--     read), so a report prints a row under the name written.
public export data GroupCtx = GroupCtx {
  gcPendingEscapes : Ref (List PendingEscape),
  gcDeferredEscapes : Ref (List (String, List Atom)),
  gcBodyRows : Ref (List (String, (Ty, EffRow))),
  gcDeclared : List (String, List (String, Mono)),
}

-- The declared variables of one method body, by the id each is known by, and the span
-- of the first unification that fixed one or made it another's.  A variable bound to
-- one the body introduced is followed under the new id.  [pwRows] are the row
-- variables of an impl's head: a unification no other row can absorb fixes one of
-- them (`fixesHeadRow`, compiler/types/tc_unify_rows.mdk), and the impl is refused for it
-- once its body is checked (`checkImplHeadRigidity`, compiler/types/tc_global.mdk).
public export data PinWatch = PinWatch {
  pwVars : Ref (List (Int, String)),
  pwRows : List (String, Ref Effvar),
  pwPins : Ref (List (String, Option Loc)),
}

-- What is unified against the type a parameter declares: a whole argument, with its
-- application, the slot's type and the argument's, all of which a mismatch inside them
-- names; or a part of an argument that builds a value, before the argument has a type.
-- Or what is unified against the type its place declares for a value returned there: that
-- type and the value's.
public export data ArgumentRead =
  | WholeArgument Expr Mono Mono
  | PartOfArgument Mono
  | ReturnedValue Mono Mono

-- The dynamic context of one inference walk: what the construct being checked
-- tells the checks below it.  A nested walk is handed an updated copy, so the
-- caller's copy is untouched when it returns and nothing is restored.  `TcEnv`
-- carries it through inference; the unification core, which takes no env,
-- takes it as its first parameter.
--   dcJoin — the construct whose alternatives a value join is equating, which
--     names the mismatch (an `if` without `else` is a missing branch).
--   dcNonCovariant — inside a non-covariant type argument, where two closed
--     effect rows must be equal and their mismatch takes the variance wording.
--   dcDo — inside a do-lowered chain: a monad-shape mismatch is reported as
--     "do requires a monad" at the block's span (`DoCtx`).
--   dcMethodMismatch — while unifying an interface default body against its
--     declared type: a leaf mismatch names the method.
--   dcCallee — while unifying one argument or result of an application, the
--     spelling of the application's head when that head is not a body-local
--     binder; a mismatch there can name a selectively imported head as the cause.
--   dcArgument — while unifying one argument of an application with the slot it
--     fills, a part of one with the slot of that part, or a returned value with the type
--     declared for it (`ArgumentRead`).
--   dcBuilding — while reading an argument that builds a value against the type
--     its parameter declares: the application's head, as `dcCallee` has it, and
--     that type.
--   dcForeignCall — while applying a function to the tuple of a call written
--     `f(a, b)`, or reading the `!` of one written `f!(a)`: the help and the edit for
--     it, which a mismatch there carries.
--   dcBlame — while a pattern meets the type of what it matches: where the part of
--     the pattern that a mismatch of two types comes from is written.
--   dcPins — inside a method body: the variables the body must leave free, and where
--     it fixed one.
--   dcGroup — inside the inference of a top-level binding group: that group's
--     record.  Absent in a tail body and anywhere outside a group.
--   dcPerformSites — inside an impl method body whose signature charges an
--     effect variable only in a result index: each call there that runs a row
--     with a variable tail, with the call's span, newest first.  The body's
--     effect checks after inference name the call that ran the variable.  The
--     one Ref is minted per such body.
--   dcForcing — the expression is evaluated while a top-level value is forced,
--     with no function around it.
--   dcBody — the body of the innermost function the expression is in.
--   dcModule — the record of the module the walk is checking (or of the stamp
--     context the drain entered).
public export data DynCtx = DynCtx {
  dcJoin : Option JoinContext,
  dcNonCovariant : Bool,
  dcDo : Option DoCtx,
  dcMethodMismatch : Option String,
  dcCallee : Option String,
  dcArgument : Option ArgumentRead,
  dcBuilding : Option (Option String, Mono),
  dcForeignCall : Option (String, Option (Loc, String)),
  dcBlame : Option (Mono -> Mono -> Option Loc),
  dcPins : Option PinWatch,
  dcGroup : Option GroupCtx,
  dcPerformSites : Option (Ref (List (Ref Effvar, Option Loc))),
  dcForcing : Bool,
  dcBody : Option Expr,
  dcModule : ModuleCtx,
}

-- The context outside every construct that sets one, in the module [mctx].
export
dynFor : ModuleCtx -> DynCtx
dynFor mctx = DynCtx {
  dcJoin = None,
  dcNonCovariant = False,
  dcDo = None,
  dcMethodMismatch = None,
  dcCallee = None,
  dcArgument = None,
  dcBuilding = None,
  dcForeignCall = None,
  dcBlame = None,
  dcPins = None,
  dcGroup = None,
  dcPerformSites = None,
  dcForcing = False,
  dcBody = None,
  dcModule = mctx,
}

-- The context of one resolver walk: what the dispatch site being resolved tells
-- the routes and diagnostics below it.  A walk that works on a site is handed an
-- updated copy.
--   sxSite — the span of the site, for a diagnostic the route solver raises where
--     it has no span argument.  The walk runs after inference, outside every
--     construct, so its module record holds no span.  Absent (a walk outside a
--     resolver drain, such as an obligation check), the diagnostic falls back to
--     `sxModule`'s `mcLoc`: the enclosing construct's during inference, none after.
--   sxInner — the notes accumulator of the running stamp: each route built below
--     the destination's top level is ORed in.  Absent outside a stamp, where the
--     notes are not wanted.
--   sxModule — the record of the module the walk resolves in (a stamp's record
--     inside the drain).
public export data SiteCtx = SiteCtx {
  sxSite : Option Loc,
  sxInner : Option (Ref Inner),
  sxModule : ModuleCtx,
}

-- The context outside every stamp and every site, in the module [mctx].
export
siteFor : ModuleCtx -> SiteCtx
siteFor mctx = SiteCtx { sxSite = None, sxInner = None, sxModule = mctx }

-- A generalized local whose scheme keeps class predicates takes one dictionary
-- parameter per predicate, exactly as a top-level binding does.  The scope-threaded
-- pre-pass renamed every candidate let binder to a name no other binder carries
-- (`freshLocalAbsName`) and marked each of its occurrences `EDictAt`, so the name
-- IS the binder's identity from there on.
public export data LocalAbs = LocalAbs {
  laScope : ScopeId,
  laSlots : List PredicateSlot,
  laParams : List String,
}

public export data LocalAbsState = LocalAbsState {
  -- binder -> its abstraction (None: generalized without predicates)
  lasBinders : Ref (OrdMap (Option LocalAbs)),
  -- binder -> occurrences inferred before the binder generalized, each with its span
  lasRecOccs : Ref (OrdMap (List (EvId, ScopeId, Option Loc))),
  -- the module being marked, the declaration of it being marked, and the next
  -- suffix each of its declarations mints, reset at each module's
  -- `beginModuleMarking`: a name is a function of its module, its declaration
  -- and the marking order inside that declaration
  lasNext : Ref (String, String, OrdMap Int),
  -- the names the module being marked has minted, newest first, reset with
  -- `lasNext`: the keys of that module's rows here and in `gsLocalIds`
  lasMinted : Ref (List String),
  -- every type variable a generalized local's scheme quantifies: no longer a
  -- monomorphic variable, so no later numeric boundary may ground it (#3516)
  lasQuantified : Ref (OrdMap Unit),
}

-- The scope an arm or a clause gives the existentials its pattern opened:
-- its body runs one level deeper, and the opened cells are raised to that
-- level, so a cell bound into anything the scope did not create — a clause
-- parameter, an enclosing binding's variable — is lowered by the ordinary
-- level discipline and found at the close.
public export data ExistentialScope = ExistentialScope (List (Ref Authvar)) Int

-- The steps of the drain, one per resolver that stamps routes and one for the literals of
-- type `Float` (DICT-SEMANTICS §6.2 T4).  They are values so that their order is stated once.
public export data StampStep =
  | SSNumlitFloats
  | SSReturnSites
  | SSBinopSites
  | SSUnopSites
  | SSArithSites
  | SSArgStamps
  | SSRecDictApps
  | SSDictApps
  | SSMethodDicts

-- Everything one module's stampers read, taken when the module finished elaborating.
--
-- `scModuleCtx` is the whole module record by reference.  The next module gets a fresh
-- record, so this one no longer changes and the drain reads the module's own tables, such
-- as `funPredicateSlotsRef`, which at graph end holds the entry module's rows only.  The
-- whole record and not chosen fields, because nothing checks which ones `entail` reads.
-- The substitution is not in it, so the drain resolves every module's goals against the
-- solution of the whole graph.
--
-- The module-input fields differ from the live record, because each is a per-module
-- table whose size grows with the graph, and holding every module's until the drain
-- would keep them all live and re-marked by every collection.  `currentModuleRef` holds
-- the module id (`stampCtxOf`).  `standaloneValuesRef` and
-- `methodDispatchIdxByIdRef` are placeholders: the drain reads the record current
-- when it began for those two (`enterStampCtx`).  The others are empty: nothing
-- the drain runs after `enterStampCtx` reads them, a reachability claim that, unlike
-- the run fields', rests on the drain's call graph and must be re-made when it grows.
-- That call graph includes the closure `scInit` holds, whose body is `tc_module`'s
-- (`initStepOf`): it reads what it captured when the module closed, never this record.
--
-- Four run fields are empty as well: `localBindRefs`, `localSchemesOut`, `ctorsOut` and `seedOut`
-- (`moduleCtxFrom`'s [entry] class).  The module's check writes them, and they are read
-- before it queues its context (`globalStanding`) or from the live record of the last
-- module checked (`captureEntryTables`); held here, every module's hover locals and
-- import seed would stay live to the drain.
public export data StampCtx = StampCtx {
  scModule : String,
  scModuleCtx : ModuleCtx,
  scRpNames : OrdMap Unit,
  scGoals : List Obligation,
  scNumlits : List (Mono, Ref (Option Float), Int, Ref Route),
  -- the spans (`locKey`) of the goals and admitted-set occurrences whose types
  -- mention a live root's variable or a poisoned one when the module closed
  -- (`liveLocsOf`), and
  -- `ModuleCells.explainedSpans`
  scLiveLocs : List String,
  -- the module's initialisation rules and order (`types/tc_init`), run after its
  -- stamp steps: given each evidence site's solved routes (`None` while unsolved), the
  -- I2 and I3 diagnostics and the placing of the module's `CrossRun.initOrdersRef` row;
  -- the same type as `tc_stamp.InitStep` (which this module cannot import): keep in step
  scInit : Option ((EvId -> Option (List Route)) -> (List TcDiag, List (String, List String) -> List (String, List String))),
}

-- A finding of the graph-end drain, under the module it belongs to: a verdict the
-- drain decides (an error in its own right) or an evidence hole (`judgeEvidence`).
-- A live one rests on what quiescence left a live root's variable
-- (`GraphRun.liveRoots`), which an importer's own error can leave unground or ground
-- wrongly, or is the hole of a goal another diagnostic explains
-- (`ModuleCells.explainedSpans`, `ModuleCells.poisonedVars`).
public export data DrainFinding = DrainFinding {
  dfModule : String,
  dfDiag : TcDiag,
  dfVerdict : Bool,
  dfLive : Bool,
}

-- The integer binding id typecheck keys a stamped reference's obligations by: the id
-- its module's top-level table holds for a `Global` name, the bare-name fallback 0
-- for a `Local`.
export
refBindingId : ModuleCtx -> String -> NameRef -> Int
refBindingId mctx x (Global _) =
  optionOr 0 (omLookup x mctx.mcCells.schemeDefIdsRef.value)
refBindingId _ _ (Local _) = 0
# DESUGAR
(DUse false (UseGroup ("types" "tc_mark_sets") ((mem "MarkSets" true) (mem "ModuleMarking" true))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "Obligation" true) (mem "EvCell" true) (mem "SiteCell" true) (mem "ObligationSite" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclaredPrefix" true) (mem "MethodPredicateSlot" true) (mem "MethodRowUniverse" true) (mem "PredicateSlot" true) (mem "ScopeGivens" true) (mem "MethodSchemeRow" true))))
(DUse false (UseGroup ("types" "tc_trace") ((mem "AssumptionTraceEntry" true) (mem "MethodReturnTraceEntry" true) (mem "NumericPredicateTraceEntry" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasOccurrence" false) (mem "DeclEnvs" true) (mem "ImplRow" true) (mem "BuiltinClasses" true) (mem "RecordInfo" true) (mem "AliasTable" true) (mem "ImplEnv" true) (mem "ImplUniverse" true) (mem "InvocationBasis" true) (mem "Kind" true) (mem "MethodEntry" true) (mem "MethodScope" true) (mem "Polarity" true))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "LiveGoal" true) (mem "AnnotatedGoal" true) (mem "GoalBoundary" true) (mem "HeldWrittenGoal" true) (mem "StatedContext" true) (mem "UnusedGoal" true))))
(DUse false (UseGroup ("types" "tc_grant_state") ((mem "GrantState" true))))
(DUse false (UseGroup ("types" "tc_held") ((mem "PendingBinder" true) (mem "JoinContext" true) (mem "AbsorptionEvent" true) (mem "CheckedArms" true) (mem "FileBoundCandidate" true) (mem "HeldFieldRead" true) (mem "LitLocs" true) (mem "LiveMembers" true) (mem "OpenEffectScope" true) (mem "OwnCall" true) (mem "WholeLabelRead" true) (mem "Windowed" true) (mem "PendingEscape" true))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "FunSlotTable" false) (mem "QualTable" false) (mem "PredicateSlotIndex" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "LocalBinder" true) (mem "ModuleSeed" true) (mem "EnvBinding" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "BinderId" true) (mem "NameRef" true) (mem "SiblingPair" true) (mem "Ty" true) (mem "UsePath" false) (mem "Route" true) (mem "EvId" true) (mem "EvTable" false) (mem "Expr" true) (mem "Loc" true) (mem "Variant" true) (mem "DataVis" true) (mem "Decl" true) (mem "TabKey" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "SummarySolver" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeCursor" true) (mem "ScopeStore" false))))
(DUse false (UseGroup ("types" "report_sites") ((mem "ReportSites" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "PubScheme" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderTypeTable" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredTable" false))))
(DData Public "GraphCtx" () ((variant "GraphCtx" (ConNamed (field "crossRun" (TyCon "CrossRun")) (field "graphRun" (TyCon "GraphRun")) (field "effectDomains" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))) (field "effectDomainIndex" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Param")))) (field "config" (TyApp (TyCon "Ref") (TyCon "TcConfig"))) (field "trace" (TyApp (TyCon "Option") (TyCon "TraceSink"))) (field "graphRejected" (TyApp (TyCon "List") (TyCon "String"))) (field "graphAliasOccurrences" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasOccurrence")))) (field "declEnvsRef" (TyApp (TyCon "Ref") (TyCon "DeclEnvs"))) (field "abstractRecordTypesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "argDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "dictEligibleRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "dictEligibleSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "builtinExternNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "promotionHarvestRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "mainSchemeRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Scheme")))) (field "markSetsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MarkSets")))) (field "typeErrorsSticky" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "typeErrorsStickyDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))) ())
(DData Public "TcConfig" () ((variant "TcConfig" (ConNamed (field "tcIoJoin" (TyApp (TyCon "List") (TyCon "Atom"))) (field "tcIoJoinProfile" (TyCon "String")) (field "tcStdlibOwned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tcFlatEntryIsStdlib" (TyCon "Bool")) (field "tcIncrements" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tcKey" (TyCon "String")) (field "tcSibling" (TyApp (TyCon "List") (TyCon "SiblingPair")))))) ())
(DData Public "SelectionNote" () ((variant "SelectionNote" (ConNamed (field "snIface" (TyCon "IfaceRef")) (field "snArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "snCandidates" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "snChosen" (TyApp (TyCon "Option") (TyCon "ImplRow")))))) ())
(DTypeAlias true "DispatchRecorder" () (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "SelectionNote")) (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyCon "Unit")))))
(DData Public "DeclarationNote" () ((variant "DeclarationNote" (ConNamed (field "dnVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "dnImpl" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplSource"))))))) ())
(DData Public "DispatchTrace" () ((variant "DispatchTrace" (ConNamed (field "dtRecorder" (TyCon "DispatchRecorder")) (field "dtSelections" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SelectionNote"))))) (field "dtDeclarations" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "DeclarationNote"))))))) ())
(DData Public "TraceSink" () ((variant "TraceSink" (ConNamed (field "tsAssumptionEnabled" (TyCon "Bool")) (field "tsAssumptionEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AssumptionTraceEntry")))) (field "tsNumericPredicateEnabled" (TyCon "Bool")) (field "tsNumericPredicateEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "NumericPredicateTraceEntry")))) (field "tsMethodReturnEnabled" (TyCon "Bool")) (field "tsMethodReturnEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "MethodReturnTraceEntry")))) (field "tsDispatch" (TyApp (TyCon "Option") (TyCon "DispatchTrace")))))) ())
(DTypeSig true "setFunConstraintDeclared" (TyFun (TyCon "ModuleCells") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))) (TyCon "Unit"))))
(DFunDef false "setFunConstraintDeclared" ((PVar "cells") (PVar "rows")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredRef")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef")) (EVar "omEmpty")))))
(DTypeSig true "addFunConstraintDeclared" (TyFun (TyCon "ModuleCells") (TyFun (TyCon "String") (TyFun (TyCon "CDeclaredPrefix") (TyCon "Unit")))))
(DFunDef false "addFunConstraintDeclared" ((PVar "cells") (PVar "name") (PVar "prefix")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredRef")) (EBinOp "::" (ETuple (EVar "name") (EVar "prefix")) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EVar "prefix"))) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef") "value"))))))
(DTypeSig true "funConstraintDeclaredFor" (TyFun (TyCon "ModuleCells") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix")))))
(DFunDef false "funConstraintDeclaredFor" ((PVar "cells") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef") "value")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "found")) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef") "value")))) (DoExpr (EVar "found"))))))
(DTypeSig true "setMethodPredicateSlots" (TyFun (TyCon "ModuleCells") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyCon "Unit")))))
(DFunDef false "setMethodPredicateSlots" ((PVar "cells") (PVar "rows") (PVar "answered")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "methodPredicateSlotsRef")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "methodPredicateSlotsMemoRef")) (EVar "answered")))))
(DTypeSig true "methodPredicateSlotsFor" (TyFun (TyCon "ModuleCells") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))
(DFunDef false "methodPredicateSlotsFor" ((PVar "cells") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "cells") "methodPredicateSlotsMemoRef") "value")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "lookupAssoc") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "cells") "methodPredicateSlotsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "methodPredicateSlotsMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "found")) (EFieldAccess (EFieldAccess (EVar "cells") "methodPredicateSlotsMemoRef") "value")))) (DoExpr (EVar "found"))))))
(DData Public "ForeignSymbol" () ((variant "ForeignSymbol" (ConNamed (field "fsExtern" (TyCon "String")) (field "fsModule" (TyCon "String")) (field "fsHeads" (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))) ())
(DData Public "CrossRun" () ((variant "CrossRun" (ConNamed (field "universeMethodRowsRef" (TyApp (TyCon "Ref") (TyCon "MethodRowUniverse"))) (field "universeMethodDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "universeDataCtors" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant"))))))) (field "universeCtorPop" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))) (field "universeRecordPop" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))) (field "builtinClassesRef" (TyApp (TyCon "Ref") (TyCon "BuiltinClasses"))) (field "crossModuleFunPredicateSlotsRef" (TyApp (TyCon "Ref") (TyCon "FunSlotTable"))) (field "crossModuleFunPredicateSlotsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "crossModuleFunConstraintDeclaredRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))))) (field "crossModuleFunConstraintDeclaredQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyCon "CDeclaredPrefix")))) (field "crossModuleMethodPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "crossModuleMethodPredicateSlotsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "coreSchemeObligationsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "crossModuleSchemeOblsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "initOrdersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "storedReadsRef" (TyApp (TyCon "Ref") (TyCon "StoredTable"))) (field "foreignSymbolsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ForeignSymbol"))))))) ())
(DData Public "GraphMarks" () ((variant "GraphMarks" (ConNamed (field "mGoals" (TyCon "Int")) (field "mNumlit" (TyCon "Int"))))) ())
(DData Public "GraphRun" () ((variant "GraphRun" (ConNamed (field "tyvarCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "effvarCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "ctorExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "patternAuthIdsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "refusedAliasesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "anyExistentialsRef" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "goals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Obligation")))) (field "numlitRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Route")))))) (field "numlitN" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "gGiven" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "ScopeGivens")))) (field "moduleRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "GraphMarks"))))) (field "stampCtxs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "StampCtx")))) (field "goalsN" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evBase" (TyCon "Int")) (field "evJudged" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evScopedJudged" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "evTable" (TyApp (TyCon "Ref") (TyCon "EvTable"))) (field "evCells" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "EvCell"))))) (field "siteCells" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyTuple (TyCon "EvId") (TyCon "SiteCell")))))) (field "scopeStore" (TyCon "ScopeStore")) (field "localAbs" (TyCon "LocalAbsState")) (field "grants" (TyCon "GrantState")) (field "binderPending" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingBinder")))) (field "binderRows" (TyApp (TyCon "Ref") (TyCon "BinderTypeTable"))) (field "binderLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "liveRoots" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono")))) (field "liveGoals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LiveGoal"))))))) ())
(DData Public "Lineage" () ((variant "Lineage" (ConNamed (field "lnEvCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "lnLocalAbs" (TyCon "LocalAbsState")) (field "lnGrants" (TyCon "GrantState")) (field "lnTyvarHigh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "lnEffvarHigh" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DData Public "Interners" () ((variant "Interners" (ConNamed (field "lineage" (TyCon "Lineage")) (field "externCatalog" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DData Public "PendingJoin" () ((variant "PendingJoin" (ConNamed (field "pjResult" (TyCon "Mono")) (field "pjValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))) (field "pjLevel" (TyCon "Int")) (field "pjContext" (TyCon "JoinContext")) (field "pjCollector" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))))) ())
(DData Public "CheckRunSeed" () ((variant "CheckRunSeed" (ConNamed (field "crsOracle" (TyCon "Oracle")) (field "crsWarnings" (TyApp (TyCon "List") (TyCon "TcDiag")))))) ())
(DData Public "ModuleCtx" () ((variant "ModuleCtx" (ConNamed (field "mcCells" (TyCon "ModuleCells")) (field "mcGraph" (TyCon "GraphCtx")) (field "mcLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mcJudged" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "ModuleCells" () ((variant "ModuleCells" (ConNamed (field "currentScope" (TyApp (TyCon "Ref") (TyCon "ScopeCursor"))) (field "admittedOccObls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "curEffect" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow")))) (field "effectSummaries" (TyApp (TyCon "SummarySolver") (TyCon "ObligationSite"))) (field "pendingJoinsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingJoin")))) (field "pendingJoinRoots" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "fileValueFlows" (TyApp (TyCon "Windowed") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) (field "openEffectScopes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "OpenEffectScope")))) (field "fileBoundCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileBoundCandidate")))) (field "moduleBoundCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileBoundCandidate")))) (field "ownCalls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "OwnCall")))) (field "rigidEffvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rigidAuthvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "effectSitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "openRowSites" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow") (TyCon "Loc"))))) (field "rowFailureReportedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrorKeySetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "escapedExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "openedAuthvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "indexSubstitutedRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "extendedBindersRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "displayHiddenBindersRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "openedExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (field "openedExistentialsStackRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))) (field "recordPopRef" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))) (field "fieldOwnersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "dataParamKindsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dataParamNameIndexRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) (field "dataParamPolarityIdxRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))))) (field "dataParamPolarityRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))) (field "dataParamRowAtomsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (field "aliasTableRef" (TyApp (TyCon "Ref") (TyCon "AliasTable"))) (field "numLitFromIntAnchorRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))) (field "bodyImplEnvRef" (TyApp (TyCon "Ref") (TyCon "ImplEnv"))) (field "malformedHeadsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))) (field "methodAliasEntriesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "NameIndex") (TyCon "MethodEntry")))) (field "methodScopeCtxRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath")) (TyCon "Int"))))) (field "methodScopeMemoRef" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "MethodScope"))) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "MethodScope"))))) (field "aliasMethodOriginsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "NameIndex") (TyCon "String")))) (field "implObls" (TyApp (TyCon "Windowed") (TyCon "UObligation"))) (field "poisonedVars" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "deferrableVarIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "liveMembersRef" (TyApp (TyCon "Ref") (TyCon "LiveMembers"))) (field "quiescentGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "GoalBoundary") (TyCon "UObligation"))))) (field "heldLiveGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "GoalBoundary") (TyCon "UObligation"))))) (field "heldWrittenGoals" (TyApp (TyCon "Windowed") (TyCon "HeldWrittenGoal"))) (field "annotatedGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AnnotatedGoal")))) (field "unusedLocalGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "UnusedGoal")))) (field "determinedRowsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "declaredSigVarIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "tupleCallCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))) (field "numlitVarLocs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit")))) (field "patLitPending" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "patLitOpen" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono")))) (field "patLitDeferred" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "matchChecksDeferred" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "CheckedArms") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "wholeLabelReads" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "WholeLabelRead"))))) (field "bindersWarned" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "indexDiscardsHeld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "ModuleCtx") (TyCon "Expr"))))) (field "fieldReadsHeld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "HeldFieldRead")))) (field "numlitRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "wideLitRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "numlitOpen" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "LitLocs")))) (field "numlitOpLocs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit")))) (field "numlitCtxTags" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "JoinContext")))) (field "localBindRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LocalBinder")))) (field "localSchemesOut" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "ctorsOut" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))) (field "seedOut" (TyApp (TyCon "Ref") (TyCon "ModuleSeed"))) (field "funPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))) (field "funPredicateSlotsIdxRef" (TyApp (TyCon "Ref") (TyCon "PredicateSlotIndex"))) (field "statedContextRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "StatedContext")))) (field "funConstraintDeclaredRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))))) (field "funConstraintDeclaredMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix"))))) (field "currentImportDefinersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "currentImportOriginsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "importedSchemeOblsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "obls" (TyApp (TyCon "Windowed") (TyCon "UObligation"))) (field "absorptions" (TyApp (TyCon "Windowed") (TyCon "AbsorptionEvent"))) (field "schemeObligationsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))))) (field "schemeDefIdsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "methodPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "methodPredicateSlotsMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "currentFn" (TyApp (TyCon "Ref") (TyCon "String"))) (field "residualUnivRef" (TyApp (TyCon "Ref") (TyCon "ImplUniverse"))) (field "promotedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "fieldOwnerModulesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "fieldOwnerReachRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrors" (TyApp (TyCon "Windowed") (TyCon "TcDiag"))) (field "typeErrorMsgSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrorSitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ReportSites")))) (field "exprPartsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Loc")))))) (field "ambiguitySitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Bool")))) (field "ambiguityVarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "errorsDetected" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "explainedSpans" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "performingLocals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "BinderId") (TyCon "String"))))) (field "occursCheckFailed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "currentLevel" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "markingRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "ModuleMarking")))) (field "standaloneValuesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "methodDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "matchOracle" (TyApp (TyCon "Ref") (TyCon "Oracle"))) (field "matchWarnings" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "sigNameSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "sigTyMapRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Ty")))) (field "currentModuleRef" (TyApp (TyCon "Ref") (TyCon "String"))) (field "invocationBasisRef" (TyApp (TyCon "Ref") (TyCon "InvocationBasis"))) (field "ownPopsRef" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))))))) ())
(DData Public "TcEnv" () ((variant "TcEnv" (ConNamed (field "teVars" (TyApp (TyCon "OrdMap") (TyCon "EnvBinding"))) (field "teCtors" (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))) (field "teAlphaLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "teIsLocal" (TyApp (TyCon "OrdMap") (TyCon "Bool"))) (field "teCopiedBase" (TyApp (TyCon "Option") (TyCon "CopiedBase"))) (field "teDyn" (TyCon "DynCtx"))))) ())
(DData Public "CopiedBase" () ((variant "CopiedBase" (ConNamed (field "cbBase" (TyCon "Expr")) (field "cbCtor" (TyCon "String")) (field "cbRecord" (TyCon "RecordInfo"))))) ())
(DData Public "DoCtx" () ((variant "DoCtx" (ConNamed (field "doLoc" (TyCon "Loc")) (field "doDeferred" (TyCon "Bool")) (field "doChain" (TyCon "Expr")) (field "doReported" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "doUnitReported" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Public "GroupCtx" () ((variant "GroupCtx" (ConNamed (field "gcPendingEscapes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingEscape")))) (field "gcDeferredEscapes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))) (field "gcBodyRows" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Ty") (TyCon "EffRow")))))) (field "gcDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))) ())
(DData Public "PinWatch" () ((variant "PinWatch" (ConNamed (field "pwVars" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))) (field "pwRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "pwPins" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))) ())
(DData Public "ArgumentRead" () ((variant "WholeArgument" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono"))) (variant "PartOfArgument" (ConPos (TyCon "Mono"))) (variant "ReturnedValue" (ConPos (TyCon "Mono") (TyCon "Mono")))) ())
(DData Public "DynCtx" () ((variant "DynCtx" (ConNamed (field "dcJoin" (TyApp (TyCon "Option") (TyCon "JoinContext"))) (field "dcNonCovariant" (TyCon "Bool")) (field "dcDo" (TyApp (TyCon "Option") (TyCon "DoCtx"))) (field "dcMethodMismatch" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcCallee" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcArgument" (TyApp (TyCon "Option") (TyCon "ArgumentRead"))) (field "dcBuilding" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Mono")))) (field "dcForeignCall" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "dcBlame" (TyApp (TyCon "Option") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "dcPins" (TyApp (TyCon "Option") (TyCon "PinWatch"))) (field "dcGroup" (TyApp (TyCon "Option") (TyCon "GroupCtx"))) (field "dcPerformSites" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "dcForcing" (TyCon "Bool")) (field "dcBody" (TyApp (TyCon "Option") (TyCon "Expr"))) (field "dcModule" (TyCon "ModuleCtx"))))) ())
(DTypeSig true "dynFor" (TyFun (TyCon "ModuleCtx") (TyCon "DynCtx")))
(DFunDef false "dynFor" ((PVar "mctx")) (ERecordCreate "DynCtx" ((fa "dcJoin" (EVar "None")) (fa "dcNonCovariant" (EVar "False")) (fa "dcDo" (EVar "None")) (fa "dcMethodMismatch" (EVar "None")) (fa "dcCallee" (EVar "None")) (fa "dcArgument" (EVar "None")) (fa "dcBuilding" (EVar "None")) (fa "dcForeignCall" (EVar "None")) (fa "dcBlame" (EVar "None")) (fa "dcPins" (EVar "None")) (fa "dcGroup" (EVar "None")) (fa "dcPerformSites" (EVar "None")) (fa "dcForcing" (EVar "False")) (fa "dcBody" (EVar "None")) (fa "dcModule" (EVar "mctx")))))
(DData Public "SiteCtx" () ((variant "SiteCtx" (ConNamed (field "sxSite" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "sxInner" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Inner")))) (field "sxModule" (TyCon "ModuleCtx"))))) ())
(DTypeSig true "siteFor" (TyFun (TyCon "ModuleCtx") (TyCon "SiteCtx")))
(DFunDef false "siteFor" ((PVar "mctx")) (ERecordCreate "SiteCtx" ((fa "sxSite" (EVar "None")) (fa "sxInner" (EVar "None")) (fa "sxModule" (EVar "mctx")))))
(DData Public "LocalAbs" () ((variant "LocalAbs" (ConNamed (field "laScope" (TyCon "ScopeId")) (field "laSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "laParams" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "LocalAbsState" () ((variant "LocalAbsState" (ConNamed (field "lasBinders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "LocalAbs"))))) (field "lasRecOccs" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EvId") (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "lasNext" (TyApp (TyCon "Ref") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Int"))))) (field "lasMinted" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "lasQuantified" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DData Public "ExistentialScope" () ((variant "ExistentialScope" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Int")))) ())
(DData Public "StampStep" () ((variant "SSNumlitFloats" (ConPos)) (variant "SSReturnSites" (ConPos)) (variant "SSBinopSites" (ConPos)) (variant "SSUnopSites" (ConPos)) (variant "SSArithSites" (ConPos)) (variant "SSArgStamps" (ConPos)) (variant "SSRecDictApps" (ConPos)) (variant "SSDictApps" (ConPos)) (variant "SSMethodDicts" (ConPos))) ())
(DData Public "StampCtx" () ((variant "StampCtx" (ConNamed (field "scModule" (TyCon "String")) (field "scModuleCtx" (TyCon "ModuleCtx")) (field "scRpNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scGoals" (TyApp (TyCon "List") (TyCon "Obligation"))) (field "scNumlits" (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Route"))))) (field "scLiveLocs" (TyApp (TyCon "List") (TyCon "String"))) (field "scInit" (TyApp (TyCon "Option") (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))))) ())
(DData Public "DrainFinding" () ((variant "DrainFinding" (ConNamed (field "dfModule" (TyCon "String")) (field "dfDiag" (TyCon "TcDiag")) (field "dfVerdict" (TyCon "Bool")) (field "dfLive" (TyCon "Bool"))))) ())
(DTypeSig true "refBindingId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Int")))))
(DFunDef false "refBindingId" ((PVar "mctx") (PVar "x") (PCon "Global" PWild)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value"))))
(DFunDef false "refBindingId" (PWild PWild (PCon "Local" PWild)) (ELit (LInt 0)))
# MARK
(DUse false (UseGroup ("types" "tc_mark_sets") ((mem "MarkSets" true) (mem "ModuleMarking" true))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "Obligation" true) (mem "EvCell" true) (mem "SiteCell" true) (mem "ObligationSite" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclaredPrefix" true) (mem "MethodPredicateSlot" true) (mem "MethodRowUniverse" true) (mem "PredicateSlot" true) (mem "ScopeGivens" true) (mem "MethodSchemeRow" true))))
(DUse false (UseGroup ("types" "tc_trace") ((mem "AssumptionTraceEntry" true) (mem "MethodReturnTraceEntry" true) (mem "NumericPredicateTraceEntry" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasOccurrence" false) (mem "DeclEnvs" true) (mem "ImplRow" true) (mem "BuiltinClasses" true) (mem "RecordInfo" true) (mem "AliasTable" true) (mem "ImplEnv" true) (mem "ImplUniverse" true) (mem "InvocationBasis" true) (mem "Kind" true) (mem "MethodEntry" true) (mem "MethodScope" true) (mem "Polarity" true))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "LiveGoal" true) (mem "AnnotatedGoal" true) (mem "GoalBoundary" true) (mem "HeldWrittenGoal" true) (mem "StatedContext" true) (mem "UnusedGoal" true))))
(DUse false (UseGroup ("types" "tc_grant_state") ((mem "GrantState" true))))
(DUse false (UseGroup ("types" "tc_held") ((mem "PendingBinder" true) (mem "JoinContext" true) (mem "AbsorptionEvent" true) (mem "CheckedArms" true) (mem "FileBoundCandidate" true) (mem "HeldFieldRead" true) (mem "LitLocs" true) (mem "LiveMembers" true) (mem "OpenEffectScope" true) (mem "OwnCall" true) (mem "WholeLabelRead" true) (mem "Windowed" true) (mem "PendingEscape" true))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "FunSlotTable" false) (mem "QualTable" false) (mem "PredicateSlotIndex" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "LocalBinder" true) (mem "ModuleSeed" true) (mem "EnvBinding" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "BinderId" true) (mem "NameRef" true) (mem "SiblingPair" true) (mem "Ty" true) (mem "UsePath" false) (mem "Route" true) (mem "EvId" true) (mem "EvTable" false) (mem "Expr" true) (mem "Loc" true) (mem "Variant" true) (mem "DataVis" true) (mem "Decl" true) (mem "TabKey" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "SummarySolver" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeCursor" true) (mem "ScopeStore" false))))
(DUse false (UseGroup ("types" "report_sites") ((mem "ReportSites" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "PubScheme" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderTypeTable" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredTable" false))))
(DData Public "GraphCtx" () ((variant "GraphCtx" (ConNamed (field "crossRun" (TyCon "CrossRun")) (field "graphRun" (TyCon "GraphRun")) (field "effectDomains" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))) (field "effectDomainIndex" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Param")))) (field "config" (TyApp (TyCon "Ref") (TyCon "TcConfig"))) (field "trace" (TyApp (TyCon "Option") (TyCon "TraceSink"))) (field "graphRejected" (TyApp (TyCon "List") (TyCon "String"))) (field "graphAliasOccurrences" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasOccurrence")))) (field "declEnvsRef" (TyApp (TyCon "Ref") (TyCon "DeclEnvs"))) (field "abstractRecordTypesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "argDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "dictEligibleRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "dictEligibleSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "builtinExternNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "promotionHarvestRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "mainSchemeRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Scheme")))) (field "markSetsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MarkSets")))) (field "typeErrorsSticky" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "typeErrorsStickyDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))) ())
(DData Public "TcConfig" () ((variant "TcConfig" (ConNamed (field "tcIoJoin" (TyApp (TyCon "List") (TyCon "Atom"))) (field "tcIoJoinProfile" (TyCon "String")) (field "tcStdlibOwned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tcFlatEntryIsStdlib" (TyCon "Bool")) (field "tcIncrements" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tcKey" (TyCon "String")) (field "tcSibling" (TyApp (TyCon "List") (TyCon "SiblingPair")))))) ())
(DData Public "SelectionNote" () ((variant "SelectionNote" (ConNamed (field "snIface" (TyCon "IfaceRef")) (field "snArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "snCandidates" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "snChosen" (TyApp (TyCon "Option") (TyCon "ImplRow")))))) ())
(DTypeAlias true "DispatchRecorder" () (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "SelectionNote")) (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyCon "Unit")))))
(DData Public "DeclarationNote" () ((variant "DeclarationNote" (ConNamed (field "dnVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "dnImpl" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplSource"))))))) ())
(DData Public "DispatchTrace" () ((variant "DispatchTrace" (ConNamed (field "dtRecorder" (TyCon "DispatchRecorder")) (field "dtSelections" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SelectionNote"))))) (field "dtDeclarations" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "DeclarationNote"))))))) ())
(DData Public "TraceSink" () ((variant "TraceSink" (ConNamed (field "tsAssumptionEnabled" (TyCon "Bool")) (field "tsAssumptionEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AssumptionTraceEntry")))) (field "tsNumericPredicateEnabled" (TyCon "Bool")) (field "tsNumericPredicateEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "NumericPredicateTraceEntry")))) (field "tsMethodReturnEnabled" (TyCon "Bool")) (field "tsMethodReturnEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "MethodReturnTraceEntry")))) (field "tsDispatch" (TyApp (TyCon "Option") (TyCon "DispatchTrace")))))) ())
(DTypeSig true "setFunConstraintDeclared" (TyFun (TyCon "ModuleCells") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))) (TyCon "Unit"))))
(DFunDef false "setFunConstraintDeclared" ((PVar "cells") (PVar "rows")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredRef")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef")) (EVar "omEmpty")))))
(DTypeSig true "addFunConstraintDeclared" (TyFun (TyCon "ModuleCells") (TyFun (TyCon "String") (TyFun (TyCon "CDeclaredPrefix") (TyCon "Unit")))))
(DFunDef false "addFunConstraintDeclared" ((PVar "cells") (PVar "name") (PVar "prefix")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredRef")) (EBinOp "::" (ETuple (EVar "name") (EVar "prefix")) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EVar "prefix"))) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef") "value"))))))
(DTypeSig true "funConstraintDeclaredFor" (TyFun (TyCon "ModuleCells") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix")))))
(DFunDef false "funConstraintDeclaredFor" ((PVar "cells") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef") "value")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "found")) (EFieldAccess (EFieldAccess (EVar "cells") "funConstraintDeclaredMemoRef") "value")))) (DoExpr (EVar "found"))))))
(DTypeSig true "setMethodPredicateSlots" (TyFun (TyCon "ModuleCells") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))) (TyCon "Unit")))))
(DFunDef false "setMethodPredicateSlots" ((PVar "cells") (PVar "rows") (PVar "answered")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "methodPredicateSlotsRef")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "methodPredicateSlotsMemoRef")) (EVar "answered")))))
(DTypeSig true "methodPredicateSlotsFor" (TyFun (TyCon "ModuleCells") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))
(DFunDef false "methodPredicateSlotsFor" ((PVar "cells") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "cells") "methodPredicateSlotsMemoRef") "value")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "lookupAssoc") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "cells") "methodPredicateSlotsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "methodPredicateSlotsMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "found")) (EFieldAccess (EFieldAccess (EVar "cells") "methodPredicateSlotsMemoRef") "value")))) (DoExpr (EVar "found"))))))
(DData Public "ForeignSymbol" () ((variant "ForeignSymbol" (ConNamed (field "fsExtern" (TyCon "String")) (field "fsModule" (TyCon "String")) (field "fsHeads" (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))) ())
(DData Public "CrossRun" () ((variant "CrossRun" (ConNamed (field "universeMethodRowsRef" (TyApp (TyCon "Ref") (TyCon "MethodRowUniverse"))) (field "universeMethodDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "universeDataCtors" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant"))))))) (field "universeCtorPop" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))) (field "universeRecordPop" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))) (field "builtinClassesRef" (TyApp (TyCon "Ref") (TyCon "BuiltinClasses"))) (field "crossModuleFunPredicateSlotsRef" (TyApp (TyCon "Ref") (TyCon "FunSlotTable"))) (field "crossModuleFunPredicateSlotsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "crossModuleFunConstraintDeclaredRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))))) (field "crossModuleFunConstraintDeclaredQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyCon "CDeclaredPrefix")))) (field "crossModuleMethodPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "crossModuleMethodPredicateSlotsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "coreSchemeObligationsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "crossModuleSchemeOblsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "initOrdersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "storedReadsRef" (TyApp (TyCon "Ref") (TyCon "StoredTable"))) (field "foreignSymbolsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ForeignSymbol"))))))) ())
(DData Public "GraphMarks" () ((variant "GraphMarks" (ConNamed (field "mGoals" (TyCon "Int")) (field "mNumlit" (TyCon "Int"))))) ())
(DData Public "GraphRun" () ((variant "GraphRun" (ConNamed (field "tyvarCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "effvarCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "ctorExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "patternAuthIdsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "refusedAliasesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "anyExistentialsRef" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "goals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Obligation")))) (field "numlitRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Route")))))) (field "numlitN" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "gGiven" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "ScopeGivens")))) (field "moduleRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "GraphMarks"))))) (field "stampCtxs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "StampCtx")))) (field "goalsN" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evBase" (TyCon "Int")) (field "evJudged" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evScopedJudged" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "evTable" (TyApp (TyCon "Ref") (TyCon "EvTable"))) (field "evCells" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "EvCell"))))) (field "siteCells" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyTuple (TyCon "EvId") (TyCon "SiteCell")))))) (field "scopeStore" (TyCon "ScopeStore")) (field "localAbs" (TyCon "LocalAbsState")) (field "grants" (TyCon "GrantState")) (field "binderPending" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingBinder")))) (field "binderRows" (TyApp (TyCon "Ref") (TyCon "BinderTypeTable"))) (field "binderLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "liveRoots" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono")))) (field "liveGoals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LiveGoal"))))))) ())
(DData Public "Lineage" () ((variant "Lineage" (ConNamed (field "lnEvCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "lnLocalAbs" (TyCon "LocalAbsState")) (field "lnGrants" (TyCon "GrantState")) (field "lnTyvarHigh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "lnEffvarHigh" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DData Public "Interners" () ((variant "Interners" (ConNamed (field "lineage" (TyCon "Lineage")) (field "externCatalog" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DData Public "PendingJoin" () ((variant "PendingJoin" (ConNamed (field "pjResult" (TyCon "Mono")) (field "pjValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))) (field "pjLevel" (TyCon "Int")) (field "pjContext" (TyCon "JoinContext")) (field "pjCollector" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))))) ())
(DData Public "CheckRunSeed" () ((variant "CheckRunSeed" (ConNamed (field "crsOracle" (TyCon "Oracle")) (field "crsWarnings" (TyApp (TyCon "List") (TyCon "TcDiag")))))) ())
(DData Public "ModuleCtx" () ((variant "ModuleCtx" (ConNamed (field "mcCells" (TyCon "ModuleCells")) (field "mcGraph" (TyCon "GraphCtx")) (field "mcLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mcJudged" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "ModuleCells" () ((variant "ModuleCells" (ConNamed (field "currentScope" (TyApp (TyCon "Ref") (TyCon "ScopeCursor"))) (field "admittedOccObls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "curEffect" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow")))) (field "effectSummaries" (TyApp (TyCon "SummarySolver") (TyCon "ObligationSite"))) (field "pendingJoinsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingJoin")))) (field "pendingJoinRoots" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "fileValueFlows" (TyApp (TyCon "Windowed") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) (field "openEffectScopes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "OpenEffectScope")))) (field "fileBoundCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileBoundCandidate")))) (field "moduleBoundCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileBoundCandidate")))) (field "ownCalls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "OwnCall")))) (field "rigidEffvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rigidAuthvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "effectSitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "openRowSites" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow") (TyCon "Loc"))))) (field "rowFailureReportedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrorKeySetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "escapedExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "openedAuthvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "indexSubstitutedRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "extendedBindersRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "displayHiddenBindersRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "openedExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (field "openedExistentialsStackRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))) (field "recordPopRef" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))) (field "fieldOwnersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "dataParamKindsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dataParamNameIndexRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) (field "dataParamPolarityIdxRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))))) (field "dataParamPolarityRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))) (field "dataParamRowAtomsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (field "aliasTableRef" (TyApp (TyCon "Ref") (TyCon "AliasTable"))) (field "numLitFromIntAnchorRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))) (field "bodyImplEnvRef" (TyApp (TyCon "Ref") (TyCon "ImplEnv"))) (field "malformedHeadsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))) (field "methodAliasEntriesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "NameIndex") (TyCon "MethodEntry")))) (field "methodScopeCtxRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath")) (TyCon "Int"))))) (field "methodScopeMemoRef" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "MethodScope"))) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "MethodScope"))))) (field "aliasMethodOriginsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "NameIndex") (TyCon "String")))) (field "implObls" (TyApp (TyCon "Windowed") (TyCon "UObligation"))) (field "poisonedVars" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "deferrableVarIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "liveMembersRef" (TyApp (TyCon "Ref") (TyCon "LiveMembers"))) (field "quiescentGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "GoalBoundary") (TyCon "UObligation"))))) (field "heldLiveGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "GoalBoundary") (TyCon "UObligation"))))) (field "heldWrittenGoals" (TyApp (TyCon "Windowed") (TyCon "HeldWrittenGoal"))) (field "annotatedGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AnnotatedGoal")))) (field "unusedLocalGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "UnusedGoal")))) (field "determinedRowsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "declaredSigVarIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "tupleCallCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))) (field "numlitVarLocs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit")))) (field "patLitPending" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "patLitOpen" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono")))) (field "patLitDeferred" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "matchChecksDeferred" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "CheckedArms") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "wholeLabelReads" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "WholeLabelRead"))))) (field "bindersWarned" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "indexDiscardsHeld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "ModuleCtx") (TyCon "Expr"))))) (field "fieldReadsHeld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "HeldFieldRead")))) (field "numlitRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "wideLitRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "numlitOpen" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "LitLocs")))) (field "numlitOpLocs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit")))) (field "numlitCtxTags" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "JoinContext")))) (field "localBindRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LocalBinder")))) (field "localSchemesOut" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "ctorsOut" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))) (field "seedOut" (TyApp (TyCon "Ref") (TyCon "ModuleSeed"))) (field "funPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))) (field "funPredicateSlotsIdxRef" (TyApp (TyCon "Ref") (TyCon "PredicateSlotIndex"))) (field "statedContextRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "StatedContext")))) (field "funConstraintDeclaredRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))))) (field "funConstraintDeclaredMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix"))))) (field "currentImportDefinersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "currentImportOriginsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "importedSchemeOblsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "obls" (TyApp (TyCon "Windowed") (TyCon "UObligation"))) (field "absorptions" (TyApp (TyCon "Windowed") (TyCon "AbsorptionEvent"))) (field "schemeObligationsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))))) (field "schemeDefIdsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "methodPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "methodPredicateSlotsMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "currentFn" (TyApp (TyCon "Ref") (TyCon "String"))) (field "residualUnivRef" (TyApp (TyCon "Ref") (TyCon "ImplUniverse"))) (field "promotedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "fieldOwnerModulesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "fieldOwnerReachRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrors" (TyApp (TyCon "Windowed") (TyCon "TcDiag"))) (field "typeErrorMsgSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrorSitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ReportSites")))) (field "exprPartsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Loc")))))) (field "ambiguitySitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Bool")))) (field "ambiguityVarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "errorsDetected" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "explainedSpans" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "performingLocals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "BinderId") (TyCon "String"))))) (field "occursCheckFailed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "currentLevel" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "markingRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "ModuleMarking")))) (field "standaloneValuesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "methodDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "matchOracle" (TyApp (TyCon "Ref") (TyCon "Oracle"))) (field "matchWarnings" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "sigNameSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "sigTyMapRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Ty")))) (field "currentModuleRef" (TyApp (TyCon "Ref") (TyCon "String"))) (field "invocationBasisRef" (TyApp (TyCon "Ref") (TyCon "InvocationBasis"))) (field "ownPopsRef" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))))))) ())
(DData Public "TcEnv" () ((variant "TcEnv" (ConNamed (field "teVars" (TyApp (TyCon "OrdMap") (TyCon "EnvBinding"))) (field "teCtors" (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))) (field "teAlphaLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "teIsLocal" (TyApp (TyCon "OrdMap") (TyCon "Bool"))) (field "teCopiedBase" (TyApp (TyCon "Option") (TyCon "CopiedBase"))) (field "teDyn" (TyCon "DynCtx"))))) ())
(DData Public "CopiedBase" () ((variant "CopiedBase" (ConNamed (field "cbBase" (TyCon "Expr")) (field "cbCtor" (TyCon "String")) (field "cbRecord" (TyCon "RecordInfo"))))) ())
(DData Public "DoCtx" () ((variant "DoCtx" (ConNamed (field "doLoc" (TyCon "Loc")) (field "doDeferred" (TyCon "Bool")) (field "doChain" (TyCon "Expr")) (field "doReported" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "doUnitReported" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Public "GroupCtx" () ((variant "GroupCtx" (ConNamed (field "gcPendingEscapes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingEscape")))) (field "gcDeferredEscapes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))) (field "gcBodyRows" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Ty") (TyCon "EffRow")))))) (field "gcDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))) ())
(DData Public "PinWatch" () ((variant "PinWatch" (ConNamed (field "pwVars" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))) (field "pwRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "pwPins" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))) ())
(DData Public "ArgumentRead" () ((variant "WholeArgument" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono"))) (variant "PartOfArgument" (ConPos (TyCon "Mono"))) (variant "ReturnedValue" (ConPos (TyCon "Mono") (TyCon "Mono")))) ())
(DData Public "DynCtx" () ((variant "DynCtx" (ConNamed (field "dcJoin" (TyApp (TyCon "Option") (TyCon "JoinContext"))) (field "dcNonCovariant" (TyCon "Bool")) (field "dcDo" (TyApp (TyCon "Option") (TyCon "DoCtx"))) (field "dcMethodMismatch" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcCallee" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcArgument" (TyApp (TyCon "Option") (TyCon "ArgumentRead"))) (field "dcBuilding" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Mono")))) (field "dcForeignCall" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "dcBlame" (TyApp (TyCon "Option") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "dcPins" (TyApp (TyCon "Option") (TyCon "PinWatch"))) (field "dcGroup" (TyApp (TyCon "Option") (TyCon "GroupCtx"))) (field "dcPerformSites" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "dcForcing" (TyCon "Bool")) (field "dcBody" (TyApp (TyCon "Option") (TyCon "Expr"))) (field "dcModule" (TyCon "ModuleCtx"))))) ())
(DTypeSig true "dynFor" (TyFun (TyCon "ModuleCtx") (TyCon "DynCtx")))
(DFunDef false "dynFor" ((PVar "mctx")) (ERecordCreate "DynCtx" ((fa "dcJoin" (EVar "None")) (fa "dcNonCovariant" (EVar "False")) (fa "dcDo" (EVar "None")) (fa "dcMethodMismatch" (EVar "None")) (fa "dcCallee" (EVar "None")) (fa "dcArgument" (EVar "None")) (fa "dcBuilding" (EVar "None")) (fa "dcForeignCall" (EVar "None")) (fa "dcBlame" (EVar "None")) (fa "dcPins" (EVar "None")) (fa "dcGroup" (EVar "None")) (fa "dcPerformSites" (EVar "None")) (fa "dcForcing" (EVar "False")) (fa "dcBody" (EVar "None")) (fa "dcModule" (EVar "mctx")))))
(DData Public "SiteCtx" () ((variant "SiteCtx" (ConNamed (field "sxSite" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "sxInner" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Inner")))) (field "sxModule" (TyCon "ModuleCtx"))))) ())
(DTypeSig true "siteFor" (TyFun (TyCon "ModuleCtx") (TyCon "SiteCtx")))
(DFunDef false "siteFor" ((PVar "mctx")) (ERecordCreate "SiteCtx" ((fa "sxSite" (EVar "None")) (fa "sxInner" (EVar "None")) (fa "sxModule" (EVar "mctx")))))
(DData Public "LocalAbs" () ((variant "LocalAbs" (ConNamed (field "laScope" (TyCon "ScopeId")) (field "laSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "laParams" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "LocalAbsState" () ((variant "LocalAbsState" (ConNamed (field "lasBinders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "LocalAbs"))))) (field "lasRecOccs" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EvId") (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "lasNext" (TyApp (TyCon "Ref") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Int"))))) (field "lasMinted" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "lasQuantified" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DData Public "ExistentialScope" () ((variant "ExistentialScope" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Int")))) ())
(DData Public "StampStep" () ((variant "SSNumlitFloats" (ConPos)) (variant "SSReturnSites" (ConPos)) (variant "SSBinopSites" (ConPos)) (variant "SSUnopSites" (ConPos)) (variant "SSArithSites" (ConPos)) (variant "SSArgStamps" (ConPos)) (variant "SSRecDictApps" (ConPos)) (variant "SSDictApps" (ConPos)) (variant "SSMethodDicts" (ConPos))) ())
(DData Public "StampCtx" () ((variant "StampCtx" (ConNamed (field "scModule" (TyCon "String")) (field "scModuleCtx" (TyCon "ModuleCtx")) (field "scRpNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scGoals" (TyApp (TyCon "List") (TyCon "Obligation"))) (field "scNumlits" (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Route"))))) (field "scLiveLocs" (TyApp (TyCon "List") (TyCon "String"))) (field "scInit" (TyApp (TyCon "Option") (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))))) ())
(DData Public "DrainFinding" () ((variant "DrainFinding" (ConNamed (field "dfModule" (TyCon "String")) (field "dfDiag" (TyCon "TcDiag")) (field "dfVerdict" (TyCon "Bool")) (field "dfLive" (TyCon "Bool"))))) ())
(DTypeSig true "refBindingId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Int")))))
(DFunDef false "refBindingId" ((PVar "mctx") (PVar "x") (PCon "Global" PWild)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value"))))
(DFunDef false "refBindingId" (PWild PWild (PCon "Local" PWild)) (ELit (LInt 0)))
