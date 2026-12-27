# META
source_lines=1250
stages=DESUGAR,MARK
# SOURCE
-- tc_state: mints, copies and carries of the state records (including `emptyShadowDicts`, the
-- check-run and module seed mints `seedCheckRun` and `plainModuleSeed`, and the span carries
-- `sameSpan`, `mctxAt`, `dynAt`, `envAt` with their `IfSome` forms), the process interners cell and
-- its high-water carries to and from a graph run (`raiseToHighWater`, `noteHighWater`), and the
-- `Windowed` channel ops.
--
-- Spec: TYPECHECK-CONTRACTS section 5; CELL-LIFETIMES.md.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_env`, `tc_diag`,
-- `tc_scope`, `tc_unify`, `tc_decls_variance`, `tc_decls_types`, `tc_decls`, `tc_foreign`,
-- `tc_solve_givens`, `tc_solve_entail`, `tc_solve`, `tc_solve_check`, `tc_shadow`, `tc_grants`,
-- `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`,
-- `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_mono.{locEq, monoScheme, tconBuiltin}
import frontend.ast.{
  Decl(..), Loc(..), TyConOrigin(..), defaultReceiverDict, Ns(..), mkIdent
}
import types.repr.{IfaceRef(..), Scheme(..), Tyvar(..)}
import types.effect_solver as EffectSolver
import types.tc_types.{
  emptyMethodRowUniverse, noLiveMembers, qualEmpty, MethodRowUniverse(..),
  AliasTable(..), AssumptionTraceEntry(..), BuiltinClasses(..),
  CheckRunSeed(..), ClassEnv(..), CrossRun(..), DataEnv(..), DeclEnvs(..),
  DeclEnvSeedAcc(..), DriveInputs(..), DynCtx(..), GrantState(..), GraphCtx(..),
  GraphRun(..), ImplEnv(..), ImplScope(..), ImplUniverse(..), Interners(..),
  InvocationBasis(..), InvocationView(..), Lineage(..), LocalAbsState(..),
  MethodEnv(..), ModuleCells(..), ModuleCtx(..), ModuleSeed(..),
  NumericPredicateTraceEntry(..), ShadowDicts(..), SigVars(..), TcConfig(..),
  TcEnv(..), TraceSink(..), Resting(..), Windowed(..), StampCtx, UObligation,
  funSlotTableOf, predicateSlotIndexOf
}
import map as M
import map.{Map}
import list.{dropWhile, splitAt, take}
import types.evidence.{EvidenceBinderId(..), ScopeId(..)}
import types.scopes.{
  DefaultBodyIdentity(..), ScopeCursor(..), ScopeOwner(..), ScopeStore
}
import types.scopes as Scopes
import frontend.exhaust.{OracleAcc, buildOracle, buildOracleOver, builtinOracle}
import hash_map as HM
import support.name_index.{niEmpty}
import support.ordmap.{omEmpty, omKeys}
import support.util.{allList, filterList, joinWith, preludeModuleId, reverseL}
import types.effect_rows.{Atom}
import types.registry.{mregEmpty, regEmpty, spEmpty, SpellingPop, spInsert}
import types.runtime_types.{emptyBinderTypes}
import types.stored_reads.{emptyStored}

export
callUOblsWindow : ModuleCtx -> Int -> List UObligation
callUOblsWindow mctx mark = wWindow mctx.mcCells.obls mark

-- The entries a channel gained since `mark` — this module's own, in the order the
-- per-module list used to hold them.  [now] is the channel's length, read off its own
-- counter: measuring the RUN-WIDE list here instead made every windowed read cost the
-- whole graph, which is the module-count superlinearity #2724 measures.
export
moduleWindow : Int -> Int -> List a -> List a
moduleWindow now mark xs = take (now - mark) xs

-- The oracle and warnings [m] holds: the seed of a module checked without one
-- (`cmCheckWorker` and the two core passes), which carries them forward unchanged.
export
checkRunResidue : ModuleCtx -> CheckRunSeed
checkRunResidue m = CheckRunSeed {
  crsOracle = m.mcCells.matchOracle.value,
  crsWarnings = m.mcCells.matchWarnings.value,
}

-- #415 item 1: the seeding PREAMBLE every runtime-seeded entry point runs before its
-- typecheck pass — the head half of the sandwich whose tail is `runFinalChecks`.
-- [oracleDecls] is the decl set the ctor oracle is built from: the ONE axis the callers
-- legitimately differ on (the flat paths pass the program; checkModuleFullDiags builds its
-- oracle over its own decls FIRST, then the drive's accumulated public data decls, through
-- `seedCheckRunOver` — see the P0-9 note there, that order is load-bearing).
-- The module's mint (`checkBodyImpl`) installs the seed: this oracle and an empty
-- warnings list.
export
seedCheckRun : List Decl -> CheckRunSeed
seedCheckRun oracleDecls = CheckRunSeed {
  crsOracle = buildOracle oracleDecls,
  crsWarnings = [],
}

-- `seedCheckRun (front ++ ds)`, where [acc] is `oracleAccExtend` applied to the
-- decls [ds] in order: the tables of the drive's accumulated data decls, which the
-- module fold threads as a value beside the modules it has checked.
--
-- An accumulator a drive grows module by module is a value extended only through its
-- own `extend`, owned either by the fold that threads it or by a `CrossRun` ref minted
-- fresh per drive.  No reader re-derives what it covers from a list: a cache keyed on
-- a summary of the list, such as its length, answers a different list with the same
-- summary from the first list's tables.
export
seedCheckRunOver : OracleAcc -> List Decl -> CheckRunSeed
seedCheckRunOver acc front = CheckRunSeed {
  crsOracle = buildOracleOver acc front,
  crsWarnings = [],
}

-- Builds [ctx]'s record, with the two module tables the drain reads taken from
-- [saved], the record current when the drain began: the stamp context holds no
-- module's tables of its own (`StampCtx`).  Returns that record, which the walk that
-- follows runs in.
export
enterStampCtx : ModuleCtx -> StampCtx -> ModuleCtx
enterStampCtx saved ctx =
  -- Deferred goals read `gGiven` through their captured scopes;
  -- the record's `currentModuleRef` is the legacy routing context.
  let s = ctx.scModuleCtx
  moduleCtxFrom False s s saved s s

-- Persistent per-run universe accumulators for the multi-module path. The
-- four core accumulators grow ONE module at a time, appended in
-- checkBodyImpl's Module arm and consumed by MEMBERSHIP/EXISTENCE/by-unique-
-- key LOOKUP readers only, so appending a module's contribution is
-- byte-identical to rebuilding over the full universe. They survive
-- per-module `freshModuleCtx`, are cleared per RUN by `mintGraphCtx`,
-- and are seeded by the core pass.
--   * interface-method names: not an accumulator; `methodCandsAt` reads
--     `deMethods` at the reader's ordinal.
--     (Do not add an impl KEY-BUCKET accumulator beside this list: all three
--     boolean existence reads read the module-scoped `bodyImplEnvRef` instead
--     (`ieImplExistsForHead`), and a cumulative topological PREFIX is the wrong
--     universe for that test -- see `docs/spec/SHADOW-SEMANTICS.md`'s
--     closure-vs-prefix distinction.)
--   * interface name -> REQUIRED-method names, read via checkImplCompletenessMap's
--     ceRequiredAt lookup on CE (typecheck.mdk:23989/6924). Interface names are
--     NOT globally unique across modules (only within one) -- the correction,
--     and the #1258 defect it fixed, are recorded at
--     compiler/TYPECHECK-TARGET-ARCHITECTURE.md:3499.
--   * interface-method NAME -> (iface name, iface typarams, declared method
--     Ty). Method names are NOT globally unique (two interfaces may each
--     declare the same method), so this one is not an accumulator: stage K's
--     `deMethods` holds every declaration and the reading module's scope
--     picks one per spelling (`methodScopeAt`).
--
-- The keyed impl universe for the obligation checkers
-- (checkImplObligations / checkCallObligations): three refs keyed for
-- O(1)/O(log N) lookup, grown ONE module at a time in
-- `appendUniverseAccums`, consumed by the keyed checkers (implMatchesU /
-- oblCallVerdict / findMatchingImplReqsU). Same
-- lifecycle as above. Head-tag alignment: `headTyconTy` (impl side) and
-- `headTyconMono` (goal side) agree on the head's SPELLING, not its origin —
-- see `dispHeadTab` for the measurement. The one deliberate non-identity:
-- `findMatchingImplReqsU` canonicalizes overlapping impls to the
-- MOST-SPECIFIC match (a soundness fix), not an order-invariant coherence
-- argument.
--   * concrete-head impls: keyed by (interface, receiver-head), each bucket
--     in forward declaration order
--   * headless-receiver impls (TyVar / function / empty receiver): keyed by
--     iface, match ANY receiver. Almost always empty (`impl Foo a` -- the
--     overlapping-impls / parse fixtures are the only corpus sources), but
--     MUST be kept: dropping them would change the impl match from True to
--     False on such a program.
--   * iface name -> SET of its impls' concrete head tags (headless, arrow-
--     and effect-headed impls excluded — this is the acceptance census, not
--     a dispatch table)
--
-- Persistent per-run DATA-universe accumulators for the multi-module path.
-- Five structures persist (records / fieldOwners / dataParamKinds /
-- aliasTable / ctor ENV), seeded by the core pass, grown ONE module at a
-- time by `appendDataUniverse`. Module k sees published interfaces 1..k-1,
-- never its own twice. Copied into `freshModuleCtx`-wiped working refs and
-- OVERLAID with prog0. First-wins order preserved: accumulated
-- [pub_{k-1}..pub_1] + overlay prog0 -> [prog0, pub_{k-1}..pub_1], the same
-- order the old left fold yielded. Stored tyvar ids never leak (every
-- reader refreshes them); only the count shifts (registered once, not per
-- module), invisible via ppMono/ppScheme normalization. Survive per-module
-- `freshModuleCtx`; cleared per RUN by `mintGraphCtx`.

-- C5: method name → dispatch-arg index, built graph-wide from ALL interface decls
-- (so a PRELUDE method like Foldable's `toList` — absent from a user module's own
-- decls — still resolves its index during that module's check).  Set per module by
-- checkModuleFullImpl from [implDecls].  Independent of `methodEntryHere`.

-- Persistent per-run dispatch-index accumulator for the multi-module path: the
-- IDENTITY-KEYED `universeMethodDispatchIdxByIdRef`, copied into
-- `methodDispatchIdxByIdRef`.  It is grown ONE module at a time in
-- `appendUniverseAccums`, before the Module arm copies it, so module k sees interfaces
-- 1..k including its own; a per-module rebuild over every earlier module's decls would
-- be O(N²) on the emit path (#154).  The key carries the declaring interface's identity
-- (`IfaceRef`, `irOrigin` included), so the pick between two same-named methods'
-- dispatch indices is not a first-wins `lookupAssoc` over registration order:
-- `dispatchIdxScoped` asks for ONE declaration, the one `methodIfaceHere` says this
-- module admits.  A prior module's entry that this
-- module cannot name is unreachable by construction rather than merely unqueried.
-- Survives per-module `freshModuleCtx`; cleared per
-- RUN by `mintGraphCtx`; seeded by the core pass (also Module mode).

-- INITIAL construction only, exactly as `initialGraphCtx` is: a driver that never
-- calls `buildDeclEnvs` reads an empty graph, on which every `declEnvsOrdOf`
-- misses.  See `declEnvsOrdOf` for why a miss is fail-CLOSED.
emptyDeclEnvs : DeclEnvs
emptyDeclEnvs = DeclEnvs {
  deModules = [],
  deOrdIndex = omEmpty,
  deDefiners = omEmpty,
  deAmbigValues = omEmpty,
  deAllDecls = [],
  deData = emptyDataEnv,
  deImpls = emptyImplEnv,
  deIfaces = emptyClassEnv,
  deMethods = emptyMethodEnv,
  deKindsBefore = omEmpty,
  deNameIndexBefore = omEmpty,
  dePolaritiesBefore = omEmpty,
  deAtomsBefore = omEmpty,
  deOwnersBefore = omEmpty,
  deOwnerModules = omEmpty,
  deReach = omEmpty,
  deScopes = omEmpty,
  deAliasesBefore = omEmpty,
  deAliasesAcyclic = False,
  deAliasesByName = omEmpty,
  deOverlayIdx = omEmpty,
}

export
emptyDeclEnvSeedAcc : DeclEnvSeedAcc
emptyDeclEnvSeedAcc = DeclEnvSeedAcc {
  dsKAcc = [],
  dsOAcc = omEmpty,
  dsNAcc = omEmpty,
  dsKinds = omEmpty,
  dsOwners = omEmpty,
  dsNames = omEmpty,
}

export
plainModuleSeed : List (String, Scheme) -> ModuleSeed
plainModuleSeed schemes = ModuleSeed {
  msSchemes = schemes,
  msImportedValues = omEmpty,
  msImportedNames = omEmpty,
  msImportedExterns = omEmpty,
  msImportedDictNames = [],
  msSuppliers = None,
}

-- ── A-3.2a (#1112): the `DataEnv` slice ─────────────────────────────────────
-- This index is deliberately syntactic: an identity-keyed table over the raw
-- `Variant`/`Field`/`Ty` declaration nodes, carrying no elaborated
-- `Scheme`/`RecordInfo`/`Mono`. Elaborating (`registerAllData`,
-- `insertCtorPop`, `insertRecordPop`) writes `ModuleCtx`/`GraphCtx.crossRun` refs as
-- a side effect (`recordParamKinds`, `registerRecordInfoKeyed`, alias
-- resolution through `ModuleCells.mcCells.aliasTableRef`) and emits diagnostics
-- deduped per module (`ModuleCells.mcCells.typeErrorMsgSetRef`, reset by `freshModuleCtx`).
-- `buildDeclEnvs` runs in the driver preamble, before any module's own state
-- exists, so calling those functions here would merge the diagnostic dedupe
-- scope across the whole module graph and relocate the push outside any
-- module's harvest window — strictly fewer diagnostics on a program that is
-- rejected today, the loud-to-silent shape this repo's ladder counts as a
-- severity increase.
--
-- Visibility divergence: `buildDataEnv` folds every decl, private included,
-- so `deFieldOwnerIdents` is a superset of a visibility-filtered reader. The
-- field-owner seed is built from `declEnvRowVisible` over the per-module rows
-- instead, because `DataEnv` is ordinal-free and cannot answer a visibility
-- question — reading `deFieldOwnerIdents` unfiltered would let a private
-- record in an unrelated module vote in `resolveFieldByOwners`'s ambiguity
-- test.
--
-- Latent divergence, noted rather than fixed: `addCtorIdentRaw` (below)
-- upserts unconditionally, unlike `spInsert`'s upsert-by-identity.
-- `buildDataEnv` folds `deAllDecls` exactly once, so no producer re-presents
-- the same identity today — a future caller folding a decl list twice would
-- need the same guard.

export
emptyDataEnv : DataEnv
emptyDataEnv = DataEnv {
  deTypes = [],
  deCtorIdents = omEmpty,
  deRecordIdents = omEmpty,
  deFieldOwnerIdents = omEmpty,
  deAliases = [],
}

export
emptyImplEnv : ImplEnv
emptyImplEnv = ImplEnv {
  ieRows = [],
  ieRequiring = [],
  ieConcrete = mregEmpty,
  ieHeadless = mregEmpty,
  ieByHead = mregEmpty,
  ieRequiringByHead = mregEmpty,
  ieOwned = M.empty,
  ieScope = ScopeAll,
  ieMalformedHeads = False,
  ieWrongCount = [],
}

export
emptyClassEnv : ClassEnv
emptyClassEnv = ClassEnv { ceRows = [], ceByKey = regEmpty, ceAcyclic = False }

-- the blank line above is load-BEARING — do not close the gap.  Same trap
-- A-3.2a's own banner documents: a doctest's expected output runs to the end
-- of the contiguous comment run, so without this blank line the CE-BLOCK-END
-- banner is absorbed into the ungraded-kind doctest's expected value and it
-- FAILS with `expected == actual` plus the banner spliced in.  MEASURED on
-- this branch while writing this unit — not a borrowed warning.
-- ── CE-BLOCK-END ─────────────────────────────────────────────────

export
emptyMethodEnv : MethodEnv
emptyMethodEnv = MethodEnv {
  meByName = omEmpty,
  meExports = omEmpty,
  meIfaceExports = omEmpty,
  meIfaceKeys = omEmpty,
  meCoreIfaceSet = omEmpty,
  meSubjectExports = omEmpty,
  meSubjectIfaceExports = omEmpty,
}

-- The configuration before any drive has built one: no IO join, no profile, nothing
-- owned by the stdlib.
emptyTcConfig : TcConfig
emptyTcConfig = TcConfig {
  tcIoJoin = [],
  tcIoJoinProfile = "",
  tcStdlibOwned = omEmpty,
  tcFlatEntryIsStdlib = False,
  tcIncrements = omEmpty,
  tcCompiled = omEmpty,
  tcKey = "\n\n",
  tcSibling = [],
}

-- The drive's configuration: [ioJoin], the atoms `IO` joins under the selected
-- profile, the profile's name, and the stdlib ownership.
export
tcConfigOf : List Atom -> DriveInputs -> TcConfig
tcConfigOf ioJoin inputs = TcConfig {
  tcIoJoin = ioJoin,
  tcIoJoinProfile = inputs.diProfileName,
  tcStdlibOwned = inputs.diStdlibOwned,
  tcIncrements = inputs.diIncrements,
  tcCompiled = inputs.diCompiled,
  tcFlatEntryIsStdlib = inputs.diFlatEntryIsStdlib,
  tcKey =
    "\{inputs.diProfileName}\n\{inputs.diFlatEntryIsStdlib}\n\{joinWith "," (omKeys inputs.diStdlibOwned)}",
  tcSibling = inputs.diSibling,
}

-- A graph record with every field fresh and [run] as its graph run: the process's
-- first record, before any drive, and the base each mint builds on.  [ctors] is the
-- builtin constructor map (always `builtinCtors`), a parameter for the reason
-- `freshCrossRun` states: the `interners` initializer must name `builtinCtors` in its
-- own body.
export
initialGraphCtx : SpellingPop Scheme -> GraphRun -> GraphCtx
initialGraphCtx ctors run = GraphCtx {
  crossRun = freshCrossRun ctors,
  graphRun = run,
  effectDomains = Ref [],
  effectDomainIndex = Ref omEmpty,
  config = Ref emptyTcConfig,
  trace = None,
  graphRejected = [],
  declEnvsRef = Ref emptyDeclEnvs,
  abstractRecordTypesRef = Ref omEmpty,
  argDispatchIdxByIdRef = Ref [],
  dictEligibleRef = Ref [],
  dictEligibleSetRef = Ref omEmpty,
  builtinExternNamesRef = Ref omEmpty,
  promotionHarvestRef = Ref omEmpty,
  mainSchemeRef = Ref None,
  markSetsRef = Ref None,
  typeErrorsSticky = Ref False,
  typeErrorsStickyDiags = Ref [],
}

-- The process's interners (see `Interners`): the lineage objects and the extern
-- catalog of the graph record a drive continues from.  The drive's mint, the record
-- past the core pass each write it (`noteInterners`), so the next mint continues
-- from the last of them.  Before any drive they are a fresh record's.
export
interners : Ref Interners
interners = Ref (internersOf (initialGraphCtx builtinCtors (freshGraphRun ())))

export
internersOf : GraphCtx -> Interners
internersOf c = Interners {
  lineage = Lineage {
    lnEvCounter = c.graphRun.evCounter,
    lnLocalAbs = c.graphRun.localAbs,
    lnGrants = c.graphRun.grants,
    lnTyvarHigh = Ref 0,
    lnEffvarHigh = Ref 0,
  },
  externCatalog = c.builtinExternNamesRef,
}

-- [c] becomes the record the next drive continues from: the interners take its
-- lineage objects and extern catalog, and keep the process's counter high-water.
export
noteInterners : GraphCtx -> Unit
noteInterners c =
  let high = interners.value.lineage
  let next = internersOf c
  interners := Interners { next |
    lineage = Lineage { next.lineage |
      lnTyvarHigh = high.lnTyvarHigh,
      lnEffvarHigh = high.lnEffvarHigh,
    },
  }

-- A serving drive's type and effect variables start above every id a serving drive
-- before it ended at, so no variable it mints shares an id with one a served
-- interface holds: the existential and pattern-authority tables are keyed by those
-- ids.
export
raiseToHighWater : GraphCtx -> Unit
raiseToHighWater gctx =
  let lineage = interners.value.lineage
  let r = gctx.graphRun
  r.tyvarCounter := max r.tyvarCounter.value lineage.lnTyvarHigh.value
  r.effvarCounter := max r.effvarCounter.value lineage.lnEffvarHigh.value

-- A tree file carries authority cells in addition to schemes and existential
-- ids. A reader must start above the variable ids allocated by this drive.
-- Reserve before mintGraphCtx so the served evidence lies below the new
-- drive's cell arrays and above any held prelude segment.
export
reserveModuleEvidence : Int -> Int -> Int
reserveModuleEvidence floor count =
  let counter = interners.value.lineage.lnEvCounter
  let first = max floor counter.value
  counter := first + count
  first

export
interfaceHighWater : Unit -> Int
interfaceHighWater _ =
  let lineage = interners.value.lineage
  max lineage.lnTyvarHigh.value lineage.lnEffvarHigh.value

-- Interfaces read from files hold existential and pattern-authority ids no drive of
-- this process minted; those ids come from the effect-variable counter, and a file's
-- [high] is the largest of them.  Raising the high-water to [high] starts every later
-- serving drive above them.  One bound covers both counters.  A quantified id is not
-- counted: `tc_unify.mdk:instantiate` replaces it by a fresh variable.
export
raiseHighWaterTo : Int -> Unit
raiseHighWaterTo high =
  let lineage = interners.value.lineage
  lineage.lnTyvarHigh := max lineage.lnTyvarHigh.value high
  lineage.lnEffvarHigh := max lineage.lnEffvarHigh.value high

export
noteHighWater : GraphCtx -> Unit
noteHighWater gctx =
  let lineage = interners.value.lineage
  let r = gctx.graphRun
  lineage.lnTyvarHigh := max lineage.lnTyvarHigh.value r.tyvarCounter.value
  lineage.lnEffvarHigh := max lineage.lnEffvarHigh.value r.effvarCounter.value

-- A test probe's graph record: every field fresh, as a process's first record.
export
probeGraphCtx : Unit -> GraphCtx
probeGraphCtx _ = initialGraphCtx builtinCtors (freshGraphRun ())

-- [g] with fresh cross-module accumulators and a fresh graph run: the record a test
-- probe's next phase runs in, keeping [g]'s other fields.
export
freshSubRecordsOf : GraphCtx -> GraphCtx
freshSubRecordsOf g = GraphCtx { g |
  crossRun = freshCrossRun builtinCtors,
  graphRun = freshGraphRun (),
}

-- dict-passing state (the typed pipeline's `=>`-constraint layer):
--   funConstraintsRef: constrained fn name → its constraints' quantified tyvar
--                      ids (one per `=>` constraint, in slot order) — a call site
--                      maps each to its fresh instantiation var to pick a route.
--   pendingDictApps  : a constrained-fn occurrence's routes ref + the instantiated
--                      constraint monos, resolved to RKey/RDict after inference.

-- WS-1b: the program decls (interfaces) the supers-expansion reads.  Set by each
-- graph driver before inference; read by inferDictAtFound
-- to expand a call site's constraint slots with their transitive supers.  Read-only
-- during inference, so it needs no reset-lifecycle care.

-- WS-1b: the USER-module interface names (NOT core/prelude).  Super-expansion is
-- gated to user interfaces only: a prelude super chain (Ord requires Eq) is already
-- serviced by arg-tag dispatch and is NOT dict-passed on the eval path, so adding an
-- Eq slot to `clamp : Ord a =>` would desync its def arity from its arg-tag call sites
-- (the prior-attempt clamp regression).  User interfaces (Sub requires Sup) ARE
-- dict-passed and need the super slot.  Set by elaborateModules.

-- #11 soundness (native obligation hole): the INTERFACE names of a constrained
-- fn's `=>` constraints, slot-parallel to funConstraintsRef's ids.  funConstraintsRef
-- keeps only the tyvar ids (enough to pick a dict route); but to record a real impl
-- obligation when a constrained fn is INSTANTIATED at a concrete type (`g = f "hello"`
-- where `f : Num a => a -> a`), the call site needs the iface ("Num") so it can check
-- `Num String` against the impl table.  funConstraintsRef CANNOT supply that name —
-- it holds tyvar ids and nothing else — which is exactly why this separate
-- funConstraintIfacesRef table exists: it is the one that carries the iface name into
-- the constraint-obligation check.  Populated at the SAME
-- three sites as funConstraintsRef (registerMember / registerInferredFor /
-- seedDictAritiesFromSigs), with the SAME cross-module accumulate+reseed lifecycle.

-- a constrained-fn CALL site's instantiated constraint obligations: (iface, the
-- call's instantiated constraint mono).  Resolved after inference (when the mono is
-- ground) by checkCallObligations — a CONCRETE-head mono with no matching impl is an
-- ERROR; a still-polymorphic head is DEFERRED (left to a further-out caller).  This
-- is the compiler analog of the oracle's constraint_obligations + check_constraint_
-- obligations: pendingDictApps routes the dict, this list checks the impl exists.

wNew : Unit -> Windowed a
wNew _ = Windowed { items = Ref [], n = Ref 0, resting = Ref [] }

-- the ONLY extend.
export
wPush : Windowed a -> a -> Unit
wPush w x =
  w.items := x :: !w.items
  w.n := !w.n + 1

-- O(1) length snapshot, replacing a channel's `…N.value` read.
export
wMark : Windowed a -> Int
wMark w = !w.n

-- recover exactly the items pushed since [mark], newest-first like the channel itself
-- (they sit at the front, so `take` takes them without reordering).
export
wWindow : Windowed a -> Int -> List a
wWindow w mark = take (!w.n - mark) !w.items

-- `wWindow` less the entries that rest (`wRest`), for the boundary that closed at the
-- current level.
export
wLive : ModuleCtx -> Windowed a -> Int -> List a
wLive mctx w mark =
  let (live, _, _) = liveSince mctx w mark
  live

-- Puts to rest the entries of [w] since [mark] that [restsOn] gives variables for: no
-- closing of a local boundary does anything with one while those are as `Resting` says.
export
wRest : ModuleCtx ->
  Windowed a ->
  Int ->
  (a -> Option (List (Ref Tyvar))) ->
  Unit
wRest mctx w mark restsOn =
  let (entries, known, older) = liveSince mctx w mark
  let sorted (live, cells, some) x = match restsOn x
    None => (x :: live, cells, some)
    Some on => (live, on ++ cells, True)
  let (live, cells, some) = fold sorted ([], known, False) entries
  if some then
    w.resting :=
      Resting {
          rsFrom = mark,
          rsTo = !w.n,
          rsLive = reverseL live,
          rsOlder = older,
          rsOn = map snd (distinctCells cells),
        }
        :: dropWhile (r => r.rsFrom >= mark) w.resting.value

-- The entries of [w] since [mark] that do not rest, the variables the others rest on, and
-- the channel below [mark].
liveSince : ModuleCtx -> Windowed a -> Int -> (List a, List (Ref Tyvar), List a)
liveSince mctx w mark = go !w.n !w.items w.resting.value [] []
  where
    go now xs (r :: rest) chunks cells
      | r.rsFrom >= mark =
        if allList (isDeeperThanOwner mctx) r.rsOn then
          go
            r.rsFrom
            r.rsOlder
            rest
            (r.rsLive :: take (now - r.rsTo) xs :: chunks)
            (r.rsOn ++ cells)
        else
          go r.rsFrom r.rsOlder rest (take (now - r.rsFrom) xs :: chunks) cells
    go now xs _ chunks cells =
      let (oldest, older) = splitAt (now - mark) xs
      (fold (later chunk => chunk ++ later) oldest chunks, cells, older)

-- Whether the variable is free and below neither the level the boundary closing at the
-- current one owns nor an enclosing binder's.
export
isDeeperThanOwner : ModuleCtx -> Ref Tyvar -> Bool
isDeeperThanOwner mctx cell = match cell.value
  Unbound _ level => level > mctx.mcCells.currentLevel.value + 1
  Link _ => False

-- The free variables of [cells], each once with its id.
export
distinctCells : List (Ref Tyvar) -> List (Int, Ref Tyvar)
distinctCells cells =
  let add byId cell = match cell.value
    Unbound id _ => M.insert id cell byId
    Link _ => byId
  M.entries (fold add M.empty cells)

-- the WHOLE channel, newest-first, with no copy — the unwindowed read `wWindow w 0`
-- performs (take n items).  For a per-binding reader of a module-wide channel
-- (methodOccArgPairs) that copy is a quadratic; this is the same list wWindow would
-- have rebuilt.
export
wAll : Windowed a -> List a
wAll w = !w.items

-- for an error-rollback window (inferUserImplBodies): capture both refs together.
export
wSnapshot : Windowed a -> (List a, Int)
wSnapshot w = (!w.items, !w.n)

-- the ONLY rollback.
export
wRestore : Windowed a -> (List a, Int) -> Unit
wRestore w snap =
  w.items := fst snap
  w.n := snd snap
  w.resting := filterList (r => r.rsTo <= snd snap) w.resting.value

-- #1114: re-push a list of items in order, for a GROUND-PRESERVING rollback (DICT
-- §4.2 D6(b)) — `wRestore` to the snapshot, then `wPushAll` the subset the policy
-- keeps.  Monomorphic recursion, not a fold over a prelude method: this runs inside
-- the per-module inference path (compiler/AGENTS.md's hot-helper rule).
export
wPushAll : Windowed a -> List a -> Unit
wPushAll _ [] = ()
wPushAll w (x :: rest) =
  wPush w x
  wPushAll w rest

-- the empty shadow-dict stamp: an unconstrained standalone, or a route that resolves to
-- nothing.  Byte-identical to the `([], [])` this returned before the vectors joined it.
export
emptyShadowDicts : ShadowDicts
emptyShadowDicts = ShadowDicts { sdMonos = [], sdIfaces = [], sdArgVecs = [] }

-- #11 soundness (native obligation hole, ALWAYS-ON, independent of the dict-
-- elaboration machinery): per top-level binding, the deferred impl obligations it
-- generalizes over — (iface, the quantified-var id the obligation discriminates on).
-- Populated UNCONDITIONALLY at generalization in processSCC/processTopGroups (unlike
-- funPredicateSlotsRef, which the check path leaves empty because inferred-constraint
-- registration is gated on dictEligibleSetRef).  At a USE site (inferVar) the binding's
-- entry is freshened through the call's instantiation subst and checked against the
-- impl table — inferred constraints carried
-- on a scheme and re-checked at every instantiation.

-- E6 (module emit path only): funPredicateSlotsRef is wiped by `freshModuleCtx` at the start
-- of EACH module's typecheck, but a cross-module `=>`-constrained CALL site (entry
-- calling an imported function) must still find the callee's generalized constraint
-- slots so inferDictAt records a real pendingDictApp (→ the call gets its dict ARG).
-- The cross-run carrier accumulates every module's predicates across the graph;
-- checkModuleFullImpl re-seeds the per-run carrier after reset.  The defining
-- module's complete record, registered first, wins lookupPredicateSlots first-match.
-- WS-2/D2: module-attributed mirror of the bare cross-run carrier.  Keyed by
-- (owning module id, fn name) so the dictionary pass sizes a definition off the entry of
-- the module that defines it.  Without this, two distinct top-level fns sharing a bare name but with
-- different `=>`-constraint arity (e.g. `wrap : Tag a => …` in module A vs
-- `wrap : (P a, Q a) => …` in module B) both land in the bare cross-module table;
-- a bare-name-only scope keeps both, and
-- dictArityOf's first-match returns the WRONG module's arity → a call site in A's
-- importer is sized to B's 2 dict params (over-application) → run-path crash while
-- the emit path's arg-stamp recovers (the §1 D2 repro).  Populated per-module in
-- checkModuleFullImpl (each fn DEFINED in this module's program is attributed to mid);
-- consumed by `selfDeclArities`.  The bare cross-run carrier is kept — the
-- per-module reseed at checkModuleFullImpl:7546 needs the bare form for the current
-- module's E6 cross-module call-site discovery.
-- Predicate interface identity is stored in the same cross-module carrier record as
-- its arguments and ids; there is no slot-parallel interface accumulator.
-- the two stay aligned across a bare-name cross-module collision (a foreign same-named
-- fn of different `=>`-arity must not contribute its ifaces).  Populated/reset in
-- lockstep with the ids qual ref (checkModuleFullImpl / elaborateModules).
-- WS-2/D2: the current module's imported VALUE name → its source module id (the dotted
-- id its `import` form names == the loader mid == the qual tables' DEFINER key for a
-- DIRECT import).  Lets inferDictAtFound resolve a cross-module constrained callee's
-- dict arity by MODULE IDENTITY (the (definer,name)-keyed qual tables) instead of the
-- bare-name first-match over the jointly-seeded funConstraintsRef — which picks the
-- MOST-RECENTLY-PREPENDED same-named entry, i.e. a FOREIGN module's same-named function when the
-- importer merely imports a different one.  That bare-name collision is an
-- observable run-crash today (`applied non-function`) on `medaka run` of a direct
-- cross-module import of two same-named, different-`=>`-arity constrained fns, while
-- `check` accepts and `build` is saved by universal mangling.  Set per-module in
-- checkModuleFullImpl from the program's DUse decls; only EXPLICIT imports
-- (UseName/UseGroup/UseAlias) are mapped — a wildcard `import mod.*` can't enumerate
-- names here, and a re-exported fn's import source ≠ its definer, so both fall back to
-- the bare table (correct, byte-identical; the qual path is the fix for the common
-- direct-import case).  Reset by `freshModuleCtx` (per module).

-- WS-1c: the third field is the slot-parallel interface-name list (one per mono),
-- so resolveDictApps can resolve an UNDETERMINED top-level constraint (a constraint
-- tyvar pinned by neither arg nor result) by counting that interface's impls: sole
-- impl → a concrete RKey to it; ≥2 → an AmbiguousImpl error.  Recorded from the same
-- expanded (iface, id) pairing inferDictAtFound already builds for recordCallObligations.

-- #1161 (F-3a-ii): the FOURTH field is the slot-parallel GOAL VECTOR list — for each
-- slot, the whole predicate's instantiated argument vector (`Ix a Char` at `a = Int`
-- ⇒ `[Int, Char]`).  Slots 2/3 are unchanged and remain the authority on slot COUNT
-- and ORDER; this field only widens the GOAL each slot's route is selected with, so
-- emitted dict arity is untouched (dictArityOf/dictPass/scopeArities read
-- funConstraintsRef, not this).  A slot with nothing better to offer carries the
-- singleton `[its own mono]`, which reduces the vector path to the scalar one term
-- for term — see routesOfMonosTopV.

-- PERF: this channel's length in O(1) — same O(N²)-per-group length scan the call
-- channel had before it was ported onto `Windowed` (see `wMark` above).
-- The pending dict-app channel rides `Windowed` too (see the dict-app field below); mutated ONLY
-- by `freshModuleCtx` and `pushDictApp`.

-- Construct every field-Ref fresh (each reproduces its former top-level ref's initial);
-- the constructor is exhaustive, which is the property that matters.
-- [ctors] is the builtin constructor map (always `builtinCtors`) and is a parameter
-- rather than a direct `builtinCtors` reference on purpose: the `interners` cell is
-- a nullary top-level binding, a global initialized eagerly at startup, and the
-- backends order those globals by the value globals each initializer names
-- (`eagerVars`, backend/emit_support.mdk).  A read hidden inside this function is
-- invisible to that order, so the cell would be initialized before `builtinCtors` and
-- read a zero: a null dereference at wasm instantiate, and a silent zero on native
-- until the first drive's mint overwrites it.  Taking the map as an argument puts
-- `builtinCtors` in that initializer's own body
-- (`initialGraphCtx builtinCtors`).
freshCrossRun : SpellingPop Scheme -> CrossRun
freshCrossRun ctors = CrossRun {
  universeMethodRowsRef = Ref emptyMethodRowUniverse,
  universeMethodDispatchIdxByIdRef = Ref [],
  universeDataCtors = Ref [],
  universeCtorPop = Ref ctors,
  universeRecordPop = Ref spEmpty,
  builtinClassesRef = Ref emptyBuiltinClasses,
  crossModuleFunPredicateSlotsRef = Ref (funSlotTableOf []),
  crossModuleFunPredicateSlotsQualRef = Ref qualEmpty,
  crossModuleFunConstraintDeclaredRef = Ref [],
  crossModuleFunConstraintDeclaredQualRef = Ref qualEmpty,
  crossModuleMethodPredicateSlotsRef = Ref [],
  crossModuleMethodPredicateSlotsQualRef = Ref qualEmpty,
  coreSchemeObligationsRef = Ref omEmpty,
  crossModuleSchemeOblsQualRef = Ref qualEmpty,
  initOrdersRef = Ref [],
  storedReadsRef = Ref emptyStored,
  foreignSymbolsRef = Ref omEmpty,
}

-- Source-location attribution: the span of the innermost construct around a check
-- is the module record's `mcLoc`.  A construct hands the checks below it a copy
-- carrying its own span (`mctxAt`); nothing restores it, because the caller's copy
-- never changed.  `IfSome` keeps the enclosing span when the construct has none.
-- The copy is the four-field record (the module's cells are one shared
-- `ModuleCells`), and a construct whose span is the enclosing one (an `ELoc` under
-- a construct that names the same span) hands on the record it was given.
export
mctxAt : Option Loc -> ModuleCtx -> ModuleCtx
mctxAt loc mctx =
  if sameSpan loc mctx.mcLoc then mctx else { mctx | mcLoc = loc }

sameSpan : Option Loc -> Option Loc -> Bool
sameSpan None None = True
sameSpan (Some a) (Some b) = locEq a b
sameSpan None (Some _) = False
sameSpan (Some _) None = False

export
mctxAtIfSome : Option Loc -> ModuleCtx -> ModuleCtx
mctxAtIfSome None mctx = mctx
mctxAtIfSome loc mctx = mctxAt loc mctx

export
dynAt : Option Loc -> DynCtx -> DynCtx
dynAt loc dyn =
  if sameSpan loc dyn.dcModule.mcLoc then
    dyn
  else
    { dyn | dcModule = { dyn.dcModule | mcLoc = loc } }

export
dynAtIfSome : Option Loc -> DynCtx -> DynCtx
dynAtIfSome None dyn = dyn
dynAtIfSome loc dyn = dynAt loc dyn

-- The context a body meets its declared type in: an obligation posed here is
-- about what the body, whose span [dyn] is at, performs.
export
dynJudging : DynCtx -> DynCtx
dynJudging dyn =
  { dyn | dcModule = { dyn.dcModule | mcJudged = dyn.dcModule.mcLoc } }

export
envAt : Option Loc -> TcEnv -> TcEnv
envAt loc env =
  if sameSpan loc env.teDyn.dcModule.mcLoc then
    env
  else
    { env |
      teDyn = { env.teDyn | dcModule = { env.teDyn.dcModule | mcLoc = loc } },
    }

export
envAtIfSome : Option Loc -> TcEnv -> TcEnv
envAtIfSome None env = env
envAtIfSome loc env = envAt loc env

export
renderEvidenceBinder : GraphCtx -> EvidenceBinderId -> String
renderEvidenceBinder gctx (EvidenceBinderId sid ordinal) =
  match (Scopes.scopeFrame (currentScopeStore gctx ()) sid).sfOwner
    BindingOwner owner => dictParamName owner ordinal
    ImplMethodOwner _ owner => dictParamName owner ordinal
    LocalBindingOwner owner => dictParamName owner ordinal
    DefaultBodyOwner owner =>
      if ordinal == defaultReceiverOrdinal then
        defaultReceiverDict owner.dbiMethod
      else
        dictParamName owner.dbiMethod ordinal
    _ => panic "evidence binder outside binding scope"

export
freshGraphRun : Unit -> GraphRun
freshGraphRun _ = GraphRun {
  -- From 1: `CSlot.csId` 0 is a predicate over no type variable.
  tyvarCounter = Ref 1,
  effvarCounter = Ref 0,
  ctorExistentialsRef = Ref Map.empty,
  patternAuthIdsRef = Ref Map.empty,
  anyExistentialsRef = Ref False,
  goals = Ref [],
  numlitRefs = Ref [],
  numlitN = Ref 0,
  gGiven = Ref Map.empty,
  moduleRanges = Ref [],
  stampCtxs = Ref [],
  goalsN = Ref 0,
  evCounter = Ref 0,
  evBase = 0,
  evJudged = Ref 0,
  evScopedJudged = Ref [],
  evTable = Ref [],
  evCells = Ref (arrayMake 0 None),
  siteCells = Ref (arrayMake 0 None),
  scopeStore = Scopes.freshScopeStore (),
  localAbs = freshLocalAbsState (),
  grants = freshGrantState (),
  binderPending = Ref [],
  binderRows = Ref emptyBinderTypes,
  binderLog = Ref [],
  liveRoots = Ref [],
  liveNumRoots = Ref [],
  liveNumGoals = Ref [],
  liveGoals = Ref [],
}

-- Scope storage is graph-owned; this accessor keeps the request store explicit
-- at service calls without allocating or threading it through inference.
export
currentScopeStore : GraphCtx -> Unit -> ScopeStore
currentScopeStore gctx _ = gctx.graphRun.scopeStore

-- Start a new graph lineage from [lineage], the interners' (the run
-- most recently minted or restored).  The evidence ORDINAL continues from that run's counter, so an
-- id minted from here does not repeat one the previous drive's tree holds, and a
-- stray read of such an id fails loudly instead of answering for another node.
-- What is indexed by ordinal is not carried: `evBase`
-- moves up to the counter and `evCells` starts empty, so a long-lived process's
-- arrays span one graph rather than its whole life.
--
-- Nothing reads the cell arrays across a new lineage.  Every driver's mint
-- (`mintGraphCtx`) starts one before it marks.  Trees outlive their drive only
-- through the facts the drive returned, so a caller that runs a second elaboration
-- before it reads the first's trees keeps the first's facts.
--
-- The binder-name state and the name-keyed grant tables belong to the lineage.
export
graphLineageRun : Lineage -> GraphRun
graphLineageRun lineage =
  let n = lineage.lnEvCounter.value
  let base = n
  let localAbs = lineage.lnLocalAbs
  let fresh = freshGraphRun ()
  let grants = { lineage.lnGrants |
    gsOccs = fresh.grants.gsOccs,
    gsGrantOnly = fresh.grants.gsGrantOnly,
  }
  fresh.evCounter := n
  -- The cells below the base belong to an earlier drive, which judged them or never
  -- solved them; this drive judges only the cells of its own lineage.
  fresh.evJudged := base
  -- The binder names survive; the quantified ids do not: they are type-variable
  -- ids, and the fresh run restarts the counter that minted them.
  localAbs.lasQuantified := omEmpty
  -- A saved module brings its own grant occurrences. The sourceless variables
  -- also start afresh: inference registers them under ids the restarted counter mints
  -- again.  Nor do the method-body binders, keyed by the ordinals of a scope store
  -- this run starts afresh.  Nor do the file bounds, keyed by site: a check of the
  -- module adds its own, whose variables are this drive's, and a bound an earlier
  -- check left would be read against them.  A served module's come back with its
  -- trees.  The tables keyed by names are kept (`GrantState`).
  grants.gsSourceless := Map.empty
  grants.gsBodies := Map.empty
  grants.gsBounds := omEmpty
  grants.gsValueBounds := omEmpty
  GraphRun { fresh |
    localAbs = localAbs,
    grants = grants,
    evBase = base,
  }

-- Interface parameter kinds are not a cell of this record: `checkGradedImplTys` reads
-- stage K's `CE`, and a second table would be a second source of truth (design law L1).

-- Construct every field fresh (each reproduces its former top-level ref's initial).
-- no count here, deliberately: a number written into this comment has twice gone stale
-- without anyone touching the record — once by inheriting an already-wrong figure, once
-- when a whole-file reflow moved the indentation this recipe anchors on.  Derive it:
--   sed -n '/^public export data ModuleCells = ModuleCells {$/,/^}/p' compiler/types/tc_types.mdk \
--     | grep -cE '^  [a-zA-Z][A-Za-z0-9_]* : '            # fields
--   ... | grep -cE '^  [a-zA-Z][A-Za-z0-9_]* : Ref '      # of which Refs
-- Both anchors are load-bearing.  The END anchor is `/^}/`: this record's closing brace
-- sits at column 0, so `/^  }/` misses it and the range runs on into the next record
-- instead.  The FIELD anchor is TWO leading spaces; the four-space form this recipe
-- once used matches nothing and silently returns 0.
-- A derivation is only honest if someone ran it — so run it, don't read a number here.
-- The module fields start empty except the four the mint is given: the graph record,
-- the module id and the seed's oracle and warnings.  A mint is outside every construct,
-- so it holds no span.
export
freshModuleCtx : GraphCtx -> CheckRunSeed -> String -> ModuleCtx
freshModuleCtx gctx seed mid = ModuleCtx {
  mcCells = freshModuleCells seed mid,
  mcGraph = gctx,
  mcLoc = None,
  mcJudged = None,
}

freshModuleCells : CheckRunSeed -> String -> ModuleCells
freshModuleCells seed mid = ModuleCells {
  currentScope = Ref ScopeClosed,
  admittedOccObls = Ref [],
  curEffect = Ref [],
  effectSummaries = EffectSolver.newSolver (),
  pendingJoinsRef = Ref [],
  pendingJoinRoots = Ref M.empty,
  fileValueFlows = wNew (),
  openEffectScopes = Ref [],
  fileBoundCandidates = Ref [],
  moduleBoundCandidates = Ref [],
  rigidEffvarsRef = Ref Map.empty,
  rigidAuthvarsRef = Ref Map.empty,
  effectSitesRef = Ref omEmpty,
  openRowSites = Ref [],
  rowFailureReportedRef = Ref omEmpty,
  typeErrorKeySetRef = Ref omEmpty,
  escapedExistentialsRef = Ref Map.empty,
  openedAuthvarsRef = Ref Map.empty,
  indexSubstitutedRef = Ref Map.empty,
  extendedBindersRef = Ref Map.empty,
  displayHiddenBindersRef = Ref Map.empty,
  openedExistentialsRef = Ref [],
  openedExistentialsStackRef = Ref [],
  recordPopRef = Ref spEmpty,
  fieldOwnersRef = Ref omEmpty,
  dataParamKindsRef = Ref [],
  dataParamNameIndexRef = Ref omEmpty,
  dataParamPolarityIdxRef = Ref omEmpty,
  dataParamPolarityRef = Ref [],
  dataParamRowAtomsRef = Ref omEmpty,
  aliasTableRef =
    Ref AliasTable { atRows = [], atByName = omEmpty, atRowLed = False },
  numLitFromIntAnchorRef = Ref None,
  bodyImplEnvRef = Ref emptyImplEnv,
  malformedHeadsRef = Ref None,
  methodAliasEntriesRef = Ref niEmpty,
  methodScopeCtxRef = Ref None,
  methodScopeMemoRef = Ref (None, HM.new ()),
  aliasMethodOriginsRef = Ref niEmpty,
  implObls = wNew (),
  poisonedVars = Ref Map.empty,
  deferrableVarIds = Ref Map.empty,
  liveMembersRef = Ref noLiveMembers,
  quiescentGoalsRef = Ref [],
  heldLiveGoalsRef = Ref [],
  heldWrittenGoals = wNew (),
  annotatedGoalsRef = Ref [],
  determinedRowsRef = Ref Map.empty,
  declaredSigVarIds = Ref omEmpty,
  tupleCallCandidates = Ref [],
  numlitVarLocs = Ref Map.empty,
  numlitRanges = Ref [],
  wideLitRanges = Ref [],
  patLitPending = Ref [],
  patLitDeferred = Ref [],
  patLitOpen = Ref [],
  matchChecksDeferred = Ref [],
  wholeLabelReads = Ref ([], omEmpty),
  bindersWarned = Ref omEmpty,
  indexDiscardsHeld = Ref [],
  fieldReadsHeld = Ref [],
  numlitOpen = Ref M.empty,
  numlitOpLocs = Ref Map.empty,
  numlitCtxTags = Ref M.empty,
  localBindRefs = Ref [],
  localSchemesOut = Ref [],
  ctorsOut = Ref spEmpty,
  seedOut = Ref (plainModuleSeed []),
  funPredicateSlotsRef = Ref [],
  funPredicateSlotsIdxRef = Ref (predicateSlotIndexOf []),
  statedContextRef = Ref Map.empty,
  funConstraintDeclaredRef = Ref [],
  funConstraintDeclaredMemoRef = Ref omEmpty,
  currentImportDefinersRef = Ref omEmpty,
  currentImportOriginsRef = Ref omEmpty,
  importedSchemeOblsRef = Ref omEmpty,
  obls = wNew (),
  absorptions = wNew (),  -- #839 2a: resets per module for free via this whole-record re-mint
  schemeObligationsRef = Ref [],
  schemeDefIdsRef = Ref omEmpty,
  methodPredicateSlotsRef = Ref [],
  methodPredicateSlotsMemoRef = Ref omEmpty,
  currentFn = Ref "",
  residualUnivRef = Ref emptyImplUniverse,
  promotedRef = Ref [],
  fieldOwnerModulesRef = Ref omEmpty,
  fieldOwnerReachRef = Ref omEmpty,
  typeErrors = wNew (),
  typeErrorMsgSetRef = Ref omEmpty,
  typeErrorSitesRef = Ref omEmpty,
  exprPartsRef = Ref Map.empty,
  ambiguitySitesRef = Ref omEmpty,
  ambiguityVarsRef = Ref Map.empty,
  errorsDetected = Ref 0,
  explainedSpans = Ref [],
  performingLocals = Ref [],
  occursCheckFailed = Ref False,
  currentLevel = Ref 0,
  markingRef = Ref None,
  standaloneValuesRef = Ref omEmpty,
  methodDispatchIdxByIdRef = Ref [],
  matchOracle = Ref seed.crsOracle,
  matchWarnings = Ref seed.crsWarnings,
  sigNameSetRef = Ref omEmpty,
  sigTyMapRef = Ref omEmpty,
  currentModuleRef = Ref mid,
  invocationBasisRef = Ref (RecordedBasis (InvocationView [] [] [])),
  ownPopsRef = Ref (spEmpty, spEmpty),
}

-- The record a drive starts from in the graph record [gctx]: the prelude's, whose
-- declarations the runtime catalog's signatures read, with an empty oracle and no
-- warnings.
export
initialModuleCtx : GraphCtx -> ModuleCtx
initialModuleCtx gctx = blankModuleCtx gctx preludeModuleId

-- A fresh record for the module [mid] in [gctx], with an empty oracle and no warnings.
export
blankModuleCtx : GraphCtx -> String -> ModuleCtx
blankModuleCtx gctx mid =
  freshModuleCtx
    gctx
    CheckRunSeed { crsOracle = builtinOracle (), crsWarnings = [] }
    mid

-- The module-field partition, written once: every field of `ModuleCtx` and of its
-- `ModuleCells` by class, each taken from the argument its class names (the cells field
-- by field in `moduleCellsFrom`).  A mint makes every field fresh (`freshModuleCtx`),
-- taking the module id and the oracle and warnings from its seed; every other
-- whole-record operation is a call of this function.
--   [run] — what the module's inference, its channels and its stampers accumulate, the
--     graph record they accumulate in (`mcGraph`), and the span of the construct around
--     a check (`mcLoc`, none in every record passed here).  A carry takes a fresh
--     record's, minted in the graph it is given; a stamp context takes the
--     module's own (shared); the drain's enter takes the stamp context's.
--   [tables] — the module's declared tables and its match oracle and warnings.  A carry
--     copies the module's; a stamp context drops them.
--   [drain] — the two tables the stampers read (`standaloneValuesRef`,
--     `methodDispatchIdxByIdRef`).  As [tables], except that the drain's enter takes the
--     live record's: a stamp context holds none of its own.
--   [ident] — the module id and the invocation view.  As [tables].
--   [entry] — what no stamper reads: a module's own check does, and a drive's caller
--     from the record of the last module checked (`captureEntryTables`): the locals a
--     hover shows (`localBindRefs`, `localSchemesOut`, `ctorsOut`) and the import seed (`seedOut`).  A
--     carry takes a fresh record's; a stamp context drops them, since every module's
--     would otherwise stay live until the drain; the drain's enter takes the stamp
--     context's.
-- With [detach] every field of the last four classes is a fresh `Ref` over the
-- source's value, so later writes on either side do not reach the other.
export
moduleCtxFrom : Bool ->
  ModuleCtx ->
  ModuleCtx ->
  ModuleCtx ->
  ModuleCtx ->
  ModuleCtx ->
  ModuleCtx
moduleCtxFrom detach run tables drain ident entry = ModuleCtx {
  mcCells =
    moduleCellsFrom
      detach
      run.mcCells
      tables.mcCells
      drain.mcCells
      ident.mcCells
      entry.mcCells,
  mcGraph = run.mcGraph,
  mcLoc = run.mcLoc,
  mcJudged = run.mcJudged,
}

moduleCellsFrom : Bool ->
  ModuleCells ->
  ModuleCells ->
  ModuleCells ->
  ModuleCells ->
  ModuleCells ->
  ModuleCells
moduleCellsFrom detach run tables drain ident entry = { run |
  sigNameSetRef = refFrom detach tables.sigNameSetRef,
  sigTyMapRef = refFrom detach tables.sigTyMapRef,
  matchOracle = refFrom detach tables.matchOracle,
  matchWarnings = refFrom detach tables.matchWarnings,
  standaloneValuesRef = refFrom detach drain.standaloneValuesRef,
  methodDispatchIdxByIdRef = refFrom detach drain.methodDispatchIdxByIdRef,
  currentModuleRef = refFrom detach ident.currentModuleRef,
  invocationBasisRef = refFrom detach ident.invocationBasisRef,
  localBindRefs = refFrom detach entry.localBindRefs,
  localSchemesOut = refFrom detach entry.localSchemesOut,
  ctorsOut = refFrom detach entry.ctorsOut,
  seedOut = refFrom detach entry.seedOut,
}

refFrom : Bool -> Ref a -> Ref a
refFrom detach r = if detach then Ref r.value else r

-- A record with fresh run cells in the graph record [gctx] and [m]'s table, drain and
-- ident cells copied by value (later writes on either side do not reach the other):
-- what a test probe runs in.  It shares nothing with [m]; `mctxAt` is what shares
-- `mcCells`.
export
carryModuleCtx : GraphCtx -> ModuleCtx -> ModuleCtx
carryModuleCtx gctx m =
  let fresh = initialModuleCtx gctx
  moduleCtxFrom True fresh m m m fresh

export
emptySigVars : SigVars
emptySigVars = SigVars {
  svRows = [],
  svAuths = [],
  svKinds = [],
  svAlias = None,
}

freshLocalAbsState : Unit -> LocalAbsState
freshLocalAbsState _ = LocalAbsState {
  lasBinders = Ref omEmpty,
  lasRecOccs = Ref omEmpty,
  lasNext = Ref ("", "", omEmpty),
  lasMinted = Ref [],
  lasQuantified = Ref omEmpty,
}

freshGrantState : Unit -> GrantState
freshGrantState _ = GrantState {
  gsOccs = Ref Map.empty,
  gsGrantOnly = Ref Map.empty,
  gsTopIds = Ref omEmpty,
  gsLocalIds = Ref omEmpty,
  gsMethods = Ref omEmpty,
  gsBodies = Ref Map.empty,
  gsLastInst = Ref None,
  gsLastMethodInst = Ref None,
  gsSourceless = Ref Map.empty,
  gsFresh = Ref 0,
  gsBounds = Ref omEmpty,
  gsValueBounds = Ref omEmpty,
  gsPassingModule = Ref "",
  gsPassingValueBounds = Ref omEmpty,
  gsPlacedValues = Ref omEmpty,
  gsPlacedBodies = Ref omEmpty,
}

export
emptyBuiltinClasses : BuiltinClasses
emptyBuiltinClasses = BuiltinClasses {
  bcNum = OriginUnresolved,
  bcEq = OriginUnresolved,
  bcOrd = OriginUnresolved,
  bcSemigroup = OriginUnresolved,
  bcNumPresent = False,
  bcEqPresent = False,
  bcOrdPresent = False,
  bcSemigroupPresent = False,
  bcPreludeSeeded = False,
}

export
dictParamName : String -> Int -> String
dictParamName fn slot = "$dict_\{fn}_\{intToString slot}"

-- The evidence-binder ordinal a default body's receiver is registered under.  Real
-- slots count up from 0, so a negative ordinal can never alias one.
export
defaultReceiverOrdinal : Int
defaultReceiverOrdinal = -1

export
emptyImplUniverse : ImplUniverse
emptyImplUniverse = ImplUniverse ScopeAll mregEmpty mregEmpty

-- builtin constructors available without the prelude (mirrors initial_env)
export
builtinCtors : SpellingPop Scheme
builtinCtors =
  fold
    (pop n =>
      spInsert
        (mkIdent NsCtor OriginBuiltin n)
        n
        "Bool"
        (monoScheme (tconBuiltin "Bool"))
        pop)
    spEmpty
    ["True", "False"]

-- Mint the drive's graph record, once, at the head of `graphPreamble`, from the
-- drive's [inputs] and the interners, and nothing else of an earlier
-- drive: a long-lived process (LSP, playground, snapshot runner, `medaka test`)
-- drives repeatedly, and drive K+1 must not start from drive K's residue.  Every
-- field is fresh (`initialGraphCtx`) except the trace sink,
-- which is this drive's, the extern catalog, which is the interners' (a union over
-- the process; see `noteBuiltinExternNames`), and `graphRun`, a new lineage from
-- the interners' (`graphLineageRun`).  The record is returned, and the
-- drive continues from it; the interners take its lineage and catalog.
export
mintGraphCtx : DriveInputs -> GraphCtx
mintGraphCtx inputs =
  let carried = interners.value
  let base = initialGraphCtx builtinCtors (graphLineageRun carried.lineage)
  let gctx = GraphCtx { base |
    trace = inputs.diTrace,
    graphRejected = inputs.diRejected,
    builtinExternNamesRef = carried.externCatalog,
  }
  noteInterners gctx
  gctx
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_mono") ((mem "locEq" false) (mem "monoScheme" false) (mem "tconBuiltin" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "TyConOrigin" true) (mem "defaultReceiverDict" false) (mem "Ns" true) (mem "mkIdent" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Scheme" true) (mem "Tyvar" true))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseGroup ("types" "tc_types") ((mem "emptyMethodRowUniverse" false) (mem "noLiveMembers" false) (mem "qualEmpty" false) (mem "MethodRowUniverse" true) (mem "AliasTable" true) (mem "AssumptionTraceEntry" true) (mem "BuiltinClasses" true) (mem "CheckRunSeed" true) (mem "ClassEnv" true) (mem "CrossRun" true) (mem "DataEnv" true) (mem "DeclEnvs" true) (mem "DeclEnvSeedAcc" true) (mem "DriveInputs" true) (mem "DynCtx" true) (mem "GrantState" true) (mem "GraphCtx" true) (mem "GraphRun" true) (mem "ImplEnv" true) (mem "ImplScope" true) (mem "ImplUniverse" true) (mem "Interners" true) (mem "InvocationBasis" true) (mem "InvocationView" true) (mem "Lineage" true) (mem "LocalAbsState" true) (mem "MethodEnv" true) (mem "ModuleCells" true) (mem "ModuleCtx" true) (mem "ModuleSeed" true) (mem "NumericPredicateTraceEntry" true) (mem "ShadowDicts" true) (mem "SigVars" true) (mem "TcConfig" true) (mem "TcEnv" true) (mem "TraceSink" true) (mem "Resting" true) (mem "Windowed" true) (mem "StampCtx" false) (mem "UObligation" false) (mem "funSlotTableOf" false) (mem "predicateSlotIndexOf" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "splitAt" false) (mem "take" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "scopes") ((mem "DefaultBodyIdentity" true) (mem "ScopeCursor" true) (mem "ScopeOwner" true) (mem "ScopeStore" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "OracleAcc" false) (mem "buildOracle" false) (mem "buildOracleOver" false) (mem "builtinOracle" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "name_index") ((mem "niEmpty" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "filterList" false) (mem "joinWith" false) (mem "preludeModuleId" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "registry") ((mem "mregEmpty" false) (mem "regEmpty" false) (mem "spEmpty" false) (mem "SpellingPop" false) (mem "spInsert" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "emptyBinderTypes" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "emptyStored" false))))
(DTypeSig true "callUOblsWindow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "UObligation")))))
(DFunDef false "callUOblsWindow" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark")))
(DTypeSig true "moduleWindow" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "moduleWindow" ((PVar "now") (PVar "mark") (PVar "xs")) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "now") (EVar "mark"))) (EVar "xs")))
(DTypeSig true "checkRunResidue" (TyFun (TyCon "ModuleCtx") (TyCon "CheckRunSeed")))
(DFunDef false "checkRunResidue" ((PVar "m")) (ERecordCreate "CheckRunSeed" ((fa "crsOracle" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "m") "mcCells") "matchOracle") "value")) (fa "crsWarnings" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "m") "mcCells") "matchWarnings") "value")))))
(DTypeSig true "seedCheckRun" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CheckRunSeed")))
(DFunDef false "seedCheckRun" ((PVar "oracleDecls")) (ERecordCreate "CheckRunSeed" ((fa "crsOracle" (EApp (EVar "buildOracle") (EVar "oracleDecls"))) (fa "crsWarnings" (EListLit)))))
(DTypeSig true "seedCheckRunOver" (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CheckRunSeed"))))
(DFunDef false "seedCheckRunOver" ((PVar "acc") (PVar "front")) (ERecordCreate "CheckRunSeed" ((fa "crsOracle" (EApp (EApp (EVar "buildOracleOver") (EVar "acc")) (EVar "front"))) (fa "crsWarnings" (EListLit)))))
(DTypeSig true "enterStampCtx" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "StampCtx") (TyCon "ModuleCtx"))))
(DFunDef false "enterStampCtx" ((PVar "saved") (PVar "ctx")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EVar "ctx") "scModuleCtx")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleCtxFrom") (EVar "False")) (EVar "s")) (EVar "s")) (EVar "saved")) (EVar "s")) (EVar "s")))))
(DTypeSig false "emptyDeclEnvs" (TyCon "DeclEnvs"))
(DFunDef false "emptyDeclEnvs" () (ERecordCreate "DeclEnvs" ((fa "deModules" (EListLit)) (fa "deOrdIndex" (EVar "omEmpty")) (fa "deDefiners" (EVar "omEmpty")) (fa "deAmbigValues" (EVar "omEmpty")) (fa "deAllDecls" (EListLit)) (fa "deData" (EVar "emptyDataEnv")) (fa "deImpls" (EVar "emptyImplEnv")) (fa "deIfaces" (EVar "emptyClassEnv")) (fa "deMethods" (EVar "emptyMethodEnv")) (fa "deKindsBefore" (EVar "omEmpty")) (fa "deNameIndexBefore" (EVar "omEmpty")) (fa "dePolaritiesBefore" (EVar "omEmpty")) (fa "deAtomsBefore" (EVar "omEmpty")) (fa "deOwnersBefore" (EVar "omEmpty")) (fa "deOwnerModules" (EVar "omEmpty")) (fa "deReach" (EVar "omEmpty")) (fa "deScopes" (EVar "omEmpty")) (fa "deAliasesBefore" (EVar "omEmpty")) (fa "deAliasesAcyclic" (EVar "False")) (fa "deAliasesByName" (EVar "omEmpty")) (fa "deOverlayIdx" (EVar "omEmpty")))))
(DTypeSig true "emptyDeclEnvSeedAcc" (TyCon "DeclEnvSeedAcc"))
(DFunDef false "emptyDeclEnvSeedAcc" () (ERecordCreate "DeclEnvSeedAcc" ((fa "dsKAcc" (EListLit)) (fa "dsOAcc" (EVar "omEmpty")) (fa "dsNAcc" (EVar "omEmpty")) (fa "dsKinds" (EVar "omEmpty")) (fa "dsOwners" (EVar "omEmpty")) (fa "dsNames" (EVar "omEmpty")))))
(DTypeSig true "plainModuleSeed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "ModuleSeed")))
(DFunDef false "plainModuleSeed" ((PVar "schemes")) (ERecordCreate "ModuleSeed" ((fa "msSchemes" (EVar "schemes")) (fa "msImportedValues" (EVar "omEmpty")) (fa "msImportedNames" (EVar "omEmpty")) (fa "msImportedExterns" (EVar "omEmpty")) (fa "msImportedDictNames" (EListLit)) (fa "msSuppliers" (EVar "None")))))
(DTypeSig true "emptyDataEnv" (TyCon "DataEnv"))
(DFunDef false "emptyDataEnv" () (ERecordCreate "DataEnv" ((fa "deTypes" (EListLit)) (fa "deCtorIdents" (EVar "omEmpty")) (fa "deRecordIdents" (EVar "omEmpty")) (fa "deFieldOwnerIdents" (EVar "omEmpty")) (fa "deAliases" (EListLit)))))
(DTypeSig true "emptyImplEnv" (TyCon "ImplEnv"))
(DFunDef false "emptyImplEnv" () (ERecordCreate "ImplEnv" ((fa "ieRows" (EListLit)) (fa "ieRequiring" (EListLit)) (fa "ieConcrete" (EVar "mregEmpty")) (fa "ieHeadless" (EVar "mregEmpty")) (fa "ieByHead" (EVar "mregEmpty")) (fa "ieRequiringByHead" (EVar "mregEmpty")) (fa "ieOwned" (EVar "M.empty")) (fa "ieScope" (EVar "ScopeAll")) (fa "ieMalformedHeads" (EVar "False")) (fa "ieWrongCount" (EListLit)))))
(DTypeSig true "emptyClassEnv" (TyCon "ClassEnv"))
(DFunDef false "emptyClassEnv" () (ERecordCreate "ClassEnv" ((fa "ceRows" (EListLit)) (fa "ceByKey" (EVar "regEmpty")) (fa "ceAcyclic" (EVar "False")))))
(DTypeSig true "emptyMethodEnv" (TyCon "MethodEnv"))
(DFunDef false "emptyMethodEnv" () (ERecordCreate "MethodEnv" ((fa "meByName" (EVar "omEmpty")) (fa "meExports" (EVar "omEmpty")) (fa "meIfaceExports" (EVar "omEmpty")) (fa "meIfaceKeys" (EVar "omEmpty")) (fa "meCoreIfaceSet" (EVar "omEmpty")) (fa "meSubjectExports" (EVar "omEmpty")) (fa "meSubjectIfaceExports" (EVar "omEmpty")))))
(DTypeSig false "emptyTcConfig" (TyCon "TcConfig"))
(DFunDef false "emptyTcConfig" () (ERecordCreate "TcConfig" ((fa "tcIoJoin" (EListLit)) (fa "tcIoJoinProfile" (ELit (LString ""))) (fa "tcStdlibOwned" (EVar "omEmpty")) (fa "tcFlatEntryIsStdlib" (EVar "False")) (fa "tcIncrements" (EVar "omEmpty")) (fa "tcCompiled" (EVar "omEmpty")) (fa "tcKey" (ELit (LString "\n\n"))) (fa "tcSibling" (EListLit)))))
(DTypeSig true "tcConfigOf" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "DriveInputs") (TyCon "TcConfig"))))
(DFunDef false "tcConfigOf" ((PVar "ioJoin") (PVar "inputs")) (ERecordCreate "TcConfig" ((fa "tcIoJoin" (EVar "ioJoin")) (fa "tcIoJoinProfile" (EFieldAccess (EVar "inputs") "diProfileName")) (fa "tcStdlibOwned" (EFieldAccess (EVar "inputs") "diStdlibOwned")) (fa "tcIncrements" (EFieldAccess (EVar "inputs") "diIncrements")) (fa "tcCompiled" (EFieldAccess (EVar "inputs") "diCompiled")) (fa "tcFlatEntryIsStdlib" (EFieldAccess (EVar "inputs") "diFlatEntryIsStdlib")) (fa "tcKey" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "inputs") "diProfileName"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "inputs") "diFlatEntryIsStdlib"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EVar "omKeys") (EFieldAccess (EVar "inputs") "diStdlibOwned"))))) (ELit (LString "")))) (fa "tcSibling" (EFieldAccess (EVar "inputs") "diSibling")))))
(DTypeSig true "initialGraphCtx" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyCon "GraphRun") (TyCon "GraphCtx"))))
(DFunDef false "initialGraphCtx" ((PVar "ctors") (PVar "run")) (ERecordCreate "GraphCtx" ((fa "crossRun" (EApp (EVar "freshCrossRun") (EVar "ctors"))) (fa "graphRun" (EVar "run")) (fa "effectDomains" (EApp (EVar "Ref") (EListLit))) (fa "effectDomainIndex" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "config" (EApp (EVar "Ref") (EVar "emptyTcConfig"))) (fa "trace" (EVar "None")) (fa "graphRejected" (EListLit)) (fa "declEnvsRef" (EApp (EVar "Ref") (EVar "emptyDeclEnvs"))) (fa "abstractRecordTypesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "argDispatchIdxByIdRef" (EApp (EVar "Ref") (EListLit))) (fa "dictEligibleRef" (EApp (EVar "Ref") (EListLit))) (fa "dictEligibleSetRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "builtinExternNamesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "promotionHarvestRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "mainSchemeRef" (EApp (EVar "Ref") (EVar "None"))) (fa "markSetsRef" (EApp (EVar "Ref") (EVar "None"))) (fa "typeErrorsSticky" (EApp (EVar "Ref") (EVar "False"))) (fa "typeErrorsStickyDiags" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig true "interners" (TyApp (TyCon "Ref") (TyCon "Interners")))
(DFunDef false "interners" () (EApp (EVar "Ref") (EApp (EVar "internersOf") (EApp (EApp (EVar "initialGraphCtx") (EVar "builtinCtors")) (EApp (EVar "freshGraphRun") (ELit LUnit))))))
(DTypeSig true "internersOf" (TyFun (TyCon "GraphCtx") (TyCon "Interners")))
(DFunDef false "internersOf" ((PVar "c")) (ERecordCreate "Interners" ((fa "lineage" (ERecordCreate "Lineage" ((fa "lnEvCounter" (EFieldAccess (EFieldAccess (EVar "c") "graphRun") "evCounter")) (fa "lnLocalAbs" (EFieldAccess (EFieldAccess (EVar "c") "graphRun") "localAbs")) (fa "lnGrants" (EFieldAccess (EFieldAccess (EVar "c") "graphRun") "grants")) (fa "lnTyvarHigh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "lnEffvarHigh" (EApp (EVar "Ref") (ELit (LInt 0))))))) (fa "externCatalog" (EFieldAccess (EVar "c") "builtinExternNamesRef")))))
(DTypeSig true "noteInterners" (TyFun (TyCon "GraphCtx") (TyCon "Unit")))
(DFunDef false "noteInterners" ((PVar "c")) (EBlock (DoLet false false (PVar "high") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoLet false false (PVar "next") (EApp (EVar "internersOf") (EVar "c"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "interners")) (EVariantUpdate "Interners" (EVar "next") ((fa "lineage" (EVariantUpdate "Lineage" (EFieldAccess (EVar "next") "lineage") ((fa "lnTyvarHigh" (EFieldAccess (EVar "high") "lnTyvarHigh")) (fa "lnEffvarHigh" (EFieldAccess (EVar "high") "lnEffvarHigh")))))))))))
(DTypeSig true "raiseToHighWater" (TyFun (TyCon "GraphCtx") (TyCon "Unit")))
(DFunDef false "raiseToHighWater" ((PVar "gctx")) (EBlock (DoLet false false (PVar "lineage") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoLet false false (PVar "r") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "tyvarCounter")) (EApp (EApp (EVar "max") (EFieldAccess (EFieldAccess (EVar "r") "tyvarCounter") "value")) (EFieldAccess (EFieldAccess (EVar "lineage") "lnTyvarHigh") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "effvarCounter")) (EApp (EApp (EVar "max") (EFieldAccess (EFieldAccess (EVar "r") "effvarCounter") "value")) (EFieldAccess (EFieldAccess (EVar "lineage") "lnEffvarHigh") "value"))))))
(DTypeSig true "reserveModuleEvidence" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "reserveModuleEvidence" ((PVar "floor") (PVar "count")) (EBlock (DoLet false false (PVar "counter") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage") "lnEvCounter")) (DoLet false false (PVar "first") (EApp (EApp (EVar "max") (EVar "floor")) (EFieldAccess (EVar "counter") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EVar "first") (EVar "count")))) (DoExpr (EVar "first"))))
(DTypeSig true "interfaceHighWater" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "interfaceHighWater" (PWild) (EBlock (DoLet false false (PVar "lineage") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoExpr (EApp (EApp (EVar "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnTyvarHigh") "value")) (EFieldAccess (EFieldAccess (EVar "lineage") "lnEffvarHigh") "value")))))
(DTypeSig true "raiseHighWaterTo" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "raiseHighWaterTo" ((PVar "high")) (EBlock (DoLet false false (PVar "lineage") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lineage") "lnTyvarHigh")) (EApp (EApp (EVar "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnTyvarHigh") "value")) (EVar "high")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lineage") "lnEffvarHigh")) (EApp (EApp (EVar "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnEffvarHigh") "value")) (EVar "high"))))))
(DTypeSig true "noteHighWater" (TyFun (TyCon "GraphCtx") (TyCon "Unit")))
(DFunDef false "noteHighWater" ((PVar "gctx")) (EBlock (DoLet false false (PVar "lineage") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoLet false false (PVar "r") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lineage") "lnTyvarHigh")) (EApp (EApp (EVar "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnTyvarHigh") "value")) (EFieldAccess (EFieldAccess (EVar "r") "tyvarCounter") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lineage") "lnEffvarHigh")) (EApp (EApp (EVar "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnEffvarHigh") "value")) (EFieldAccess (EFieldAccess (EVar "r") "effvarCounter") "value"))))))
(DTypeSig true "probeGraphCtx" (TyFun (TyCon "Unit") (TyCon "GraphCtx")))
(DFunDef false "probeGraphCtx" (PWild) (EApp (EApp (EVar "initialGraphCtx") (EVar "builtinCtors")) (EApp (EVar "freshGraphRun") (ELit LUnit))))
(DTypeSig true "freshSubRecordsOf" (TyFun (TyCon "GraphCtx") (TyCon "GraphCtx")))
(DFunDef false "freshSubRecordsOf" ((PVar "g")) (EVariantUpdate "GraphCtx" (EVar "g") ((fa "crossRun" (EApp (EVar "freshCrossRun") (EVar "builtinCtors"))) (fa "graphRun" (EApp (EVar "freshGraphRun") (ELit LUnit))))))
(DTypeSig false "wNew" (TyFun (TyCon "Unit") (TyApp (TyCon "Windowed") (TyVar "a"))))
(DFunDef false "wNew" (PWild) (ERecordCreate "Windowed" ((fa "items" (EApp (EVar "Ref") (EListLit))) (fa "n" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "resting" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig true "wPush" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Unit"))))
(DFunDef false "wPush" ((PVar "w") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "items")) (EBinOp "::" (EVar "x") (EUnOp "!" (EFieldAccess (EVar "w") "items"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "n")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "w") "n")) (ELit (LInt 1)))))))
(DTypeSig true "wMark" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyCon "Int")))
(DFunDef false "wMark" ((PVar "w")) (EUnOp "!" (EFieldAccess (EVar "w") "n")))
(DTypeSig true "wWindow" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "wWindow" ((PVar "w") (PVar "mark")) (EApp (EApp (EVar "take") (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "w") "n")) (EVar "mark"))) (EUnOp "!" (EFieldAccess (EVar "w") "items"))))
(DTypeSig true "wLive" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "wLive" ((PVar "mctx") (PVar "w") (PVar "mark")) (EBlock (DoLet false false (PTuple (PVar "live") PWild PWild) (EApp (EApp (EApp (EVar "liveSince") (EVar "mctx")) (EVar "w")) (EVar "mark"))) (DoExpr (EVar "live"))))
(DTypeSig true "wRest" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))))) (TyCon "Unit"))))))
(DFunDef false "wRest" ((PVar "mctx") (PVar "w") (PVar "mark") (PVar "restsOn")) (EBlock (DoLet false false (PTuple (PVar "entries") (PVar "known") (PVar "older")) (EApp (EApp (EApp (EVar "liveSince") (EVar "mctx")) (EVar "w")) (EVar "mark"))) (DoLet false true (PVar "sorted") (ELam ((PTuple (PVar "live") (PVar "cells") (PVar "some"))) (ELam ((PVar "x")) (EMatch (EApp (EVar "restsOn") (EVar "x")) (arm (PCon "None") () (ETuple (EBinOp "::" (EVar "x") (EVar "live")) (EVar "cells") (EVar "some"))) (arm (PCon "Some" (PVar "on")) () (ETuple (EVar "live") (EBinOp "++" (EVar "on") (EVar "cells")) (EVar "True"))))))) (DoLet false false (PTuple (PVar "live") (PVar "cells") (PVar "some")) (EApp (EApp (EApp (EVar "fold") (EVar "sorted")) (ETuple (EListLit) (EVar "known") (EVar "False"))) (EVar "entries"))) (DoExpr (EIf (EVar "some") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "resting")) (EBinOp "::" (ERecordCreate "Resting" ((fa "rsFrom" (EVar "mark")) (fa "rsTo" (EUnOp "!" (EFieldAccess (EVar "w") "n"))) (fa "rsLive" (EApp (EVar "reverseL") (EVar "live"))) (fa "rsOlder" (EVar "older")) (fa "rsOn" (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "distinctCells") (EVar "cells")))))) (EApp (EApp (EVar "dropWhile") (ELam ((PVar "r")) (EBinOp ">=" (EFieldAccess (EVar "r") "rsFrom") (EVar "mark")))) (EFieldAccess (EFieldAccess (EVar "w") "resting") "value")))) (ELit LUnit)))))
(DTypeSig false "liveSince" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "liveSince" ((PVar "mctx") (PVar "w") (PVar "mark")) (ELetGroup ((lgb "go" (clause ((PVar "now") (PVar "xs") (PCons (PVar "r") (PVar "rest")) (PVar "chunks") (PVar "cells")) (EIf (EBinOp ">=" (EFieldAccess (EVar "r") "rsFrom") (EVar "mark")) (EIf (EApp (EApp (EVar "allList") (EApp (EVar "isDeeperThanOwner") (EVar "mctx"))) (EFieldAccess (EVar "r") "rsOn")) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "r") "rsFrom")) (EFieldAccess (EVar "r") "rsOlder")) (EVar "rest")) (EBinOp "::" (EFieldAccess (EVar "r") "rsLive") (EBinOp "::" (EApp (EApp (EVar "take") (EBinOp "-" (EVar "now") (EFieldAccess (EVar "r") "rsTo"))) (EVar "xs")) (EVar "chunks")))) (EBinOp "++" (EFieldAccess (EVar "r") "rsOn") (EVar "cells"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "r") "rsFrom")) (EFieldAccess (EVar "r") "rsOlder")) (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "take") (EBinOp "-" (EVar "now") (EFieldAccess (EVar "r") "rsFrom"))) (EVar "xs")) (EVar "chunks"))) (EVar "cells"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "now") (PVar "xs") PWild (PVar "chunks") (PVar "cells")) (EBlock (DoLet false false (PTuple (PVar "oldest") (PVar "older")) (EApp (EApp (EVar "splitAt") (EBinOp "-" (EVar "now") (EVar "mark"))) (EVar "xs"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "later") (PVar "chunk")) (EBinOp "++" (EVar "chunk") (EVar "later")))) (EVar "oldest")) (EVar "chunks")) (EVar "cells") (EVar "older"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EUnOp "!" (EFieldAccess (EVar "w") "n"))) (EUnOp "!" (EFieldAccess (EVar "w") "items"))) (EFieldAccess (EFieldAccess (EVar "w") "resting") "value")) (EListLit)) (EListLit))))
(DTypeSig true "isDeeperThanOwner" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Bool"))))
(DFunDef false "isDeeperThanOwner" ((PVar "mctx") (PVar "cell")) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "Unbound" PWild (PVar "level")) () (EBinOp ">" (EVar "level") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (arm (PCon "Link" PWild) () (EVar "False"))))
(DTypeSig true "distinctCells" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Tyvar"))))))
(DFunDef false "distinctCells" ((PVar "cells")) (EBlock (DoLet false true (PVar "add") (ELam ((PVar "byId")) (ELam ((PVar "cell")) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "Unbound" (PVar "id") PWild) () (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "byId"))) (arm (PCon "Link" PWild) () (EVar "byId")))))) (DoExpr (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "fold") (EVar "add")) (EVar "M.empty")) (EVar "cells"))))))
(DTypeSig true "wAll" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "wAll" ((PVar "w")) (EUnOp "!" (EFieldAccess (EVar "w") "items")))
(DTypeSig true "wSnapshot" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "wSnapshot" ((PVar "w")) (ETuple (EUnOp "!" (EFieldAccess (EVar "w") "items")) (EUnOp "!" (EFieldAccess (EVar "w") "n"))))
(DTypeSig true "wRestore" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "wRestore" ((PVar "w") (PVar "snap")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "items")) (EApp (EVar "fst") (EVar "snap")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "n")) (EApp (EVar "snd") (EVar "snap")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "resting")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "<=" (EFieldAccess (EVar "r") "rsTo") (EApp (EVar "snd") (EVar "snap"))))) (EFieldAccess (EFieldAccess (EVar "w") "resting") "value"))))))
(DTypeSig true "wPushAll" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "wPushAll" (PWild (PList)) (ELit LUnit))
(DFunDef false "wPushAll" ((PVar "w") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wPush") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "wPushAll") (EVar "w")) (EVar "rest")))))
(DTypeSig true "emptyShadowDicts" (TyCon "ShadowDicts"))
(DFunDef false "emptyShadowDicts" () (ERecordCreate "ShadowDicts" ((fa "sdMonos" (EListLit)) (fa "sdIfaces" (EListLit)) (fa "sdArgVecs" (EListLit)))))
(DTypeSig false "freshCrossRun" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyCon "CrossRun")))
(DFunDef false "freshCrossRun" ((PVar "ctors")) (ERecordCreate "CrossRun" ((fa "universeMethodRowsRef" (EApp (EVar "Ref") (EVar "emptyMethodRowUniverse"))) (fa "universeMethodDispatchIdxByIdRef" (EApp (EVar "Ref") (EListLit))) (fa "universeDataCtors" (EApp (EVar "Ref") (EListLit))) (fa "universeCtorPop" (EApp (EVar "Ref") (EVar "ctors"))) (fa "universeRecordPop" (EApp (EVar "Ref") (EVar "spEmpty"))) (fa "builtinClassesRef" (EApp (EVar "Ref") (EVar "emptyBuiltinClasses"))) (fa "crossModuleFunPredicateSlotsRef" (EApp (EVar "Ref") (EApp (EVar "funSlotTableOf") (EListLit)))) (fa "crossModuleFunPredicateSlotsQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "crossModuleFunConstraintDeclaredRef" (EApp (EVar "Ref") (EListLit))) (fa "crossModuleFunConstraintDeclaredQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "crossModuleMethodPredicateSlotsRef" (EApp (EVar "Ref") (EListLit))) (fa "crossModuleMethodPredicateSlotsQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "coreSchemeObligationsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "crossModuleSchemeOblsQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "initOrdersRef" (EApp (EVar "Ref") (EListLit))) (fa "storedReadsRef" (EApp (EVar "Ref") (EVar "emptyStored"))) (fa "foreignSymbolsRef" (EApp (EVar "Ref") (EVar "omEmpty"))))))
(DTypeSig true "mctxAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ModuleCtx") (TyCon "ModuleCtx"))))
(DFunDef false "mctxAt" ((PVar "loc") (PVar "mctx")) (EIf (EApp (EApp (EVar "sameSpan") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "mctx") (ERecordUpdate (EVar "mctx") ((fa "mcLoc" (EVar "loc"))))))
(DTypeSig false "sameSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "sameSpan" ((PCon "None") (PCon "None")) (EVar "True"))
(DFunDef false "sameSpan" ((PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) (EApp (EApp (EVar "locEq") (EVar "a")) (EVar "b")))
(DFunDef false "sameSpan" ((PCon "None") (PCon "Some" PWild)) (EVar "False"))
(DFunDef false "sameSpan" ((PCon "Some" PWild) (PCon "None")) (EVar "False"))
(DTypeSig true "mctxAtIfSome" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ModuleCtx") (TyCon "ModuleCtx"))))
(DFunDef false "mctxAtIfSome" ((PCon "None") (PVar "mctx")) (EVar "mctx"))
(DFunDef false "mctxAtIfSome" ((PVar "loc") (PVar "mctx")) (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx")))
(DTypeSig true "dynAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DynCtx") (TyCon "DynCtx"))))
(DFunDef false "dynAt" ((PVar "loc") (PVar "dyn")) (EIf (EApp (EApp (EVar "sameSpan") (EVar "loc")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "dyn") (ERecordUpdate (EVar "dyn") ((fa "dcModule" (ERecordUpdate (EFieldAccess (EVar "dyn") "dcModule") ((fa "mcLoc" (EVar "loc")))))))))
(DTypeSig true "dynAtIfSome" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DynCtx") (TyCon "DynCtx"))))
(DFunDef false "dynAtIfSome" ((PCon "None") (PVar "dyn")) (EVar "dyn"))
(DFunDef false "dynAtIfSome" ((PVar "loc") (PVar "dyn")) (EApp (EApp (EVar "dynAt") (EVar "loc")) (EVar "dyn")))
(DTypeSig true "dynJudging" (TyFun (TyCon "DynCtx") (TyCon "DynCtx")))
(DFunDef false "dynJudging" ((PVar "dyn")) (ERecordUpdate (EVar "dyn") ((fa "dcModule" (ERecordUpdate (EFieldAccess (EVar "dyn") "dcModule") ((fa "mcJudged" (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc"))))))))
(DTypeSig true "envAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))
(DFunDef false "envAt" ((PVar "loc") (PVar "env")) (EIf (EApp (EApp (EVar "sameSpan") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EVar "env") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcModule" (ERecordUpdate (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") ((fa "mcLoc" (EVar "loc"))))))))))))
(DTypeSig true "envAtIfSome" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))
(DFunDef false "envAtIfSome" ((PCon "None") (PVar "env")) (EVar "env"))
(DFunDef false "envAtIfSome" ((PVar "loc") (PVar "env")) (EApp (EApp (EVar "envAt") (EVar "loc")) (EVar "env")))
(DTypeSig true "renderEvidenceBinder" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvidenceBinderId") (TyCon "String"))))
(DFunDef false "renderEvidenceBinder" ((PVar "gctx") (PCon "EvidenceBinderId" (PVar "sid") (PVar "ordinal"))) (EMatch (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "sid")) "sfOwner") (arm (PCon "BindingOwner" (PVar "owner")) () (EApp (EApp (EVar "dictParamName") (EVar "owner")) (EVar "ordinal"))) (arm (PCon "ImplMethodOwner" PWild (PVar "owner")) () (EApp (EApp (EVar "dictParamName") (EVar "owner")) (EVar "ordinal"))) (arm (PCon "LocalBindingOwner" (PVar "owner")) () (EApp (EApp (EVar "dictParamName") (EVar "owner")) (EVar "ordinal"))) (arm (PCon "DefaultBodyOwner" (PVar "owner")) () (EIf (EBinOp "==" (EVar "ordinal") (EVar "defaultReceiverOrdinal")) (EApp (EVar "defaultReceiverDict") (EFieldAccess (EVar "owner") "dbiMethod")) (EApp (EApp (EVar "dictParamName") (EFieldAccess (EVar "owner") "dbiMethod")) (EVar "ordinal")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "evidence binder outside binding scope"))))))
(DTypeSig true "freshGraphRun" (TyFun (TyCon "Unit") (TyCon "GraphRun")))
(DFunDef false "freshGraphRun" (PWild) (ERecordCreate "GraphRun" ((fa "tyvarCounter" (EApp (EVar "Ref") (ELit (LInt 1)))) (fa "effvarCounter" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "ctorExistentialsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "patternAuthIdsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "anyExistentialsRef" (EApp (EVar "Ref") (EVar "False"))) (fa "goals" (EApp (EVar "Ref") (EListLit))) (fa "numlitRefs" (EApp (EVar "Ref") (EListLit))) (fa "numlitN" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "gGiven" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "moduleRanges" (EApp (EVar "Ref") (EListLit))) (fa "stampCtxs" (EApp (EVar "Ref") (EListLit))) (fa "goalsN" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "evCounter" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "evBase" (ELit (LInt 0))) (fa "evJudged" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "evScopedJudged" (EApp (EVar "Ref") (EListLit))) (fa "evTable" (EApp (EVar "Ref") (EListLit))) (fa "evCells" (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (ELit (LInt 0))) (EVar "None")))) (fa "siteCells" (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (ELit (LInt 0))) (EVar "None")))) (fa "scopeStore" (EApp (EVar "Scopes.freshScopeStore") (ELit LUnit))) (fa "localAbs" (EApp (EVar "freshLocalAbsState") (ELit LUnit))) (fa "grants" (EApp (EVar "freshGrantState") (ELit LUnit))) (fa "binderPending" (EApp (EVar "Ref") (EListLit))) (fa "binderRows" (EApp (EVar "Ref") (EVar "emptyBinderTypes"))) (fa "binderLog" (EApp (EVar "Ref") (EListLit))) (fa "liveRoots" (EApp (EVar "Ref") (EListLit))) (fa "liveNumRoots" (EApp (EVar "Ref") (EListLit))) (fa "liveNumGoals" (EApp (EVar "Ref") (EListLit))) (fa "liveGoals" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig true "currentScopeStore" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "ScopeStore"))))
(DFunDef false "currentScopeStore" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "scopeStore"))
(DTypeSig true "graphLineageRun" (TyFun (TyCon "Lineage") (TyCon "GraphRun")))
(DFunDef false "graphLineageRun" ((PVar "lineage")) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EFieldAccess (EVar "lineage") "lnEvCounter") "value")) (DoLet false false (PVar "base") (EVar "n")) (DoLet false false (PVar "localAbs") (EFieldAccess (EVar "lineage") "lnLocalAbs")) (DoLet false false (PVar "fresh") (EApp (EVar "freshGraphRun") (ELit LUnit))) (DoLet false false (PVar "grants") (ERecordUpdate (EFieldAccess (EVar "lineage") "lnGrants") ((fa "gsOccs" (EFieldAccess (EFieldAccess (EVar "fresh") "grants") "gsOccs")) (fa "gsGrantOnly" (EFieldAccess (EFieldAccess (EVar "fresh") "grants") "gsGrantOnly"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "fresh") "evCounter")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "fresh") "evJudged")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "localAbs") "lasQuantified")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "grants") "gsSourceless")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "grants") "gsBodies")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "grants") "gsBounds")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "grants") "gsValueBounds")) (EVar "omEmpty"))) (DoExpr (EVariantUpdate "GraphRun" (EVar "fresh") ((fa "localAbs" (EVar "localAbs")) (fa "grants" (EVar "grants")) (fa "evBase" (EVar "base")))))))
(DTypeSig true "freshModuleCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "String") (TyCon "ModuleCtx")))))
(DFunDef false "freshModuleCtx" ((PVar "gctx") (PVar "seed") (PVar "mid")) (ERecordCreate "ModuleCtx" ((fa "mcCells" (EApp (EApp (EVar "freshModuleCells") (EVar "seed")) (EVar "mid"))) (fa "mcGraph" (EVar "gctx")) (fa "mcLoc" (EVar "None")) (fa "mcJudged" (EVar "None")))))
(DTypeSig false "freshModuleCells" (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "String") (TyCon "ModuleCells"))))
(DFunDef false "freshModuleCells" ((PVar "seed") (PVar "mid")) (ERecordCreate "ModuleCells" ((fa "currentScope" (EApp (EVar "Ref") (EVar "ScopeClosed"))) (fa "admittedOccObls" (EApp (EVar "Ref") (EListLit))) (fa "curEffect" (EApp (EVar "Ref") (EListLit))) (fa "effectSummaries" (EApp (EVar "EffectSolver.newSolver") (ELit LUnit))) (fa "pendingJoinsRef" (EApp (EVar "Ref") (EListLit))) (fa "pendingJoinRoots" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "fileValueFlows" (EApp (EVar "wNew") (ELit LUnit))) (fa "openEffectScopes" (EApp (EVar "Ref") (EListLit))) (fa "fileBoundCandidates" (EApp (EVar "Ref") (EListLit))) (fa "moduleBoundCandidates" (EApp (EVar "Ref") (EListLit))) (fa "rigidEffvarsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "rigidAuthvarsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "effectSitesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "openRowSites" (EApp (EVar "Ref") (EListLit))) (fa "rowFailureReportedRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "typeErrorKeySetRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "escapedExistentialsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "openedAuthvarsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "indexSubstitutedRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "extendedBindersRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "displayHiddenBindersRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "openedExistentialsRef" (EApp (EVar "Ref") (EListLit))) (fa "openedExistentialsStackRef" (EApp (EVar "Ref") (EListLit))) (fa "recordPopRef" (EApp (EVar "Ref") (EVar "spEmpty"))) (fa "fieldOwnersRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dataParamKindsRef" (EApp (EVar "Ref") (EListLit))) (fa "dataParamNameIndexRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dataParamPolarityIdxRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dataParamPolarityRef" (EApp (EVar "Ref") (EListLit))) (fa "dataParamRowAtomsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "aliasTableRef" (EApp (EVar "Ref") (ERecordCreate "AliasTable" ((fa "atRows" (EListLit)) (fa "atByName" (EVar "omEmpty")) (fa "atRowLed" (EVar "False")))))) (fa "numLitFromIntAnchorRef" (EApp (EVar "Ref") (EVar "None"))) (fa "bodyImplEnvRef" (EApp (EVar "Ref") (EVar "emptyImplEnv"))) (fa "malformedHeadsRef" (EApp (EVar "Ref") (EVar "None"))) (fa "methodAliasEntriesRef" (EApp (EVar "Ref") (EVar "niEmpty"))) (fa "methodScopeCtxRef" (EApp (EVar "Ref") (EVar "None"))) (fa "methodScopeMemoRef" (EApp (EVar "Ref") (ETuple (EVar "None") (EApp (EVar "HM.new") (ELit LUnit))))) (fa "aliasMethodOriginsRef" (EApp (EVar "Ref") (EVar "niEmpty"))) (fa "implObls" (EApp (EVar "wNew") (ELit LUnit))) (fa "poisonedVars" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "deferrableVarIds" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "liveMembersRef" (EApp (EVar "Ref") (EVar "noLiveMembers"))) (fa "quiescentGoalsRef" (EApp (EVar "Ref") (EListLit))) (fa "heldLiveGoalsRef" (EApp (EVar "Ref") (EListLit))) (fa "heldWrittenGoals" (EApp (EVar "wNew") (ELit LUnit))) (fa "annotatedGoalsRef" (EApp (EVar "Ref") (EListLit))) (fa "determinedRowsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "declaredSigVarIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "tupleCallCandidates" (EApp (EVar "Ref") (EListLit))) (fa "numlitVarLocs" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "numlitRanges" (EApp (EVar "Ref") (EListLit))) (fa "wideLitRanges" (EApp (EVar "Ref") (EListLit))) (fa "patLitPending" (EApp (EVar "Ref") (EListLit))) (fa "patLitDeferred" (EApp (EVar "Ref") (EListLit))) (fa "patLitOpen" (EApp (EVar "Ref") (EListLit))) (fa "matchChecksDeferred" (EApp (EVar "Ref") (EListLit))) (fa "wholeLabelReads" (EApp (EVar "Ref") (ETuple (EListLit) (EVar "omEmpty")))) (fa "bindersWarned" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "indexDiscardsHeld" (EApp (EVar "Ref") (EListLit))) (fa "fieldReadsHeld" (EApp (EVar "Ref") (EListLit))) (fa "numlitOpen" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "numlitOpLocs" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "numlitCtxTags" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "localBindRefs" (EApp (EVar "Ref") (EListLit))) (fa "localSchemesOut" (EApp (EVar "Ref") (EListLit))) (fa "ctorsOut" (EApp (EVar "Ref") (EVar "spEmpty"))) (fa "seedOut" (EApp (EVar "Ref") (EApp (EVar "plainModuleSeed") (EListLit)))) (fa "funPredicateSlotsRef" (EApp (EVar "Ref") (EListLit))) (fa "funPredicateSlotsIdxRef" (EApp (EVar "Ref") (EApp (EVar "predicateSlotIndexOf") (EListLit)))) (fa "statedContextRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "funConstraintDeclaredRef" (EApp (EVar "Ref") (EListLit))) (fa "funConstraintDeclaredMemoRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "currentImportDefinersRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "currentImportOriginsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "importedSchemeOblsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "obls" (EApp (EVar "wNew") (ELit LUnit))) (fa "absorptions" (EApp (EVar "wNew") (ELit LUnit))) (fa "schemeObligationsRef" (EApp (EVar "Ref") (EListLit))) (fa "schemeDefIdsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "methodPredicateSlotsRef" (EApp (EVar "Ref") (EListLit))) (fa "methodPredicateSlotsMemoRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "currentFn" (EApp (EVar "Ref") (ELit (LString "")))) (fa "residualUnivRef" (EApp (EVar "Ref") (EVar "emptyImplUniverse"))) (fa "promotedRef" (EApp (EVar "Ref") (EListLit))) (fa "fieldOwnerModulesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "fieldOwnerReachRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "typeErrors" (EApp (EVar "wNew") (ELit LUnit))) (fa "typeErrorMsgSetRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "typeErrorSitesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "exprPartsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "ambiguitySitesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "ambiguityVarsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "errorsDetected" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "explainedSpans" (EApp (EVar "Ref") (EListLit))) (fa "performingLocals" (EApp (EVar "Ref") (EListLit))) (fa "occursCheckFailed" (EApp (EVar "Ref") (EVar "False"))) (fa "currentLevel" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "markingRef" (EApp (EVar "Ref") (EVar "None"))) (fa "standaloneValuesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "methodDispatchIdxByIdRef" (EApp (EVar "Ref") (EListLit))) (fa "matchOracle" (EApp (EVar "Ref") (EFieldAccess (EVar "seed") "crsOracle"))) (fa "matchWarnings" (EApp (EVar "Ref") (EFieldAccess (EVar "seed") "crsWarnings"))) (fa "sigNameSetRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "sigTyMapRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "currentModuleRef" (EApp (EVar "Ref") (EVar "mid"))) (fa "invocationBasisRef" (EApp (EVar "Ref") (EApp (EVar "RecordedBasis") (EApp (EApp (EApp (EVar "InvocationView") (EListLit)) (EListLit)) (EListLit))))) (fa "ownPopsRef" (EApp (EVar "Ref") (ETuple (EVar "spEmpty") (EVar "spEmpty")))))))
(DTypeSig true "initialModuleCtx" (TyFun (TyCon "GraphCtx") (TyCon "ModuleCtx")))
(DFunDef false "initialModuleCtx" ((PVar "gctx")) (EApp (EApp (EVar "blankModuleCtx") (EVar "gctx")) (EVar "preludeModuleId")))
(DTypeSig true "blankModuleCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "ModuleCtx"))))
(DFunDef false "blankModuleCtx" ((PVar "gctx") (PVar "mid")) (EApp (EApp (EApp (EVar "freshModuleCtx") (EVar "gctx")) (ERecordCreate "CheckRunSeed" ((fa "crsOracle" (EApp (EVar "builtinOracle") (ELit LUnit))) (fa "crsWarnings" (EListLit))))) (EVar "mid")))
(DTypeSig true "moduleCtxFrom" (TyFun (TyCon "Bool") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleCtx") (TyCon "ModuleCtx"))))))))
(DFunDef false "moduleCtxFrom" ((PVar "detach") (PVar "run") (PVar "tables") (PVar "drain") (PVar "ident") (PVar "entry")) (ERecordCreate "ModuleCtx" ((fa "mcCells" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleCellsFrom") (EVar "detach")) (EFieldAccess (EVar "run") "mcCells")) (EFieldAccess (EVar "tables") "mcCells")) (EFieldAccess (EVar "drain") "mcCells")) (EFieldAccess (EVar "ident") "mcCells")) (EFieldAccess (EVar "entry") "mcCells"))) (fa "mcGraph" (EFieldAccess (EVar "run") "mcGraph")) (fa "mcLoc" (EFieldAccess (EVar "run") "mcLoc")) (fa "mcJudged" (EFieldAccess (EVar "run") "mcJudged")))))
(DTypeSig false "moduleCellsFrom" (TyFun (TyCon "Bool") (TyFun (TyCon "ModuleCells") (TyFun (TyCon "ModuleCells") (TyFun (TyCon "ModuleCells") (TyFun (TyCon "ModuleCells") (TyFun (TyCon "ModuleCells") (TyCon "ModuleCells"))))))))
(DFunDef false "moduleCellsFrom" ((PVar "detach") (PVar "run") (PVar "tables") (PVar "drain") (PVar "ident") (PVar "entry")) (ERecordUpdate (EVar "run") ((fa "sigNameSetRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "tables") "sigNameSetRef"))) (fa "sigTyMapRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "tables") "sigTyMapRef"))) (fa "matchOracle" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "tables") "matchOracle"))) (fa "matchWarnings" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "tables") "matchWarnings"))) (fa "standaloneValuesRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "drain") "standaloneValuesRef"))) (fa "methodDispatchIdxByIdRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "drain") "methodDispatchIdxByIdRef"))) (fa "currentModuleRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "ident") "currentModuleRef"))) (fa "invocationBasisRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "ident") "invocationBasisRef"))) (fa "localBindRefs" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "entry") "localBindRefs"))) (fa "localSchemesOut" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "entry") "localSchemesOut"))) (fa "ctorsOut" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "entry") "ctorsOut"))) (fa "seedOut" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "entry") "seedOut"))))))
(DTypeSig false "refFrom" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Ref") (TyVar "a")) (TyApp (TyCon "Ref") (TyVar "a")))))
(DFunDef false "refFrom" ((PVar "detach") (PVar "r")) (EIf (EVar "detach") (EApp (EVar "Ref") (EFieldAccess (EVar "r") "value")) (EVar "r")))
(DTypeSig true "carryModuleCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ModuleCtx") (TyCon "ModuleCtx"))))
(DFunDef false "carryModuleCtx" ((PVar "gctx") (PVar "m")) (EBlock (DoLet false false (PVar "fresh") (EApp (EVar "initialModuleCtx") (EVar "gctx"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleCtxFrom") (EVar "True")) (EVar "fresh")) (EVar "m")) (EVar "m")) (EVar "m")) (EVar "fresh")))))
(DTypeSig true "emptySigVars" (TyCon "SigVars"))
(DFunDef false "emptySigVars" () (ERecordCreate "SigVars" ((fa "svRows" (EListLit)) (fa "svAuths" (EListLit)) (fa "svKinds" (EListLit)) (fa "svAlias" (EVar "None")))))
(DTypeSig false "freshLocalAbsState" (TyFun (TyCon "Unit") (TyCon "LocalAbsState")))
(DFunDef false "freshLocalAbsState" (PWild) (ERecordCreate "LocalAbsState" ((fa "lasBinders" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "lasRecOccs" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "lasNext" (EApp (EVar "Ref") (ETuple (ELit (LString "")) (ELit (LString "")) (EVar "omEmpty")))) (fa "lasMinted" (EApp (EVar "Ref") (EListLit))) (fa "lasQuantified" (EApp (EVar "Ref") (EVar "omEmpty"))))))
(DTypeSig false "freshGrantState" (TyFun (TyCon "Unit") (TyCon "GrantState")))
(DFunDef false "freshGrantState" (PWild) (ERecordCreate "GrantState" ((fa "gsOccs" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "gsGrantOnly" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "gsTopIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsLocalIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsMethods" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsBodies" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "gsLastInst" (EApp (EVar "Ref") (EVar "None"))) (fa "gsLastMethodInst" (EApp (EVar "Ref") (EVar "None"))) (fa "gsSourceless" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "gsFresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "gsBounds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsValueBounds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsPassingModule" (EApp (EVar "Ref") (ELit (LString "")))) (fa "gsPassingValueBounds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsPlacedValues" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsPlacedBodies" (EApp (EVar "Ref") (EVar "omEmpty"))))))
(DTypeSig true "emptyBuiltinClasses" (TyCon "BuiltinClasses"))
(DFunDef false "emptyBuiltinClasses" () (ERecordCreate "BuiltinClasses" ((fa "bcNum" (EVar "OriginUnresolved")) (fa "bcEq" (EVar "OriginUnresolved")) (fa "bcOrd" (EVar "OriginUnresolved")) (fa "bcSemigroup" (EVar "OriginUnresolved")) (fa "bcNumPresent" (EVar "False")) (fa "bcEqPresent" (EVar "False")) (fa "bcOrdPresent" (EVar "False")) (fa "bcSemigroupPresent" (EVar "False")) (fa "bcPreludeSeeded" (EVar "False")))))
(DTypeSig true "dictParamName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "dictParamName" ((PVar "fn") (PVar "slot")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$dict_")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "slot")))) (ELit (LString ""))))
(DTypeSig true "defaultReceiverOrdinal" (TyCon "Int"))
(DFunDef false "defaultReceiverOrdinal" () (EUnOp "-" (ELit (LInt 1))))
(DTypeSig true "emptyImplUniverse" (TyCon "ImplUniverse"))
(DFunDef false "emptyImplUniverse" () (EApp (EApp (EApp (EVar "ImplUniverse") (EVar "ScopeAll")) (EVar "mregEmpty")) (EVar "mregEmpty")))
(DTypeSig true "builtinCtors" (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))
(DFunDef false "builtinCtors" () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "pop") (PVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "OriginBuiltin")) (EVar "n"))) (EVar "n")) (ELit (LString "Bool"))) (EApp (EVar "monoScheme") (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (EVar "pop")))) (EVar "spEmpty")) (EListLit (ELit (LString "True")) (ELit (LString "False")))))
(DTypeSig true "mintGraphCtx" (TyFun (TyCon "DriveInputs") (TyCon "GraphCtx")))
(DFunDef false "mintGraphCtx" ((PVar "inputs")) (EBlock (DoLet false false (PVar "carried") (EFieldAccess (EVar "interners") "value")) (DoLet false false (PVar "base") (EApp (EApp (EVar "initialGraphCtx") (EVar "builtinCtors")) (EApp (EVar "graphLineageRun") (EFieldAccess (EVar "carried") "lineage")))) (DoLet false false (PVar "gctx") (EVariantUpdate "GraphCtx" (EVar "base") ((fa "trace" (EFieldAccess (EVar "inputs") "diTrace")) (fa "graphRejected" (EFieldAccess (EVar "inputs") "diRejected")) (fa "builtinExternNamesRef" (EFieldAccess (EVar "carried") "externCatalog"))))) (DoExpr (EApp (EVar "noteInterners") (EVar "gctx"))) (DoExpr (EVar "gctx"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_mono") ((mem "locEq" false) (mem "monoScheme" false) (mem "tconBuiltin" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "TyConOrigin" true) (mem "defaultReceiverDict" false) (mem "Ns" true) (mem "mkIdent" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Scheme" true) (mem "Tyvar" true))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseGroup ("types" "tc_types") ((mem "emptyMethodRowUniverse" false) (mem "noLiveMembers" false) (mem "qualEmpty" false) (mem "MethodRowUniverse" true) (mem "AliasTable" true) (mem "AssumptionTraceEntry" true) (mem "BuiltinClasses" true) (mem "CheckRunSeed" true) (mem "ClassEnv" true) (mem "CrossRun" true) (mem "DataEnv" true) (mem "DeclEnvs" true) (mem "DeclEnvSeedAcc" true) (mem "DriveInputs" true) (mem "DynCtx" true) (mem "GrantState" true) (mem "GraphCtx" true) (mem "GraphRun" true) (mem "ImplEnv" true) (mem "ImplScope" true) (mem "ImplUniverse" true) (mem "Interners" true) (mem "InvocationBasis" true) (mem "InvocationView" true) (mem "Lineage" true) (mem "LocalAbsState" true) (mem "MethodEnv" true) (mem "ModuleCells" true) (mem "ModuleCtx" true) (mem "ModuleSeed" true) (mem "NumericPredicateTraceEntry" true) (mem "ShadowDicts" true) (mem "SigVars" true) (mem "TcConfig" true) (mem "TcEnv" true) (mem "TraceSink" true) (mem "Resting" true) (mem "Windowed" true) (mem "StampCtx" false) (mem "UObligation" false) (mem "funSlotTableOf" false) (mem "predicateSlotIndexOf" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "splitAt" false) (mem "take" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "scopes") ((mem "DefaultBodyIdentity" true) (mem "ScopeCursor" true) (mem "ScopeOwner" true) (mem "ScopeStore" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "OracleAcc" false) (mem "buildOracle" false) (mem "buildOracleOver" false) (mem "builtinOracle" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "name_index") ((mem "niEmpty" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "filterList" false) (mem "joinWith" false) (mem "preludeModuleId" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "registry") ((mem "mregEmpty" false) (mem "regEmpty" false) (mem "spEmpty" false) (mem "SpellingPop" false) (mem "spInsert" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "emptyBinderTypes" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "emptyStored" false))))
(DTypeSig true "callUOblsWindow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "UObligation")))))
(DFunDef false "callUOblsWindow" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark")))
(DTypeSig true "moduleWindow" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "moduleWindow" ((PVar "now") (PVar "mark") (PVar "xs")) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "now") (EVar "mark"))) (EVar "xs")))
(DTypeSig true "checkRunResidue" (TyFun (TyCon "ModuleCtx") (TyCon "CheckRunSeed")))
(DFunDef false "checkRunResidue" ((PVar "m")) (ERecordCreate "CheckRunSeed" ((fa "crsOracle" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "m") "mcCells") "matchOracle") "value")) (fa "crsWarnings" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "m") "mcCells") "matchWarnings") "value")))))
(DTypeSig true "seedCheckRun" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CheckRunSeed")))
(DFunDef false "seedCheckRun" ((PVar "oracleDecls")) (ERecordCreate "CheckRunSeed" ((fa "crsOracle" (EApp (EVar "buildOracle") (EVar "oracleDecls"))) (fa "crsWarnings" (EListLit)))))
(DTypeSig true "seedCheckRunOver" (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CheckRunSeed"))))
(DFunDef false "seedCheckRunOver" ((PVar "acc") (PVar "front")) (ERecordCreate "CheckRunSeed" ((fa "crsOracle" (EApp (EApp (EVar "buildOracleOver") (EVar "acc")) (EVar "front"))) (fa "crsWarnings" (EListLit)))))
(DTypeSig true "enterStampCtx" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "StampCtx") (TyCon "ModuleCtx"))))
(DFunDef false "enterStampCtx" ((PVar "saved") (PVar "ctx")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EVar "ctx") "scModuleCtx")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleCtxFrom") (EVar "False")) (EVar "s")) (EVar "s")) (EVar "saved")) (EVar "s")) (EVar "s")))))
(DTypeSig false "emptyDeclEnvs" (TyCon "DeclEnvs"))
(DFunDef false "emptyDeclEnvs" () (ERecordCreate "DeclEnvs" ((fa "deModules" (EListLit)) (fa "deOrdIndex" (EVar "omEmpty")) (fa "deDefiners" (EVar "omEmpty")) (fa "deAmbigValues" (EVar "omEmpty")) (fa "deAllDecls" (EListLit)) (fa "deData" (EVar "emptyDataEnv")) (fa "deImpls" (EVar "emptyImplEnv")) (fa "deIfaces" (EVar "emptyClassEnv")) (fa "deMethods" (EVar "emptyMethodEnv")) (fa "deKindsBefore" (EVar "omEmpty")) (fa "deNameIndexBefore" (EVar "omEmpty")) (fa "dePolaritiesBefore" (EVar "omEmpty")) (fa "deAtomsBefore" (EVar "omEmpty")) (fa "deOwnersBefore" (EVar "omEmpty")) (fa "deOwnerModules" (EVar "omEmpty")) (fa "deReach" (EVar "omEmpty")) (fa "deScopes" (EVar "omEmpty")) (fa "deAliasesBefore" (EVar "omEmpty")) (fa "deAliasesAcyclic" (EVar "False")) (fa "deAliasesByName" (EVar "omEmpty")) (fa "deOverlayIdx" (EVar "omEmpty")))))
(DTypeSig true "emptyDeclEnvSeedAcc" (TyCon "DeclEnvSeedAcc"))
(DFunDef false "emptyDeclEnvSeedAcc" () (ERecordCreate "DeclEnvSeedAcc" ((fa "dsKAcc" (EListLit)) (fa "dsOAcc" (EVar "omEmpty")) (fa "dsNAcc" (EVar "omEmpty")) (fa "dsKinds" (EVar "omEmpty")) (fa "dsOwners" (EVar "omEmpty")) (fa "dsNames" (EVar "omEmpty")))))
(DTypeSig true "plainModuleSeed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "ModuleSeed")))
(DFunDef false "plainModuleSeed" ((PVar "schemes")) (ERecordCreate "ModuleSeed" ((fa "msSchemes" (EVar "schemes")) (fa "msImportedValues" (EVar "omEmpty")) (fa "msImportedNames" (EVar "omEmpty")) (fa "msImportedExterns" (EVar "omEmpty")) (fa "msImportedDictNames" (EListLit)) (fa "msSuppliers" (EVar "None")))))
(DTypeSig true "emptyDataEnv" (TyCon "DataEnv"))
(DFunDef false "emptyDataEnv" () (ERecordCreate "DataEnv" ((fa "deTypes" (EListLit)) (fa "deCtorIdents" (EVar "omEmpty")) (fa "deRecordIdents" (EVar "omEmpty")) (fa "deFieldOwnerIdents" (EVar "omEmpty")) (fa "deAliases" (EListLit)))))
(DTypeSig true "emptyImplEnv" (TyCon "ImplEnv"))
(DFunDef false "emptyImplEnv" () (ERecordCreate "ImplEnv" ((fa "ieRows" (EListLit)) (fa "ieRequiring" (EListLit)) (fa "ieConcrete" (EVar "mregEmpty")) (fa "ieHeadless" (EVar "mregEmpty")) (fa "ieByHead" (EVar "mregEmpty")) (fa "ieRequiringByHead" (EVar "mregEmpty")) (fa "ieOwned" (EVar "M.empty")) (fa "ieScope" (EVar "ScopeAll")) (fa "ieMalformedHeads" (EVar "False")) (fa "ieWrongCount" (EListLit)))))
(DTypeSig true "emptyClassEnv" (TyCon "ClassEnv"))
(DFunDef false "emptyClassEnv" () (ERecordCreate "ClassEnv" ((fa "ceRows" (EListLit)) (fa "ceByKey" (EVar "regEmpty")) (fa "ceAcyclic" (EVar "False")))))
(DTypeSig true "emptyMethodEnv" (TyCon "MethodEnv"))
(DFunDef false "emptyMethodEnv" () (ERecordCreate "MethodEnv" ((fa "meByName" (EVar "omEmpty")) (fa "meExports" (EVar "omEmpty")) (fa "meIfaceExports" (EVar "omEmpty")) (fa "meIfaceKeys" (EVar "omEmpty")) (fa "meCoreIfaceSet" (EVar "omEmpty")) (fa "meSubjectExports" (EVar "omEmpty")) (fa "meSubjectIfaceExports" (EVar "omEmpty")))))
(DTypeSig false "emptyTcConfig" (TyCon "TcConfig"))
(DFunDef false "emptyTcConfig" () (ERecordCreate "TcConfig" ((fa "tcIoJoin" (EListLit)) (fa "tcIoJoinProfile" (ELit (LString ""))) (fa "tcStdlibOwned" (EVar "omEmpty")) (fa "tcFlatEntryIsStdlib" (EVar "False")) (fa "tcIncrements" (EVar "omEmpty")) (fa "tcCompiled" (EVar "omEmpty")) (fa "tcKey" (ELit (LString "\n\n"))) (fa "tcSibling" (EListLit)))))
(DTypeSig true "tcConfigOf" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "DriveInputs") (TyCon "TcConfig"))))
(DFunDef false "tcConfigOf" ((PVar "ioJoin") (PVar "inputs")) (ERecordCreate "TcConfig" ((fa "tcIoJoin" (EVar "ioJoin")) (fa "tcIoJoinProfile" (EFieldAccess (EVar "inputs") "diProfileName")) (fa "tcStdlibOwned" (EFieldAccess (EVar "inputs") "diStdlibOwned")) (fa "tcIncrements" (EFieldAccess (EVar "inputs") "diIncrements")) (fa "tcCompiled" (EFieldAccess (EVar "inputs") "diCompiled")) (fa "tcFlatEntryIsStdlib" (EFieldAccess (EVar "inputs") "diFlatEntryIsStdlib")) (fa "tcKey" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "inputs") "diProfileName"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "inputs") "diFlatEntryIsStdlib"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EVar "omKeys") (EFieldAccess (EVar "inputs") "diStdlibOwned"))))) (ELit (LString "")))) (fa "tcSibling" (EFieldAccess (EVar "inputs") "diSibling")))))
(DTypeSig true "initialGraphCtx" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyCon "GraphRun") (TyCon "GraphCtx"))))
(DFunDef false "initialGraphCtx" ((PVar "ctors") (PVar "run")) (ERecordCreate "GraphCtx" ((fa "crossRun" (EApp (EVar "freshCrossRun") (EVar "ctors"))) (fa "graphRun" (EVar "run")) (fa "effectDomains" (EApp (EVar "Ref") (EListLit))) (fa "effectDomainIndex" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "config" (EApp (EVar "Ref") (EVar "emptyTcConfig"))) (fa "trace" (EVar "None")) (fa "graphRejected" (EListLit)) (fa "declEnvsRef" (EApp (EVar "Ref") (EVar "emptyDeclEnvs"))) (fa "abstractRecordTypesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "argDispatchIdxByIdRef" (EApp (EVar "Ref") (EListLit))) (fa "dictEligibleRef" (EApp (EVar "Ref") (EListLit))) (fa "dictEligibleSetRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "builtinExternNamesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "promotionHarvestRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "mainSchemeRef" (EApp (EVar "Ref") (EVar "None"))) (fa "markSetsRef" (EApp (EVar "Ref") (EVar "None"))) (fa "typeErrorsSticky" (EApp (EVar "Ref") (EVar "False"))) (fa "typeErrorsStickyDiags" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig true "interners" (TyApp (TyCon "Ref") (TyCon "Interners")))
(DFunDef false "interners" () (EApp (EVar "Ref") (EApp (EVar "internersOf") (EApp (EApp (EVar "initialGraphCtx") (EVar "builtinCtors")) (EApp (EVar "freshGraphRun") (ELit LUnit))))))
(DTypeSig true "internersOf" (TyFun (TyCon "GraphCtx") (TyCon "Interners")))
(DFunDef false "internersOf" ((PVar "c")) (ERecordCreate "Interners" ((fa "lineage" (ERecordCreate "Lineage" ((fa "lnEvCounter" (EFieldAccess (EFieldAccess (EVar "c") "graphRun") "evCounter")) (fa "lnLocalAbs" (EFieldAccess (EFieldAccess (EVar "c") "graphRun") "localAbs")) (fa "lnGrants" (EFieldAccess (EFieldAccess (EVar "c") "graphRun") "grants")) (fa "lnTyvarHigh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "lnEffvarHigh" (EApp (EVar "Ref") (ELit (LInt 0))))))) (fa "externCatalog" (EFieldAccess (EVar "c") "builtinExternNamesRef")))))
(DTypeSig true "noteInterners" (TyFun (TyCon "GraphCtx") (TyCon "Unit")))
(DFunDef false "noteInterners" ((PVar "c")) (EBlock (DoLet false false (PVar "high") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoLet false false (PVar "next") (EApp (EVar "internersOf") (EVar "c"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "interners")) (EVariantUpdate "Interners" (EVar "next") ((fa "lineage" (EVariantUpdate "Lineage" (EFieldAccess (EVar "next") "lineage") ((fa "lnTyvarHigh" (EFieldAccess (EVar "high") "lnTyvarHigh")) (fa "lnEffvarHigh" (EFieldAccess (EVar "high") "lnEffvarHigh")))))))))))
(DTypeSig true "raiseToHighWater" (TyFun (TyCon "GraphCtx") (TyCon "Unit")))
(DFunDef false "raiseToHighWater" ((PVar "gctx")) (EBlock (DoLet false false (PVar "lineage") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoLet false false (PVar "r") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "tyvarCounter")) (EApp (EApp (EMethodRef "max") (EFieldAccess (EFieldAccess (EVar "r") "tyvarCounter") "value")) (EFieldAccess (EFieldAccess (EVar "lineage") "lnTyvarHigh") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "effvarCounter")) (EApp (EApp (EMethodRef "max") (EFieldAccess (EFieldAccess (EVar "r") "effvarCounter") "value")) (EFieldAccess (EFieldAccess (EVar "lineage") "lnEffvarHigh") "value"))))))
(DTypeSig true "reserveModuleEvidence" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "reserveModuleEvidence" ((PVar "floor") (PVar "count")) (EBlock (DoLet false false (PVar "counter") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage") "lnEvCounter")) (DoLet false false (PVar "first") (EApp (EApp (EMethodRef "max") (EVar "floor")) (EFieldAccess (EVar "counter") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EVar "first") (EDictApp "count")))) (DoExpr (EVar "first"))))
(DTypeSig true "interfaceHighWater" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "interfaceHighWater" (PWild) (EBlock (DoLet false false (PVar "lineage") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoExpr (EApp (EApp (EMethodRef "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnTyvarHigh") "value")) (EFieldAccess (EFieldAccess (EVar "lineage") "lnEffvarHigh") "value")))))
(DTypeSig true "raiseHighWaterTo" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "raiseHighWaterTo" ((PVar "high")) (EBlock (DoLet false false (PVar "lineage") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lineage") "lnTyvarHigh")) (EApp (EApp (EMethodRef "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnTyvarHigh") "value")) (EVar "high")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lineage") "lnEffvarHigh")) (EApp (EApp (EMethodRef "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnEffvarHigh") "value")) (EVar "high"))))))
(DTypeSig true "noteHighWater" (TyFun (TyCon "GraphCtx") (TyCon "Unit")))
(DFunDef false "noteHighWater" ((PVar "gctx")) (EBlock (DoLet false false (PVar "lineage") (EFieldAccess (EFieldAccess (EVar "interners") "value") "lineage")) (DoLet false false (PVar "r") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lineage") "lnTyvarHigh")) (EApp (EApp (EMethodRef "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnTyvarHigh") "value")) (EFieldAccess (EFieldAccess (EVar "r") "tyvarCounter") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "lineage") "lnEffvarHigh")) (EApp (EApp (EMethodRef "max") (EFieldAccess (EFieldAccess (EVar "lineage") "lnEffvarHigh") "value")) (EFieldAccess (EFieldAccess (EVar "r") "effvarCounter") "value"))))))
(DTypeSig true "probeGraphCtx" (TyFun (TyCon "Unit") (TyCon "GraphCtx")))
(DFunDef false "probeGraphCtx" (PWild) (EApp (EApp (EVar "initialGraphCtx") (EVar "builtinCtors")) (EApp (EVar "freshGraphRun") (ELit LUnit))))
(DTypeSig true "freshSubRecordsOf" (TyFun (TyCon "GraphCtx") (TyCon "GraphCtx")))
(DFunDef false "freshSubRecordsOf" ((PVar "g")) (EVariantUpdate "GraphCtx" (EVar "g") ((fa "crossRun" (EApp (EVar "freshCrossRun") (EVar "builtinCtors"))) (fa "graphRun" (EApp (EVar "freshGraphRun") (ELit LUnit))))))
(DTypeSig false "wNew" (TyFun (TyCon "Unit") (TyApp (TyCon "Windowed") (TyVar "a"))))
(DFunDef false "wNew" (PWild) (ERecordCreate "Windowed" ((fa "items" (EApp (EVar "Ref") (EListLit))) (fa "n" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "resting" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig true "wPush" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Unit"))))
(DFunDef false "wPush" ((PVar "w") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "items")) (EBinOp "::" (EVar "x") (EUnOp "!" (EFieldAccess (EVar "w") "items"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "n")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "w") "n")) (ELit (LInt 1)))))))
(DTypeSig true "wMark" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyCon "Int")))
(DFunDef false "wMark" ((PVar "w")) (EUnOp "!" (EFieldAccess (EVar "w") "n")))
(DTypeSig true "wWindow" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "wWindow" ((PVar "w") (PVar "mark")) (EApp (EApp (EVar "take") (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "w") "n")) (EVar "mark"))) (EUnOp "!" (EFieldAccess (EVar "w") "items"))))
(DTypeSig true "wLive" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "wLive" ((PVar "mctx") (PVar "w") (PVar "mark")) (EBlock (DoLet false false (PTuple (PVar "live") PWild PWild) (EApp (EApp (EApp (EVar "liveSince") (EVar "mctx")) (EVar "w")) (EVar "mark"))) (DoExpr (EVar "live"))))
(DTypeSig true "wRest" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "a") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))))) (TyCon "Unit"))))))
(DFunDef false "wRest" ((PVar "mctx") (PVar "w") (PVar "mark") (PVar "restsOn")) (EBlock (DoLet false false (PTuple (PVar "entries") (PVar "known") (PVar "older")) (EApp (EApp (EApp (EVar "liveSince") (EVar "mctx")) (EVar "w")) (EVar "mark"))) (DoLet false true (PVar "sorted") (ELam ((PTuple (PVar "live") (PVar "cells") (PVar "some"))) (ELam ((PVar "x")) (EMatch (EApp (EVar "restsOn") (EVar "x")) (arm (PCon "None") () (ETuple (EBinOp "::" (EVar "x") (EVar "live")) (EVar "cells") (EVar "some"))) (arm (PCon "Some" (PVar "on")) () (ETuple (EVar "live") (EBinOp "++" (EVar "on") (EVar "cells")) (EVar "True"))))))) (DoLet false false (PTuple (PVar "live") (PVar "cells") (PVar "some")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "sorted")) (ETuple (EListLit) (EVar "known") (EVar "False"))) (EVar "entries"))) (DoExpr (EIf (EVar "some") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "resting")) (EBinOp "::" (ERecordCreate "Resting" ((fa "rsFrom" (EVar "mark")) (fa "rsTo" (EUnOp "!" (EFieldAccess (EVar "w") "n"))) (fa "rsLive" (EApp (EVar "reverseL") (EVar "live"))) (fa "rsOlder" (EVar "older")) (fa "rsOn" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "distinctCells") (EVar "cells")))))) (EApp (EApp (EVar "dropWhile") (ELam ((PVar "r")) (EBinOp ">=" (EFieldAccess (EVar "r") "rsFrom") (EVar "mark")))) (EFieldAccess (EFieldAccess (EVar "w") "resting") "value")))) (ELit LUnit)))))
(DTypeSig false "liveSince" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "liveSince" ((PVar "mctx") (PVar "w") (PVar "mark")) (ELetGroup ((lgb "go" (clause ((PVar "now") (PVar "xs") (PCons (PVar "r") (PVar "rest")) (PVar "chunks") (PVar "cells")) (EIf (EBinOp ">=" (EFieldAccess (EVar "r") "rsFrom") (EVar "mark")) (EIf (EApp (EApp (EVar "allList") (EApp (EVar "isDeeperThanOwner") (EVar "mctx"))) (EFieldAccess (EVar "r") "rsOn")) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "r") "rsFrom")) (EFieldAccess (EVar "r") "rsOlder")) (EVar "rest")) (EBinOp "::" (EFieldAccess (EVar "r") "rsLive") (EBinOp "::" (EApp (EApp (EVar "take") (EBinOp "-" (EVar "now") (EFieldAccess (EVar "r") "rsTo"))) (EVar "xs")) (EVar "chunks")))) (EBinOp "++" (EFieldAccess (EVar "r") "rsOn") (EVar "cells"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EFieldAccess (EVar "r") "rsFrom")) (EFieldAccess (EVar "r") "rsOlder")) (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "take") (EBinOp "-" (EVar "now") (EFieldAccess (EVar "r") "rsFrom"))) (EVar "xs")) (EVar "chunks"))) (EVar "cells"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "now") (PVar "xs") PWild (PVar "chunks") (PVar "cells")) (EBlock (DoLet false false (PTuple (PVar "oldest") (PVar "older")) (EApp (EApp (EVar "splitAt") (EBinOp "-" (EVar "now") (EVar "mark"))) (EVar "xs"))) (DoExpr (ETuple (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "later") (PVar "chunk")) (EBinOp "++" (EVar "chunk") (EVar "later")))) (EVar "oldest")) (EVar "chunks")) (EVar "cells") (EVar "older"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EUnOp "!" (EFieldAccess (EVar "w") "n"))) (EUnOp "!" (EFieldAccess (EVar "w") "items"))) (EFieldAccess (EFieldAccess (EVar "w") "resting") "value")) (EListLit)) (EListLit))))
(DTypeSig true "isDeeperThanOwner" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Bool"))))
(DFunDef false "isDeeperThanOwner" ((PVar "mctx") (PVar "cell")) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "Unbound" PWild (PVar "level")) () (EBinOp ">" (EVar "level") (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1))))) (arm (PCon "Link" PWild) () (EVar "False"))))
(DTypeSig true "distinctCells" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Tyvar"))))))
(DFunDef false "distinctCells" ((PVar "cells")) (EBlock (DoLet false true (PVar "add") (ELam ((PVar "byId")) (ELam ((PVar "cell")) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "Unbound" (PVar "id") PWild) () (EApp (EApp (EApp (EVar "M.insert") (EVar "id")) (EVar "cell")) (EVar "byId"))) (arm (PCon "Link" PWild) () (EVar "byId")))))) (DoExpr (EApp (EVar "M.entries") (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "add")) (EVar "M.empty")) (EVar "cells"))))))
(DTypeSig true "wAll" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "wAll" ((PVar "w")) (EUnOp "!" (EFieldAccess (EVar "w") "items")))
(DTypeSig true "wSnapshot" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "wSnapshot" ((PVar "w")) (ETuple (EUnOp "!" (EFieldAccess (EVar "w") "items")) (EUnOp "!" (EFieldAccess (EVar "w") "n"))))
(DTypeSig true "wRestore" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "wRestore" ((PVar "w") (PVar "snap")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "items")) (EApp (EVar "fst") (EVar "snap")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "n")) (EApp (EVar "snd") (EVar "snap")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "resting")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "<=" (EFieldAccess (EVar "r") "rsTo") (EApp (EVar "snd") (EVar "snap"))))) (EFieldAccess (EFieldAccess (EVar "w") "resting") "value"))))))
(DTypeSig true "wPushAll" (TyFun (TyApp (TyCon "Windowed") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "wPushAll" (PWild (PList)) (ELit LUnit))
(DFunDef false "wPushAll" ((PVar "w") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wPush") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "wPushAll") (EVar "w")) (EVar "rest")))))
(DTypeSig true "emptyShadowDicts" (TyCon "ShadowDicts"))
(DFunDef false "emptyShadowDicts" () (ERecordCreate "ShadowDicts" ((fa "sdMonos" (EListLit)) (fa "sdIfaces" (EListLit)) (fa "sdArgVecs" (EListLit)))))
(DTypeSig false "freshCrossRun" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyCon "CrossRun")))
(DFunDef false "freshCrossRun" ((PVar "ctors")) (ERecordCreate "CrossRun" ((fa "universeMethodRowsRef" (EApp (EVar "Ref") (EVar "emptyMethodRowUniverse"))) (fa "universeMethodDispatchIdxByIdRef" (EApp (EVar "Ref") (EListLit))) (fa "universeDataCtors" (EApp (EVar "Ref") (EListLit))) (fa "universeCtorPop" (EApp (EVar "Ref") (EVar "ctors"))) (fa "universeRecordPop" (EApp (EVar "Ref") (EVar "spEmpty"))) (fa "builtinClassesRef" (EApp (EVar "Ref") (EVar "emptyBuiltinClasses"))) (fa "crossModuleFunPredicateSlotsRef" (EApp (EVar "Ref") (EApp (EVar "funSlotTableOf") (EListLit)))) (fa "crossModuleFunPredicateSlotsQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "crossModuleFunConstraintDeclaredRef" (EApp (EVar "Ref") (EListLit))) (fa "crossModuleFunConstraintDeclaredQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "crossModuleMethodPredicateSlotsRef" (EApp (EVar "Ref") (EListLit))) (fa "crossModuleMethodPredicateSlotsQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "coreSchemeObligationsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "crossModuleSchemeOblsQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "initOrdersRef" (EApp (EVar "Ref") (EListLit))) (fa "storedReadsRef" (EApp (EVar "Ref") (EVar "emptyStored"))) (fa "foreignSymbolsRef" (EApp (EVar "Ref") (EVar "omEmpty"))))))
(DTypeSig true "mctxAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ModuleCtx") (TyCon "ModuleCtx"))))
(DFunDef false "mctxAt" ((PVar "loc") (PVar "mctx")) (EIf (EApp (EApp (EVar "sameSpan") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "mctx") (ERecordUpdate (EVar "mctx") ((fa "mcLoc" (EVar "loc"))))))
(DTypeSig false "sameSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "sameSpan" ((PCon "None") (PCon "None")) (EVar "True"))
(DFunDef false "sameSpan" ((PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) (EApp (EApp (EVar "locEq") (EVar "a")) (EVar "b")))
(DFunDef false "sameSpan" ((PCon "None") (PCon "Some" PWild)) (EVar "False"))
(DFunDef false "sameSpan" ((PCon "Some" PWild) (PCon "None")) (EVar "False"))
(DTypeSig true "mctxAtIfSome" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ModuleCtx") (TyCon "ModuleCtx"))))
(DFunDef false "mctxAtIfSome" ((PCon "None") (PVar "mctx")) (EVar "mctx"))
(DFunDef false "mctxAtIfSome" ((PVar "loc") (PVar "mctx")) (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx")))
(DTypeSig true "dynAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DynCtx") (TyCon "DynCtx"))))
(DFunDef false "dynAt" ((PVar "loc") (PVar "dyn")) (EIf (EApp (EApp (EVar "sameSpan") (EVar "loc")) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EVar "dyn") (ERecordUpdate (EVar "dyn") ((fa "dcModule" (ERecordUpdate (EFieldAccess (EVar "dyn") "dcModule") ((fa "mcLoc" (EVar "loc")))))))))
(DTypeSig true "dynAtIfSome" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DynCtx") (TyCon "DynCtx"))))
(DFunDef false "dynAtIfSome" ((PCon "None") (PVar "dyn")) (EVar "dyn"))
(DFunDef false "dynAtIfSome" ((PVar "loc") (PVar "dyn")) (EApp (EApp (EVar "dynAt") (EVar "loc")) (EVar "dyn")))
(DTypeSig true "dynJudging" (TyFun (TyCon "DynCtx") (TyCon "DynCtx")))
(DFunDef false "dynJudging" ((PVar "dyn")) (ERecordUpdate (EVar "dyn") ((fa "dcModule" (ERecordUpdate (EFieldAccess (EVar "dyn") "dcModule") ((fa "mcJudged" (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc"))))))))
(DTypeSig true "envAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))
(DFunDef false "envAt" ((PVar "loc") (PVar "env")) (EIf (EApp (EApp (EVar "sameSpan") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EVar "env") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcModule" (ERecordUpdate (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") ((fa "mcLoc" (EVar "loc"))))))))))))
(DTypeSig true "envAtIfSome" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))
(DFunDef false "envAtIfSome" ((PCon "None") (PVar "env")) (EVar "env"))
(DFunDef false "envAtIfSome" ((PVar "loc") (PVar "env")) (EApp (EApp (EVar "envAt") (EVar "loc")) (EVar "env")))
(DTypeSig true "renderEvidenceBinder" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvidenceBinderId") (TyCon "String"))))
(DFunDef false "renderEvidenceBinder" ((PVar "gctx") (PCon "EvidenceBinderId" (PVar "sid") (PVar "ordinal"))) (EMatch (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "sid")) "sfOwner") (arm (PCon "BindingOwner" (PVar "owner")) () (EApp (EApp (EVar "dictParamName") (EVar "owner")) (EVar "ordinal"))) (arm (PCon "ImplMethodOwner" PWild (PVar "owner")) () (EApp (EApp (EVar "dictParamName") (EVar "owner")) (EVar "ordinal"))) (arm (PCon "LocalBindingOwner" (PVar "owner")) () (EApp (EApp (EVar "dictParamName") (EVar "owner")) (EVar "ordinal"))) (arm (PCon "DefaultBodyOwner" (PVar "owner")) () (EIf (EBinOp "==" (EVar "ordinal") (EVar "defaultReceiverOrdinal")) (EApp (EVar "defaultReceiverDict") (EFieldAccess (EVar "owner") "dbiMethod")) (EApp (EApp (EVar "dictParamName") (EFieldAccess (EVar "owner") "dbiMethod")) (EVar "ordinal")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "evidence binder outside binding scope"))))))
(DTypeSig true "freshGraphRun" (TyFun (TyCon "Unit") (TyCon "GraphRun")))
(DFunDef false "freshGraphRun" (PWild) (ERecordCreate "GraphRun" ((fa "tyvarCounter" (EApp (EVar "Ref") (ELit (LInt 1)))) (fa "effvarCounter" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "ctorExistentialsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "patternAuthIdsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "anyExistentialsRef" (EApp (EVar "Ref") (EVar "False"))) (fa "goals" (EApp (EVar "Ref") (EListLit))) (fa "numlitRefs" (EApp (EVar "Ref") (EListLit))) (fa "numlitN" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "gGiven" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "moduleRanges" (EApp (EVar "Ref") (EListLit))) (fa "stampCtxs" (EApp (EVar "Ref") (EListLit))) (fa "goalsN" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "evCounter" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "evBase" (ELit (LInt 0))) (fa "evJudged" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "evScopedJudged" (EApp (EVar "Ref") (EListLit))) (fa "evTable" (EApp (EVar "Ref") (EListLit))) (fa "evCells" (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (ELit (LInt 0))) (EVar "None")))) (fa "siteCells" (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (ELit (LInt 0))) (EVar "None")))) (fa "scopeStore" (EApp (EVar "Scopes.freshScopeStore") (ELit LUnit))) (fa "localAbs" (EApp (EVar "freshLocalAbsState") (ELit LUnit))) (fa "grants" (EApp (EVar "freshGrantState") (ELit LUnit))) (fa "binderPending" (EApp (EVar "Ref") (EListLit))) (fa "binderRows" (EApp (EVar "Ref") (EVar "emptyBinderTypes"))) (fa "binderLog" (EApp (EVar "Ref") (EListLit))) (fa "liveRoots" (EApp (EVar "Ref") (EListLit))) (fa "liveNumRoots" (EApp (EVar "Ref") (EListLit))) (fa "liveNumGoals" (EApp (EVar "Ref") (EListLit))) (fa "liveGoals" (EApp (EVar "Ref") (EListLit))))))
(DTypeSig true "currentScopeStore" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "ScopeStore"))))
(DFunDef false "currentScopeStore" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "scopeStore"))
(DTypeSig true "graphLineageRun" (TyFun (TyCon "Lineage") (TyCon "GraphRun")))
(DFunDef false "graphLineageRun" ((PVar "lineage")) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EFieldAccess (EVar "lineage") "lnEvCounter") "value")) (DoLet false false (PVar "base") (EVar "n")) (DoLet false false (PVar "localAbs") (EFieldAccess (EVar "lineage") "lnLocalAbs")) (DoLet false false (PVar "fresh") (EApp (EVar "freshGraphRun") (ELit LUnit))) (DoLet false false (PVar "grants") (ERecordUpdate (EFieldAccess (EVar "lineage") "lnGrants") ((fa "gsOccs" (EFieldAccess (EFieldAccess (EVar "fresh") "grants") "gsOccs")) (fa "gsGrantOnly" (EFieldAccess (EFieldAccess (EVar "fresh") "grants") "gsGrantOnly"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "fresh") "evCounter")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "fresh") "evJudged")) (EVar "base"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "localAbs") "lasQuantified")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "grants") "gsSourceless")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "grants") "gsBodies")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "grants") "gsBounds")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "grants") "gsValueBounds")) (EVar "omEmpty"))) (DoExpr (EVariantUpdate "GraphRun" (EVar "fresh") ((fa "localAbs" (EVar "localAbs")) (fa "grants" (EVar "grants")) (fa "evBase" (EVar "base")))))))
(DTypeSig true "freshModuleCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "String") (TyCon "ModuleCtx")))))
(DFunDef false "freshModuleCtx" ((PVar "gctx") (PVar "seed") (PVar "mid")) (ERecordCreate "ModuleCtx" ((fa "mcCells" (EApp (EApp (EVar "freshModuleCells") (EVar "seed")) (EVar "mid"))) (fa "mcGraph" (EVar "gctx")) (fa "mcLoc" (EVar "None")) (fa "mcJudged" (EVar "None")))))
(DTypeSig false "freshModuleCells" (TyFun (TyCon "CheckRunSeed") (TyFun (TyCon "String") (TyCon "ModuleCells"))))
(DFunDef false "freshModuleCells" ((PVar "seed") (PVar "mid")) (ERecordCreate "ModuleCells" ((fa "currentScope" (EApp (EVar "Ref") (EVar "ScopeClosed"))) (fa "admittedOccObls" (EApp (EVar "Ref") (EListLit))) (fa "curEffect" (EApp (EVar "Ref") (EListLit))) (fa "effectSummaries" (EApp (EVar "EffectSolver.newSolver") (ELit LUnit))) (fa "pendingJoinsRef" (EApp (EVar "Ref") (EListLit))) (fa "pendingJoinRoots" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "fileValueFlows" (EApp (EVar "wNew") (ELit LUnit))) (fa "openEffectScopes" (EApp (EVar "Ref") (EListLit))) (fa "fileBoundCandidates" (EApp (EVar "Ref") (EListLit))) (fa "moduleBoundCandidates" (EApp (EVar "Ref") (EListLit))) (fa "rigidEffvarsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "rigidAuthvarsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "effectSitesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "openRowSites" (EApp (EVar "Ref") (EListLit))) (fa "rowFailureReportedRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "typeErrorKeySetRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "escapedExistentialsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "openedAuthvarsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "indexSubstitutedRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "extendedBindersRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "displayHiddenBindersRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "openedExistentialsRef" (EApp (EVar "Ref") (EListLit))) (fa "openedExistentialsStackRef" (EApp (EVar "Ref") (EListLit))) (fa "recordPopRef" (EApp (EVar "Ref") (EVar "spEmpty"))) (fa "fieldOwnersRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dataParamKindsRef" (EApp (EVar "Ref") (EListLit))) (fa "dataParamNameIndexRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dataParamPolarityIdxRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dataParamPolarityRef" (EApp (EVar "Ref") (EListLit))) (fa "dataParamRowAtomsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "aliasTableRef" (EApp (EVar "Ref") (ERecordCreate "AliasTable" ((fa "atRows" (EListLit)) (fa "atByName" (EVar "omEmpty")) (fa "atRowLed" (EVar "False")))))) (fa "numLitFromIntAnchorRef" (EApp (EVar "Ref") (EVar "None"))) (fa "bodyImplEnvRef" (EApp (EVar "Ref") (EVar "emptyImplEnv"))) (fa "malformedHeadsRef" (EApp (EVar "Ref") (EVar "None"))) (fa "methodAliasEntriesRef" (EApp (EVar "Ref") (EVar "niEmpty"))) (fa "methodScopeCtxRef" (EApp (EVar "Ref") (EVar "None"))) (fa "methodScopeMemoRef" (EApp (EVar "Ref") (ETuple (EVar "None") (EApp (EVar "HM.new") (ELit LUnit))))) (fa "aliasMethodOriginsRef" (EApp (EVar "Ref") (EVar "niEmpty"))) (fa "implObls" (EApp (EVar "wNew") (ELit LUnit))) (fa "poisonedVars" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "deferrableVarIds" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "liveMembersRef" (EApp (EVar "Ref") (EVar "noLiveMembers"))) (fa "quiescentGoalsRef" (EApp (EVar "Ref") (EListLit))) (fa "heldLiveGoalsRef" (EApp (EVar "Ref") (EListLit))) (fa "heldWrittenGoals" (EApp (EVar "wNew") (ELit LUnit))) (fa "annotatedGoalsRef" (EApp (EVar "Ref") (EListLit))) (fa "determinedRowsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "declaredSigVarIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "tupleCallCandidates" (EApp (EVar "Ref") (EListLit))) (fa "numlitVarLocs" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "numlitRanges" (EApp (EVar "Ref") (EListLit))) (fa "wideLitRanges" (EApp (EVar "Ref") (EListLit))) (fa "patLitPending" (EApp (EVar "Ref") (EListLit))) (fa "patLitDeferred" (EApp (EVar "Ref") (EListLit))) (fa "patLitOpen" (EApp (EVar "Ref") (EListLit))) (fa "matchChecksDeferred" (EApp (EVar "Ref") (EListLit))) (fa "wholeLabelReads" (EApp (EVar "Ref") (ETuple (EListLit) (EVar "omEmpty")))) (fa "bindersWarned" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "indexDiscardsHeld" (EApp (EVar "Ref") (EListLit))) (fa "fieldReadsHeld" (EApp (EVar "Ref") (EListLit))) (fa "numlitOpen" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "numlitOpLocs" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "numlitCtxTags" (EApp (EVar "Ref") (EVar "M.empty"))) (fa "localBindRefs" (EApp (EVar "Ref") (EListLit))) (fa "localSchemesOut" (EApp (EVar "Ref") (EListLit))) (fa "ctorsOut" (EApp (EVar "Ref") (EVar "spEmpty"))) (fa "seedOut" (EApp (EVar "Ref") (EApp (EVar "plainModuleSeed") (EListLit)))) (fa "funPredicateSlotsRef" (EApp (EVar "Ref") (EListLit))) (fa "funPredicateSlotsIdxRef" (EApp (EVar "Ref") (EApp (EVar "predicateSlotIndexOf") (EListLit)))) (fa "statedContextRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "funConstraintDeclaredRef" (EApp (EVar "Ref") (EListLit))) (fa "funConstraintDeclaredMemoRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "currentImportDefinersRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "currentImportOriginsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "importedSchemeOblsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "obls" (EApp (EVar "wNew") (ELit LUnit))) (fa "absorptions" (EApp (EVar "wNew") (ELit LUnit))) (fa "schemeObligationsRef" (EApp (EVar "Ref") (EListLit))) (fa "schemeDefIdsRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "methodPredicateSlotsRef" (EApp (EVar "Ref") (EListLit))) (fa "methodPredicateSlotsMemoRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "currentFn" (EApp (EVar "Ref") (ELit (LString "")))) (fa "residualUnivRef" (EApp (EVar "Ref") (EVar "emptyImplUniverse"))) (fa "promotedRef" (EApp (EVar "Ref") (EListLit))) (fa "fieldOwnerModulesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "fieldOwnerReachRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "typeErrors" (EApp (EVar "wNew") (ELit LUnit))) (fa "typeErrorMsgSetRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "typeErrorSitesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "exprPartsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "ambiguitySitesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "ambiguityVarsRef" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "errorsDetected" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "explainedSpans" (EApp (EVar "Ref") (EListLit))) (fa "performingLocals" (EApp (EVar "Ref") (EListLit))) (fa "occursCheckFailed" (EApp (EVar "Ref") (EVar "False"))) (fa "currentLevel" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "markingRef" (EApp (EVar "Ref") (EVar "None"))) (fa "standaloneValuesRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "methodDispatchIdxByIdRef" (EApp (EVar "Ref") (EListLit))) (fa "matchOracle" (EApp (EVar "Ref") (EFieldAccess (EVar "seed") "crsOracle"))) (fa "matchWarnings" (EApp (EVar "Ref") (EFieldAccess (EVar "seed") "crsWarnings"))) (fa "sigNameSetRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "sigTyMapRef" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "currentModuleRef" (EApp (EVar "Ref") (EVar "mid"))) (fa "invocationBasisRef" (EApp (EVar "Ref") (EApp (EVar "RecordedBasis") (EApp (EApp (EApp (EVar "InvocationView") (EListLit)) (EListLit)) (EListLit))))) (fa "ownPopsRef" (EApp (EVar "Ref") (ETuple (EVar "spEmpty") (EVar "spEmpty")))))))
(DTypeSig true "initialModuleCtx" (TyFun (TyCon "GraphCtx") (TyCon "ModuleCtx")))
(DFunDef false "initialModuleCtx" ((PVar "gctx")) (EApp (EApp (EVar "blankModuleCtx") (EVar "gctx")) (EVar "preludeModuleId")))
(DTypeSig true "blankModuleCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "ModuleCtx"))))
(DFunDef false "blankModuleCtx" ((PVar "gctx") (PVar "mid")) (EApp (EApp (EApp (EVar "freshModuleCtx") (EVar "gctx")) (ERecordCreate "CheckRunSeed" ((fa "crsOracle" (EApp (EVar "builtinOracle") (ELit LUnit))) (fa "crsWarnings" (EListLit))))) (EVar "mid")))
(DTypeSig true "moduleCtxFrom" (TyFun (TyCon "Bool") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleCtx") (TyCon "ModuleCtx"))))))))
(DFunDef false "moduleCtxFrom" ((PVar "detach") (PVar "run") (PVar "tables") (PVar "drain") (PVar "ident") (PVar "entry")) (ERecordCreate "ModuleCtx" ((fa "mcCells" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleCellsFrom") (EVar "detach")) (EFieldAccess (EVar "run") "mcCells")) (EFieldAccess (EVar "tables") "mcCells")) (EFieldAccess (EVar "drain") "mcCells")) (EFieldAccess (EVar "ident") "mcCells")) (EFieldAccess (EVar "entry") "mcCells"))) (fa "mcGraph" (EFieldAccess (EVar "run") "mcGraph")) (fa "mcLoc" (EFieldAccess (EVar "run") "mcLoc")) (fa "mcJudged" (EFieldAccess (EVar "run") "mcJudged")))))
(DTypeSig false "moduleCellsFrom" (TyFun (TyCon "Bool") (TyFun (TyCon "ModuleCells") (TyFun (TyCon "ModuleCells") (TyFun (TyCon "ModuleCells") (TyFun (TyCon "ModuleCells") (TyFun (TyCon "ModuleCells") (TyCon "ModuleCells"))))))))
(DFunDef false "moduleCellsFrom" ((PVar "detach") (PVar "run") (PVar "tables") (PVar "drain") (PVar "ident") (PVar "entry")) (ERecordUpdate (EVar "run") ((fa "sigNameSetRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "tables") "sigNameSetRef"))) (fa "sigTyMapRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "tables") "sigTyMapRef"))) (fa "matchOracle" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "tables") "matchOracle"))) (fa "matchWarnings" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "tables") "matchWarnings"))) (fa "standaloneValuesRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "drain") "standaloneValuesRef"))) (fa "methodDispatchIdxByIdRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "drain") "methodDispatchIdxByIdRef"))) (fa "currentModuleRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "ident") "currentModuleRef"))) (fa "invocationBasisRef" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "ident") "invocationBasisRef"))) (fa "localBindRefs" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "entry") "localBindRefs"))) (fa "localSchemesOut" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "entry") "localSchemesOut"))) (fa "ctorsOut" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "entry") "ctorsOut"))) (fa "seedOut" (EApp (EApp (EVar "refFrom") (EVar "detach")) (EFieldAccess (EVar "entry") "seedOut"))))))
(DTypeSig false "refFrom" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Ref") (TyVar "a")) (TyApp (TyCon "Ref") (TyVar "a")))))
(DFunDef false "refFrom" ((PVar "detach") (PVar "r")) (EIf (EVar "detach") (EApp (EVar "Ref") (EFieldAccess (EVar "r") "value")) (EVar "r")))
(DTypeSig true "carryModuleCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ModuleCtx") (TyCon "ModuleCtx"))))
(DFunDef false "carryModuleCtx" ((PVar "gctx") (PVar "m")) (EBlock (DoLet false false (PVar "fresh") (EApp (EVar "initialModuleCtx") (EVar "gctx"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "moduleCtxFrom") (EVar "True")) (EVar "fresh")) (EVar "m")) (EVar "m")) (EVar "m")) (EVar "fresh")))))
(DTypeSig true "emptySigVars" (TyCon "SigVars"))
(DFunDef false "emptySigVars" () (ERecordCreate "SigVars" ((fa "svRows" (EListLit)) (fa "svAuths" (EListLit)) (fa "svKinds" (EListLit)) (fa "svAlias" (EVar "None")))))
(DTypeSig false "freshLocalAbsState" (TyFun (TyCon "Unit") (TyCon "LocalAbsState")))
(DFunDef false "freshLocalAbsState" (PWild) (ERecordCreate "LocalAbsState" ((fa "lasBinders" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "lasRecOccs" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "lasNext" (EApp (EVar "Ref") (ETuple (ELit (LString "")) (ELit (LString "")) (EVar "omEmpty")))) (fa "lasMinted" (EApp (EVar "Ref") (EListLit))) (fa "lasQuantified" (EApp (EVar "Ref") (EVar "omEmpty"))))))
(DTypeSig false "freshGrantState" (TyFun (TyCon "Unit") (TyCon "GrantState")))
(DFunDef false "freshGrantState" (PWild) (ERecordCreate "GrantState" ((fa "gsOccs" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "gsGrantOnly" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "gsTopIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsLocalIds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsMethods" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsBodies" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "gsLastInst" (EApp (EVar "Ref") (EVar "None"))) (fa "gsLastMethodInst" (EApp (EVar "Ref") (EVar "None"))) (fa "gsSourceless" (EApp (EVar "Ref") (EVar "Map.empty"))) (fa "gsFresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "gsBounds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsValueBounds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsPassingModule" (EApp (EVar "Ref") (ELit (LString "")))) (fa "gsPassingValueBounds" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsPlacedValues" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "gsPlacedBodies" (EApp (EVar "Ref") (EVar "omEmpty"))))))
(DTypeSig true "emptyBuiltinClasses" (TyCon "BuiltinClasses"))
(DFunDef false "emptyBuiltinClasses" () (ERecordCreate "BuiltinClasses" ((fa "bcNum" (EVar "OriginUnresolved")) (fa "bcEq" (EVar "OriginUnresolved")) (fa "bcOrd" (EVar "OriginUnresolved")) (fa "bcSemigroup" (EVar "OriginUnresolved")) (fa "bcNumPresent" (EVar "False")) (fa "bcEqPresent" (EVar "False")) (fa "bcOrdPresent" (EVar "False")) (fa "bcSemigroupPresent" (EVar "False")) (fa "bcPreludeSeeded" (EVar "False")))))
(DTypeSig true "dictParamName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "dictParamName" ((PVar "fn") (PVar "slot")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$dict_")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "slot")))) (ELit (LString ""))))
(DTypeSig true "defaultReceiverOrdinal" (TyCon "Int"))
(DFunDef false "defaultReceiverOrdinal" () (EUnOp "-" (ELit (LInt 1))))
(DTypeSig true "emptyImplUniverse" (TyCon "ImplUniverse"))
(DFunDef false "emptyImplUniverse" () (EApp (EApp (EApp (EVar "ImplUniverse") (EVar "ScopeAll")) (EVar "mregEmpty")) (EVar "mregEmpty")))
(DTypeSig true "builtinCtors" (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))
(DFunDef false "builtinCtors" () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "pop") (PVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "OriginBuiltin")) (EVar "n"))) (EVar "n")) (ELit (LString "Bool"))) (EApp (EVar "monoScheme") (EApp (EVar "tconBuiltin") (ELit (LString "Bool"))))) (EVar "pop")))) (EVar "spEmpty")) (EListLit (ELit (LString "True")) (ELit (LString "False")))))
(DTypeSig true "mintGraphCtx" (TyFun (TyCon "DriveInputs") (TyCon "GraphCtx")))
(DFunDef false "mintGraphCtx" ((PVar "inputs")) (EBlock (DoLet false false (PVar "carried") (EFieldAccess (EVar "interners") "value")) (DoLet false false (PVar "base") (EApp (EApp (EVar "initialGraphCtx") (EVar "builtinCtors")) (EApp (EVar "graphLineageRun") (EFieldAccess (EVar "carried") "lineage")))) (DoLet false false (PVar "gctx") (EVariantUpdate "GraphCtx" (EVar "base") ((fa "trace" (EFieldAccess (EVar "inputs") "diTrace")) (fa "graphRejected" (EFieldAccess (EVar "inputs") "diRejected")) (fa "builtinExternNamesRef" (EFieldAccess (EVar "carried") "externCatalog"))))) (DoExpr (EApp (EVar "noteInterners") (EVar "gctx"))) (DoExpr (EVar "gctx"))))
