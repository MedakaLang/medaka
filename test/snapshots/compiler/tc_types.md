# META
source_lines=4244
stages=DESUGAR,MARK
# SOURCE
-- Typechecker data declarations and state records: every `data` and `type`
-- the checker shares across its stages, with the key format of its grant records.  No
-- cells, no inference.
--
-- Closure rule: this module may not import `types.typecheck`, nor any later
-- `tc_infer_*` or `tc_solve` module.  Everything here sits below them.

import frontend.ast.{
  ImplSource,
  BinderId(..),
  NameRef(..),
  Ns,
  SiblingPair(..),
  Ty(..),
  UsePath,
  TyConOrigin(..),
  Ident(..),
  Route(..),
  EvId(..),
  EvVal(..),
  EvTable,
  Arm(..),
  Expr(..),
  Loc(..),
  Field(..),
  Variant(..),
  Require(..),
  Super(..),
  ImplMethod(..),
  DataVis(..),
  Decl(..),
  TabKey(..),
  EffParamTy(..),
}
import types.repr.{
  AuthResidual(..),
  IfaceRef(..),
  Mono(..),
  Scheme(..),
  Tyvar(..),
  VecObl(..),
}
import support.ordmap.{
  OrdMap,
  omDelete,
  omEmpty,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omMapValues,
}
import hash_map as HM
import support.name_index.{NameIndex}
import support.util.{lookupAssoc, reverseL}
import map.{
  Map,
  entries,
}
import types.effect_rows.{
  EffLabel(..),
  Atom(..),
  EffRow(..),
  Effvar(..),
}
import types.effect_authority.{
  Authority(..),
  Authvar(..),
}
import types.effect_domain.{
  Param(..),
  PathRefusal(..),
}
import types.effect_infer.{
  AlphaBinder(..),
}
import types.effect_solver.{
  SummarySolver,
}
import types.effect_bindings.{
  BindingSummary(..),
}
import types.evidence.{
  EvidenceBinderId(..),
  ScopeId(..),
  SolverEvidence(..),
}
import types.evidence_complete.{
  Inner(..),
}
import types.solver_contract.{
  ClassPredicate(..),
  SolverOutcome(..),
  Wanted(..),
}
import types.registry.{
  regEmpty,
  RegKey,
  Registry,
  HeadKey(..),
  MultiRegistry,
  SpellingPop,
}
import types.scopes.{
  ScopeCursor(..),
  ScopeStore,
}
import types.report_sites.{ReportSites}
import types.publish.{
  TcDiag(..),
  ModDiags,
  PubScheme(..),
  CompletedMains,
  TcReport,
  EntryOutcome,
  noEntryOutcome,
}
import types.disposition.{
  DispositionTable,
}
import types.runtime_types.{
  BinderTypeTable,
}
import frontend.exhaust.{
  Oracle,
  OracleAcc,
}
import types.capability_manifest.{
  EntryKey(..), ManifestSelector, ManifestRequest, CapabilityManifest
}
import types.route_key.{EvIndex}
import types.stored_reads.{StoredTable}

-- Where an obligation the scoped solver holds was recorded, for its report:
-- the location, the body it judges when it is about what a whole body performs
-- (`ModuleCtx.mcJudged`), the binding, and whether an authority obligation is an
-- index row's coverage of an atom rather than one half of an index equality.
public export data ObligationSite = ObligationSite {
  osLoc : Option Loc,
  osBody : Option Loc,
  osFn : String,
  osCovering : Bool,
}

-- record metadata: name → (quantified param ids, result mono, field types).  A
-- global Ref (like the reference's record table) so field access / create /
-- update / patterns can look records up without threading an env field.
-- `RecordInfo params result fields fieldIndex`.  `fields` keeps DECLARATION ORDER
-- (record construction / exhaustiveness / owner rendering read it); fieldIndex
-- is a name→raw-Mono OrdMap built ONCE at registration so the hot per-access read
-- paths (field access + record update) do an O(log N) lookup instead of an O(N)
-- `lookupAssoc` scan, and instantiate ONLY the accessed field rather than rebuilding
-- all N fields per access (issue #980 — the typecheck sibling of resolve's ownersOf
-- record quadratic).  The two views are kept in lockstep by the sole constructor
-- site (`registerRecordInfoKeyed`); on a duplicate field name the OrdMap is built
-- from the REVERSED list so the FIRST declared entry wins, matching `lookupAssoc`.
-- param tyvar ids, quantified authority ids (the head's `Authority` params
-- and the constructor's existentials), result, fields, field index
public export data RecordInfo =
  RecordInfo (List Int) (List Int) Mono (List (String, Mono)) (OrdMap Mono)

-- Kind of a data-type parameter (EFFECTS-SEMANTICS §6.1-§6.3): `Effect` (KRow)
-- and `Authority` (KAuth) only where the head declares them, otherwise `Type`
-- or an arrow over `Type` (`declKindEntriesIn`).  Drives kind-aware type-app
-- elaboration (a KRow arg becomes a TEff row, not a TApp tyvar) and
-- ctor-result-type construction.  Per-type, positional.
-- A `KAuth` slot's flag is the `*` of `Authority L*`: the slot takes only a
-- pattern of the label's domain (EFFECTS-SEMANTICS §4.1).
-- A `KArrow` parameter is itself a constructor (`f` in `data Wrap f a = W (f a)`
-- is `KArrow KType KType`); arrows nest to the right, as §6.1's `Kind -> Kind`
-- does, and elaborate an argument as a type, exactly as `KType` does.
public export data Kind = KType | KRow | KAuth EffLabel Bool | KArrow Kind Kind

-- ── per-parameter VARIANCE (#1098 / #1121) ─────────────────────
-- Variance of a data-type parameter, inferred from how it OCCURS in the
-- declaration's constructor field types, exactly as `Kind` above is inferred
-- from usage rather than written.  `PCo` = every occurrence is covariant
-- (or the parameter is phantom), `PContra` = every occurrence is
-- contravariant, `PInv` = mixed, or reached through a slot that is itself
-- invariant.  Per-type, positional, keyed the same way `dataParamKindsRef`
-- is (`tyTabKey`) — see `dataParamPolarityRef`.
--
-- the only consumer is `unifyN`'s `TApp`/`TApp` ARM, and the ONLY thing a
-- non-`PCo` verdict buys is that an effect row sitting inside that argument
-- must be EQUAL rather than merely compatible.  It is deliberately NOT a
-- general subtyping engine: Medaka has no variance annotations,
-- so this table exists to CLOSE a laundering hole, not to open a subtyping one.
-- `PPhantom` is "no occurrence yet", the bottom the variance fixpoint starts
-- from (`declEnvPolarityEntriesFix`); it never leaves the fixpoint, which
-- publishes a parameter with no occurrence as `PCo`.
public export data Polarity = PCo | PContra | PInv | PPhantom

-- ONE record for every pending dispatch-site shape.  The four historical
-- tuple/record shapes (return-position sites, arg-position stamps, operator sites)
-- collapse into `PendingEntry`; `kind` (a
-- payload-carrying `SiteKind`) records which recorder built it and carries the
-- fields unique to that shape.  The common fields are: the method/name, the route
-- ref the resolver stamps, the primary discriminating mono, and the enclosing-fn
-- name (`currentFn` at record time).  The
-- five pending lists stay SEPARATE (the drain schedule is unchanged — this is a
-- pure data-representation change): each recorder builds a `PendingEntry` with its
-- own `kind`, and each resolver reads the fields instead of destructuring a tuple.
public export data SiteKind =
  -- return-position site: the EMethodAt impl-dicts ref to fill + the method's full
  -- (un-stripped) type.  The primary mono is the result mono.
  | SKReturn (Ref (List Route)) Mono
  -- an occurrence of a spelling with two or more admitted declarations (S2-DECL
  -- (d)), whose obligation is the admitted set's (`pushAdmittedOccObl`): the
  -- EMethodAt interface-word cell, which the commit writes, then SKReturn's fields.
  | SKAdmittedReturn (Ref String) (Ref (List Route)) Mono
  -- declaration-owned ordinary return: the same immutable request is carried by
  -- the checker obligation and this stamping goal.  The PendingEntry's EvId is the
  -- request's mrrGoalEv; the EMethodAt node's aggregate EvId remains separate.
  | SKExactReturn (Ref (List Route)) MethodReturnRequest
  -- numeric-literal return site: the fixed Num predicate and the full fromInt
  -- occurrence mono.  The ENumLit's one route cell carries the selected word and
  -- its prerequisite routes together until rewriting splits them.
  | SKNumReturn ClassPredicate Mono
  -- arg-position stamp: the EMethodAt impl-dicts ref + the method's full
  -- (un-stripped) occurrence mono.  Primary mono = arg mono.  #609: the full mono is
  -- what lets resolveArgStamp recover the interface's WHOLE param vector
  -- (ifaceParamMonos) — the arg mono alone is only the receiver, and selecting on it
  -- made a multi-param dispatch order-dependent.  Mirrors SKReturn, which has
  -- carried the method's full type for the same reason since it was introduced.  The last
  -- field is the occurrence's goal variable for each typaram its type never
  -- mentions (`methodOmittedVars`), which the full mono cannot recover.
  | SKArg (Ref (List Route)) Mono (List (String, Mono))
  -- operator (EBinOp/EUnOp) site.  Primary mono = operand mono.
  -- (binop vs unop is carried by WHICH list holds it / the resolveOpSites flag, not here.)
  | SKOp
  -- arithmetic operator site whose fixed prelude Num predicate is known at the
  -- producer.  The predicate supplies the declaration identity and complete dispatch
  -- vector.
  | SKPredicateOp ClassPredicate

public export data PendingEntry =
  -- fields: name/method, route ref to stamp, primary mono, enclosing-fn name, kind,
  -- and the site's own source span.
  -- #1155 (F-3c): the 6th field is the enclosing construct's span (`mcLoc`)
  -- snapshotted at the RECORD site — during inference, while the construct is live —
  -- exactly as `implObls`' 5th element is (see `pushPendingObl`).  The resolvers run
  -- POST-HM, outside every construct, so only the snapshot can name this expression.
  -- Each resolver loop hands this span down as the walk's `sxSite` so the min⊑ selector's
  -- ambiguity reject can point at the goal it was actually posed by.
  -- The 7th field is this site's EVIDENCE ID — the value-level name of
  -- the association the 2nd field (the route cell) carries by pointer identity.
  -- Minted where the carrier is built, which is the one point at which the marked
  -- node and its cell are both in hand; the reader flip sources it from the node
  -- itself instead, leaving everything downstream of here unchanged.
  | PendingEntry String (Ref Route) Mono String SiteKind (Option Loc) ScopeId EvId

-- ── #2547 unit 2 (ARCH M1): one deferred-goal channel ─────────────────────────
-- The route-stamped site goals live on ONE list of `Obligation`, tagged by `GoalKind`;
-- each stamper receives exactly its kind's entries, newest first (the cons order is
-- preserved by filtering), so no route depends on the tagging.
--
-- `oDest` is ABSTRACT on purpose: today every goal's evidence destination is the
-- `Ref Route` cell the stampers write (`EvRoute`); #2548 drains this channel once at
-- quiescence into the same cells, and #2549 adds an evidence-id destination in its
-- place.  With the abstraction here, that drain is written once.
--
-- The dictionary-application, method-dict and record-dict channels are on it too
-- (`EvRoutes` destinations; the `let`/SCC brackets that windowed the dictionary-application list now mark
-- this channel).  Not on it: the numeric-literal channel (#991 ask 3: defaulting
-- machinery, stays bespoke) and the two obligation-CHECK channels `obls`/`implObls`
-- (`UObligation`, windowed per group).  `PendingEntry` and the three dictionary
-- carriers survive as the stampers' parameter shapes, projected back out of the bag.
public export data GoalKind =
  | GKReturnSite
  | GKArgStamp
  | GKBinopSite
  | GKUnopSite
  | GKArithSite
  | GKDictApp
  | GKMethodDict
  | GKRecDictApp

-- Where a goal's evidence lands once solved: today the `Ref Route` cell a site
-- stamper writes, or the `Ref (List Route)` cell a dictionary-application carrier
-- owns.  #2549 adds the evidence-id arm.
-- lint-disable-next-line rule-clone-type
public export data EvDest = EvRoute (Ref Route) | EvRoutes (Ref (List Route))

-- What the kind's stamper needs beyond the destination.  The three dictionary
-- carriers keep their shape (their stampers are unchanged); a site carries what
-- `PendingEntry` carried minus the cell and the enclosing fn, which are on the
-- obligation itself.
public export data GoalPayload =
  | GPSite String Mono SiteKind
  | GPArith Mono
  | GPDictApp PendingDictApp
  | GPMethodDict PendingMethodDict
  | GPRecDictApp RecDictApp

public export data Obligation = Obligation {
  oKind : GoalKind,
  oDest : EvDest,
  -- The identity this goal's solution is PUBLISHED under, alongside the
  -- cell it is written through.  Carried in from the goal's carrier rather than
  -- minted here, so the id names the site and not the moment the goal was queued.
  oEv : EvId,
  -- The tree node the goal answers for: a method occurrence, operator, literal or
  -- constrained call.  Several goals share one node (a method occurrence's dispatch and
  -- its method-level constraints), so it is not the id the solution is published under.
  oNode : EvId,
  oEncl : String,
  oLoc : Option Loc,
  oScope : ScopeId,
  oPayload : GoalPayload,
  -- What the stamper built below the destination's top level
  -- (`types/evidence_complete.mdk`'s `Inner`).  A method-cell goal shares its cell's
  -- `ecInner`, as `oDest` shares the cell's route, so a cell several goals write ORs
  -- their notes.
  oInner : Ref Inner,
}

-- ── A-3.1 (#1112): the whole-graph declaration ENVELOPE ──────────────────────
-- Stage A-3's `K` is ONE declaration analysis over the whole loaded module graph,
-- assembled once in the driver preamble instead of marshalled per module
-- (`compiler/TYPECHECK-TARGET-ARCHITECTURE.md` §2 K).  This unit lands the
-- ENVELOPE ONLY — the ordinal-tagged carrier, its whole-graph builder, and the one
-- ordinal filter.  It carries NO `CE`, `IE` or `DataEnv` contents: those are
-- A-3.2 / A-3.3 / A-3.4, which add fields to `DeclEnvs` and populate them inside
-- `buildDeclEnvs`.  Nothing here retires a `universe*`/`obUniv*` marshalling cell,
-- and nothing here re-keys one.
--
-- why an ordinal.  §2 K's whole-graph environments are language-VISIBLE: an impl
-- declared in a topo-LATER module becomes usable by an earlier one (an
-- orphan-instance-style acceptance widening, which §5 R2 owns).  The #1112
-- decomposition (2026-08-08) therefore stages that: every entry carries the
-- ordinal of the module that declared it, and every read filters
-- `entryOrd <= currentOrd`: the prior-modules-plus-me universe.  The one predicate
-- has readers on structurally different subjects — the alias table, the ctor overlay
-- pool, the field-owner multimap, the data param-kind table and `CE` — and instance
-- candidacy is not among them: it is the env's scope (`ieScope`, the import
-- closure).  Route every ordinal test through the predicate matching its SUBJECT,
-- and never open-code `<=` at a read site.
--
-- what is live today, and what is not — this unit's bar is BYTE-IDENTICAL, so
-- it may not move a judgment.  LIVE: `buildDeclEnvs` runs at the ONE Module-mode
-- driver entry, `graphPreamble` (under `driveGraphK`, with `checkModules` reading
-- three of its components), and `deAllDecls` supplies the whole-graph decl list
-- that entry previously concatenated inline, so a mis-built envelope is LOUD
-- (effect-domain population would miss a module's `effect` decls) rather than
-- silent.  The filter is live through the read-side readers (`declEnvRowVisible`,
-- `ceLookupAt`), never through a pre-filtered row list, so no whole-row
-- accessor exists.
--
-- ORDINALS.  The prelude is 0; then each module of the loader's dependency-first
-- list, in that order.
--
-- A-3.2+ will add fields to `DeclEnvs`, so read this before you do.  The one
-- interior comment on each record below is LOAD-BEARING against #829 (REOPENED),
-- and MEASURED on this binary rather than relayed: `medaka fmt --write` renders a
-- multi-line record with NO interior comment as `data X =` / `| X { … }`, and that
-- two-line header is exactly #829's trigger shape — adding one interior comment to
-- a record already in it moved that comment onto the NEXT field (probed on a
-- 5-field synthetic record: the comment written beside field 3 came back beside
-- field 4), and `fmt --check` then reports the damage as clean.  A record that
-- already carries an interior
-- comment formats to the one-line `data X = X {` header instead, which is the safe
-- shape.  Keep at least one interior comment here; do not "tidy" them away.
public export data DeclEnvModule = DeclEnvModule {
  demOrd : Int,  -- 0 = the prelude; then the loader's dependency-first order
  demId : String,
  demDecls : List Decl,
  demPubDecls : List Decl,  -- A-3.2b (#1512): `publicDataDecls demDecls`, MEMOIZED — see `declEnvRowVisible`
  demKindEntries : List (TabKey, List Kind),  -- A-3.2b slice 2 (#1512): the KIND-public projection's entries, MEMOIZED — see `declEnvRowKindEntries`
  demSiblingOrd : Option Int,  -- the ordinal of this row's test sibling, which sees every decl of it
}

public export data DeclEnvs = DeclEnvs {
  deModules : List DeclEnvModule,  -- ordinal order, prelude first
  deOrdIndex : OrdMap Int,
  deDefiners : OrdMap (List (String, (String, String))),  -- RUN-XMOD-066: `graphPubDefiners`' answer, per module id — see `declEnvDefinerIndex`
  deAmbigValues : OrdMap (List (String, List String)),  -- #1675: value names a module exports under ≥2 DISTINCT definitions, with those definers — see `ambiguousExportRows`
  deAllDecls : List Decl,
  deData : DataEnv,  -- A-3.2a (#1112) built it; A-3.2b residual 1 (#1512) made it LIVE — `aliasUniverseAt` reads `deAliases`
  deImpls : ImplEnv,
  deIfaces : ClassEnv,  -- A-3.3 (#1519) built it; A-3.5c (#1557) made it LIVE — three readers, see the `CE` block
  deMethods : MethodEnv,  -- #2563: the method namespace by declaration identity, read at the reader's ordinal — see `MethodEnv`
  deKindsBefore : OrdMap (List (TabKey, List Kind)),
  deNameIndexBefore : OrdMap (OrdMap (List (TabKey, List Kind))),  -- #2158: `deKindsBefore`'s BARE-NAME twin, the SAME rows bucketed by `tabKeyName` (`tabNameIndex`) — see `declEnvSeedChain`
  dePolaritiesBefore : OrdMap PolarityTable,  -- #1119 D-2: `deKindsBefore`'s VARIANCE twin — see `declEnvPolarityChain`
  deAtomsBefore : OrdMap (OrdMap (List (TabKey, List (Option (List Atom))))),  -- #2110 S2-1: `deKindsBefore`'s ATOM-GUARANTEE twin, bucketed by `tabKeyName` as `deNameIndexBefore` is — see `declEnvRowAtomsChain`
  deOwnersBefore : OrdMap (OrdMap (List String)),
  deOwnerModules : OrdMap (List String),  -- #1597: field-owner KEY → the module ids that declare it — see `declEnvOwnerModules`
  deReach : OrdMap (OrdMap Unit),  -- #1597: module id → its transitive `DUse` closure (itself + the prelude included) — see `declEnvReachIndex`
  deScopes : OrdMap ImplScope,  -- module id → the instance scope `deReach`'s row for it gives — see `ieScopedFor`
  deAliasesBefore : OrdMap AliasTable,  -- module id → the aliases of every module before it — see `aliasSeedChain`
  deAliasesByName : OrdMap (List (TabKey, AliasDecl)),  -- `deData.deAliases` by bare name (`tabNameIndex`)
  deAliasesAcyclic : Bool,  -- no alias of the graph lies on a cycle, so no module's table holds one; False also where nothing decided it
  deOverlayIdx : OrdMap (List OverlayHit),  -- a type or constructor name → the pool decls declaring it, in pool order — see `declEnvOverlayIndex`
}

-- One pool decl a type or constructor name reaches: its row, whether the row
-- publishes it (`publicDataDecl`), and the decl itself with any `DAttrib` removed.
public export data OverlayHit = OverlayHit {
  ohRow : DeclEnvModule,
  ohPublic : Bool,  -- the decl is in the row's `demPubDecls`
  ohDecl : Decl,
}

-- ── the envelope fold's state ────────────────────────────────────────────────
-- One accumulator per table.  The point of the record is that the fold can be
-- RESUMED: the prelude row is the same rows on every analyze of the same prelude,
-- so a driver that has a prelude key folds it once per process
-- (`preludePreambleFor`) and resumes here with the user modules.
--
-- what may be a field here: a table whose prelude contribution is a pure function
-- of coreDecls -- of the DECLS, and of nothing else a process carries.  Two
-- disqualifications, and the second is the one that is easy to miss:
--   * it may not hold a `Decl`.  `Decl` carries mutable `Ref`s, and the tree is
--     re-stamped (`stampGraphTyOrigins`) into FRESH decls on every analyze, so a
--     shared decl would be a live cell from an older tree.  `DeclEnvs`' two
--     decl-carrying fields (`deModules`, `deAllDecls`) are rebuilt from the
--     caller's decls every call and are NOT in this record.
--   * it may not READ process-global state.  A read is as disqualifying as a
--     `Ref` field: the value is then a function of WHEN it was first derived, and
--     a resumed prefix pins that first reading for the life of the process.  This
--     is why the ATOM-GUARANTEE seed is not here -- `declEnvRowAtomEntries`
--     bottoms out in `dtopFor`, which reads `GraphCtx.effectDomains`, a table
--     the graph's own `effect` decls fill.  `buildDeclEnvs` derives it over
--     every row on every call, the way `deReach` is derived.
public export data DeclEnvAcc = DeclEnvAcc {
  daOrdIndex : OrdMap Int,
  daDefiners : OrdMap (List (String, (String, String))),
  daAmbig : OrdMap (List (String, List String)),
  daData : DataEnv,
  daImpls : ImplAcc,
  daIfaces : ClassEnv,
  daMethods : MethodEnv,
  daSeeds : DeclEnvSeedAcc,
  daPolarity : (PolarityTable, OrdMap PolarityTable),
  daOwnerModules : OrdMap (List String),
}

-- `dataParamKindsRef`'s cross-module seed.  `deModules` is ASCENDING, and each
-- row's entries go on the LEFT of the accumulator, so the highest visible ordinal
-- ends up FIRST — which is what `recordParamKinds`' prepend / `lookupTab`'s
-- first-match ordering means (the reader's own registrations are then prepended
-- ON TOP of this by `registerAllData … prog0`, so the live list still reads
-- [prog0, overlay, universe]).
--
-- that ordering is currently unobservable, and is reproduced anyway.  Since
-- A-2.3 a `TabKey` is identity-bearing and `tabKeyEq` never equates `TkIdent` with
-- `TkBare`, so two modules' same-named types cannot share a key: the only
-- duplicate key is ONE declaration seen twice, whose two values are equal because
-- the kind inference is pure over the same inputs.  It goes live the moment a BARE
-- key can enter the same list — the flat-path population, drained by #1115 (E-1) —
-- at which point first-match means "last registered wins" again and the
-- #1069/#1070/#1090 family returns.  It costs a fold direction.  (INFERRED, argued
-- from the keying and the purity, not from a differential run.)
-- The chain itself, walked ONCE over the ordinal-ascending rows.  Before folding
-- row [m] in, both accumulators hold exactly "every row strictly earlier than
-- [m]", which IS [m]'s own seed — so it is stamped under [m]'s module id here and
-- read back by one `omLookup` per module.
--
-- the projection is read at `m.demOrd + 1`, the ordinal of the next reader, and
-- that is not a trick: `declEnvVisibleTo`'s publicity conjunct is CONSTANT over
-- every `cur > m.demOrd` (all of them take the non-own arm), so one evaluation at
-- the smallest such reader is the projection every later reader sees.  Doing it
-- this way keeps the projection defined in exactly one place —
-- `declEnvRowKindEntries` / `declEnvRowVisible` — instead of open-coding
-- `m.demKindEntries` / `m.demPubDecls` here, which is drift a later re-scoping of
-- the name axis would then have to find twice.
--
-- The field-owner population is `declEnvRowVisible` walked through the SAME
-- `Variant`/`ConNamed` filter `registerVariants` → `registerNamedFieldVariants` →
-- `registerRecordInfoKeyed` applies, so the owner string is the same `Variant`
-- constructor name off the same `Decl` node.  `DNewtype` contributes nothing (its
-- payload is always a synthesised `ConPos`), which is why there is no arm for it,
-- and `DAttrib` unwraps and recurses, mirroring `registerData` (#1228/#1586 — see
-- the note on `declEnvKindEntries`, including which reader actually reaches it).
-- ── #2158: The bare-name accumulator, a third one in *THIS* FOLD ─────────
-- nacc/nm is kacc/km's membership-set shadow: the `tabKeyName` of every
-- key kacc holds, as an `OrdMap Unit`, stamped under the same module id at the
-- same point in the walk.  `noImplHintFor` asks a bare-name MEMBERSHIP question
-- of `dataParamKindsRef` and nothing else does, so answering it needs a set, not
-- the list.
--
-- it is folded in here rather than given its own walk, and the difference is
-- measured, not stylistic.  #2158 first shipped as a per-module REBUILD in
-- `declEnvSeedDataUniverse` (`omFromNames (map … dataParamKindsRef.value)`), and
-- that list is `deKindsBefore[mid]`, whose length grows with the module ordinal —
-- an O(M² log M) term paid unconditionally on every compile.  stage_ir_scaling's
-- `modules:typecheck` row went 2.219 → 2.500 (ceiling 2.45) on that one line.  The
-- accumulator below pays O(entries log entries) for the WHOLE graph instead, and
-- the read is one `omLookup`.
--
-- NOT `declEnvPolarityChain`'s SEPARATE-WALK SHAPE, and that is the
-- discriminator to check before adding a fourth: the polarity chain needs its own
-- walk because `declEnvRowPolarityEntries` READS pacc while building it.  This
-- accumulator is WRITE-ONLY — insert and forget, exactly like oacc — so it
-- composes into the existing fold with no new read edge.  It also shares kents
-- with the kind half rather than re-deriving the projection, which is what keeps
-- the two provably the same rows: the name set is kacc's key set by
-- construction, not by a parallel definition that could drift.
-- The chain's state: the three write-only accumulators (`ds*Acc` -- "everything
-- strictly before the next row") and the three per-module seed tables stamped from
-- them.  A record rather than six positional arguments so the fold is resumable
-- from a prefix -- see `DeclEnvAcc`.
public export data DeclEnvSeedAcc = DeclEnvSeedAcc {
  dsKAcc : List (TabKey, List Kind),
  dsOAcc : OrdMap (List String),
  dsNAcc : OrdMap (List (TabKey, List Kind)),
  dsKinds : OrdMap (List (TabKey, List Kind)),
  dsOwners : OrdMap (OrdMap (List String)),
  dsNames : OrdMap (OrdMap (List (TabKey, List Kind))),
}

public export data DataTypeDecl = DataTypeDecl {
  dtKey : TabKey,
  dtName : String,  -- identity key, `tyTabKey dtOrigin dtName` — same family as `universeDataParamKinds`
  dtOrigin : TyConOrigin,
  dtParams : List String,
  dtVariants : List Variant,
}

-- One alias of the graph with the ordinal of the module declaring it, the input of
-- `declEnvVisibleAt` (`aliasUniverseAt`).
public export data AliasDecl = AliasDecl {
  adKey : TabKey,
  adName : String,  -- identity key, `tyTabKey o adName` — same family as the retired `universeAliasTable`
  adParams : List String,
  adRhs : Ty,
  adOrd : Int,
}

-- `deFieldOwnerIdents` is the identity-keyed field-owner table: the bare-String-keyed
-- owner table (`deOwnersBefore`) has no identity companion today
-- (unlike the constructor and record tables).  Mirrors `deCtorIdents`/`deRecordIdents`'s shape: field
-- name -> every (owning ctor Ident, owning ctor name) that declares it, in
-- declaration order.
--
-- The bare owner table's `addFieldOwners` is ALREADY a multimap, so two
-- DIFFERENT ctor names sharing a field are NOT the case this table adds
-- anything for — the bare table shows both rows already.  What only THIS
-- table can state is the case where the owning ctor name repeats: two
-- records both named "Pt" (in different modules) sharing a field "x" append
-- the SAME bare string "Pt" twice to the bare table's owner list, which a
-- reader cannot tell apart from one declaration counted twice.
-- `deFieldOwnerIdents` keeps the two as distinct `Ident`s (different
-- `TyConOrigin`) — see the doctests below.
public export data DataEnv = DataEnv {
  deTypes : List (TabKey, DataTypeDecl),
  deCtorIdents : OrdMap (List (Ident, String, Variant)),
  deRecordIdents : OrdMap (List (Ident, String, List Field)),
  deFieldOwnerIdents : OrdMap (List (Ident, String)),
  deAliases : List (TabKey, AliasDecl),  -- A-3.2b residual (#1512): LIVE — the sole cross-module alias source, read by `aliasUniverseAt` and `aliasSeedChain`
}

-- The aliases a module's types are read through, each with its parameters and
-- right-hand side.  [atRows] are in table order and [atByName] holds the same rows by
-- bare name (`tabNameIndex`), so a lookup at a type constructor does not walk them all.
-- [atRowLed] says whether some right-hand side is written with a leading row.  Built by
-- `aliasTable`.
public export data AliasTable = AliasTable {
  atRows : List (TabKey, (List String, Ty)),
  atByName : OrdMap (List (TabKey, (List String, Ty))),
  atRowLed : Bool,
}

-- The INSTANCE IDENTITY this tree does not otherwise have.  `cohClassify`'s ledger
-- records the gap verbatim — a per-prefix key numbering restarts at 0 per
-- module, so two distinct impls in different modules share an index.  Minted in
-- exactly ONE place (`implRowsOf`, from the declaring module's id + ordinal + a
-- sequence number within the whole-graph build), so two impls can never share one.
-- Read by no judgment in this unit: it is A-3.7's (coherence) and B-2's (`InstId`)
-- declared input, and it is a deliverable, not a behaviour change.
-- Positional, not a named record, and the reason is a measured emitter trap —
-- see `ImplRow` below, which carries the full derivation.  Fields, in order:
-- the declaring module's loader id (the SCOPE), its ordinal, and the sequence
-- number within the whole-graph build.
--
-- unique within one compile — AND **not stable across compiles**.  State both
-- halves or the next author will read the first as the second, because this thing
-- is advertised as "the instance identity this tree does not otherwise have" and
-- is named as B-2's `InstId` input.
--   * `seq` is a WHOLE-GRAPH running counter, so adding one `impl` to ANY earlier
--     module renumbers every later impl in the program.
--   * `ord` is the loader's dependency-first position, so reordering imports moves
--     both components.
-- Uniqueness within a compile is all that is claimed, and it is all A-3.7's
-- coherence needs (it compares two rows of ONE graph).  B-2 is a different
-- matter: it owns the emit-side WORD namespace, where an ordinal-derived serial is
-- a poor name source — a symbol named from `seq` changes when an unrelated earlier
-- module gains an impl, which is a reproducible-build and incremental-rebuild
-- hazard, not a correctness one.  If B-2 wants a NAME, derive it from
-- `(module id, interface identity, head)` — content, not position — and use
-- `InstRef` only as the within-compile discriminator it is.
public export data InstRef = InstRef String Int Int

-- One impl, with what §2 K specifies — full head, context, method table — plus its
-- identity and the scope its visibility is filtered on.
-- Positional, not a named record — and this is a measured emitter constraint,
-- not a style choice.  §9.4 spells the row with named fields; this is the one place
-- that spelling cannot be honoured, so the reason is written here rather than left
-- for the next reader to rediscover.
--
-- The LLVM emitter resolves a record field label to a positional index from a table
-- it builds by scanning the lowered program for construction sites —
-- that scan collects `(name, labels)` from `CRecord` nodes only, never from
-- the `DData` declaration (`compiler/backend/llvm_emit.mdk`'s record-label table
-- and its field-index lookup).  So a record whose
-- CONSTRUCTION is dead-code-eliminated from an entry's closure while a FIELD ACCESS
-- on it survives panics: `llvm: CFieldAccess: unknown field '<label>'`.
--
-- MEASURED on this branch, with the named-record spelling:
--   ./medaka build compiler/entries/wasm_emit_typed_main.mdk   -> exit 1,
--   runtime error [E-PANIC]: llvm: CFieldAccess: unknown field 'ieOrd'
-- reproduced in CI on the wasm job, which cascaded `gates (backend)` into a
-- phantom-skipped `diff_compiler_tmc_parity`. That entry's closure reaches
-- `checkBodyImpl`, which mentions `ImplRow`'s fields, so it contains the field
-- ACCESS — but it never reaches `buildDeclEnvs`, hence never
-- `implRowsOf`, the only `ImplRow` construction site.  A positional constructor is
-- destructured by pattern match and consults no label table, so it cannot hit this.
--
-- `ImplEnv` below KEEPS its named fields, and that is not an inconsistency: its
-- construction site `emptyImplEnv` is reachable from `emptyDeclEnvs` ←
-- `initialGraphCtx`, which the `interners` initializer builds — which is why the panic
-- named an `ImplEnv` field and not an `ImplRow` one.  A later editor who makes `emptyImplEnv`
-- unreachable re-arms the same trap on `ImplEnv`.
--
-- Fields, in order: the declaring module's ordinal (A-3.1's `demOrd` — the scope);
-- the instance identity; the interface identity; the full head, in alias normal
-- form (`stampGraphDecls` rewrote the `DImpl` before any row was built, so no
-- reader of it expands an alias); the context; and the explicit/synthesized impl
-- method table.  The table is not a selection key;
-- after exact row selection it also supplies the method route-word collision set.
-- The last field is what wrote the impl: coherence runs over rows with no construct
-- around it, so a conflict is located at the interface name a written impl holds.
public export data ImplRow =
  ImplRow Int InstRef IfaceRef (List Ty) (List Require) (List String) ImplSource

-- The registry.  `ieRows` is the POPULATION in build order (ordinal order across
-- modules, `implDeclsWithReqs` order within one); the rest are INDEXES over it.
-- `ieConcrete`/`ieHeadless` are the obligation channel's own two,
-- with the SAME keys, minted through the SAME `oblIfaceKeys`/`dispHeadTab` calls
-- (see `ieFileRow`), so `IE` mints no parallel keying scheme; `ieByHead` is
-- `KeyBuckets`' partition, minted through the SAME `headBucketKey` (see
-- `ieFileRowByHead`).  Derive the set rather than trusting a count here — this
-- sentence said "the three buckets" while there were four, which is how
-- a "five stampers" comment elsewhere came to be wrong about seven.
public export data ImplEnv = ImplEnv {
  ieRows : List ImplRow,  -- whole-graph, build order
  -- the rows of `ieRows` with a `requires`, in the same order
  ieRequiring : List ImplRow,
  -- the rows of `ieRows` each module declares, by its ordinal, in the same order
  ieOwned : Map Int (List ImplRow),
  ieConcrete : MultiRegistry ImplRow,
  ieHeadless : MultiRegistry ImplRow,
  ieByHead : MultiRegistry ImplRow,
  -- the rows of `ieByHead` with a `requires`, in the same order
  ieRequiringByHead : MultiRegistry ImplRow,
  -- Whose reads these are.  The rows and indexes above are built once for the whole
  -- graph and shared; a module's env differs from it in this field alone, so
  -- seating a module costs one record copy and no index is rebuilt per module
  -- (a per-module rebuild is O(modules x impls), which
  -- `diff_compiler_perf_scaling.sh`'s modules shape grades).
  ieScope : ImplScope,
  -- whether some head holds an alias applied to the wrong number of arguments
  -- (`openMalformedHead`)
  ieMalformedHeads : Bool,
  -- The impls that give their interface another number of types than it has parameters,
  -- in no order.  No goal can match one, and each is refused where it is written, so
  -- `ieRows` and the indexes hold none of them.
  ieWrongCount : List ImplRow,
}

-- The impls a reader may see (DICT-SEMANTICS §8 I5).  `ScopeAll` is the whole
-- graph: the envelope's own env and the flat probes.  `ScopeReach s` admits a row
-- iff its module ordinal is in `s`, the ordinals of the reading module, the prelude
-- and the reader's transitive imports.
-- Not an `Option`: `ScopeAll` admits every row, where an absent set would admit none.
-- lint-disable-next-line rule-clone-type
public export data ImplScope = ScopeAll | ScopeReach (Map Int Unit)

-- Fold the envelope's modules, in ordinal order, into one whole-graph registry.
-- The sequence number runs across the WHOLE build (not per module), which is what
-- makes `InstRef` unique without relying on `(mid, ord)` being injective.
-- The impl fold's whole state: the registry and the build-wide sequence number.
-- One record so the fold can be RESUMED from a prefix rather than restarted -- see
-- `DeclEnvAcc`.
public export data ImplAcc = ImplAcc { iaEnv : ImplEnv, iaSeq : Int }

-- ═══ THE `CE` REGISTRY ═══════════════════════════
-- §2 K: *"CE (class environment): interfaces with declared parameter kinds …,
-- method schemes, superclass predicates …"*  Built once, whole-graph, inside
-- `buildDeclEnvs`; every read filters through `declEnvVisibleAt`.  `CE` is
-- interface IDENTITY, not instance candidacy, so every `CE` read keeps its
-- ordinal filter.
--
-- syntactic, not elaborated — the Step 0 ruling this unit inherits rather
-- than re-derives: *"CE's declaration environments hold the DECLARATION as
-- declared, not as elaborated.  CE stores raw Ty/Variant/Field keyed by
-- identity.  Elaboration to Scheme/Mono/RecordInfo stays where it is today."*
-- Every CE-side table stores raw `Ty`, never an elaborated `Scheme`/`Mono`/`RecordInfo`; derive
-- the live set from `CrossRun` rather than from a list here.  `ceMethodTyAt` (in `compiler/types/typecheck.mdk`) returns raw `Ty`
-- and every use site elaborates on demand via `fromAstTypeE`.  This
-- construction mirrors that exactly, and hits the identical wall A-3.2a's
-- `DataEnv` construction hit: elaborating a method signature would call
-- `fromAstTypeE`/`registerRecordInfoKeyed`-shaped machinery, which MUTATES
-- `ModuleCtx` refs and EMITS diagnostics through a `ModuleCtx`-scoped dedupe —
-- machinery that does not exist yet in the driver PREAMBLE (`tyvarCounter` is a
-- `GraphRun` field, not a global).
-- So this index is deliberately SYNTACTIC: raw `Ty`/
-- `Super`/`Kind` values, keyed by identity, no elaboration performed — see the
-- "why not just call registerAllData/…" block above `DataEnv` for the full
-- derivation, which applies here unchanged.
--
-- EXCLUDES `universeMethodDispatchIdxByIdRef`, lifted bare and unchanged and NEVER
-- keyed here.  The method-name membership the shadow builders take is not built
-- here either: it is `methodCandsAt`, a read of `deMethods` at the
-- reader's ordinal, and the nameable-interface filter (`nameableIfaceMethodSet`) applies
-- at the read, so a copy here would be a second, differently-shaped answer to a
-- question that already has one live decision point.  `universeMethodDispatchIdxByIdRef`
-- is #1351's (OPEN S0), and `TYPECHECK-TARGET-ARCHITECTURE.md` §9 independently routes
-- it to `IE` channels, not `CE`.
--
-- `ceRowParamKinds` has a production reader (`ceSlotKindsAt` ← `checkGradedImplTys`), so
-- `declEnvsRef.deIfaces` is the one source of interface parameter kinds and no cross-run
-- cell or `ModuleCtx` ref copies it.  `loadDataUniverse` marshals the tables that remain:
-- do not write their count here, derive the survivors from its body, whose own header
-- states the same rule.
--
-- zero readers no longer holds, and that is the whole point of A-3.5c under
-- RULING 1 (*"A-3a is complete when `CE` and `DataEnv` each have at least one
-- PRODUCTION reader AND the corresponding `universe*` rows are retired"*).  #1519
-- landed this block construction-only and therefore INERT; the three readers are now
-- `ceSlotKindsAt` (graded impl-head kinds), `ceRowsOwnedBy` (phantom methods) and
-- `ceRowsVisibleAt` + `ceLookupAt` (W1 acyclicity, following superinterface edges by
-- identity).  What follows was written when nothing read `deIfaces`; the caveat it
-- states is now historical, kept because the doctests it justifies are still the
-- sharpest evidence this block has:
--
-- AT LANDING, `deIfaces` had ZERO READERS (construction only, per #1519's
-- bar), so "Byte-identical" was WEAK evidence at the time, exactly as
-- A-3.2a's own header says of `deData`: an unread field means the
-- construction could have been wrong without moving any judgment.  The
-- load-bearing checks were the doctests below, which exercise the fold's
-- output directly against a discriminating two-module same-spelled-interface
-- corpus (mirroring `IE`'s `ieProbeEnv`), not the differential gates.
--
-- THE `DL` MEASUREMENT §9.5 OWES — DISCHARGED, not cited-and-skipped.  A-3.4's
-- own block above says A-3.2/A-3.3 "must measure their own projections; they
-- may not cite 'DL is discharged'".  This unit's projection over `demDecls` is
-- prePass-INVARIANT, so there is nothing for the schedule's mark of the tail
-- declarations (`markTailDecls`) to disagree with: `prePassDeclScoped`'s
-- `DInterface` arm rewrites only `methods`, via `prePassIfaceMethodScoped`,
-- which itself rewrites only a method's `MethodDefault` BODY (the `Some (…, e)`
-- arm's `e`) — never `n`/`ty`, and the `None` (no default) arm is untouched
-- outright.  `ceMethodOf`'s `(IfaceMethod n ty _)` pattern discards exactly
-- that third position.  `name`/`typarams`/`supers`/`ifaceOrigin` are untouched
-- by the same arm (only `methods` is record-updated).  So CE's projection over
-- the raw `demDecls` and over the prePass-rewritten module lists
-- agree by construction — the rewrite touches nothing CE reads.
--
-- positional, not a named record — the SAME measured emitter constraint
-- `ImplRow` documents above, not a style echo of it.  `CeRow`'s construction
-- site (`buildDeclEnvs` → `buildClassEnv`) is reachable from every driver
-- entry exactly as `implRowsOf`'s is, while a named-record spelling's field
-- ACCESS can still be linked into an entry whose construction was DCE'd (the
-- `wasm_emit_typed_main.mdk` panic `ImplRow`'s comment reproduces).  A
-- positional constructor is destructured by pattern match and consults no
-- label table, so it cannot hit this.  `ClassEnv` below KEEPS named fields,
-- for the identical reason `ImplEnv` does: its construction site
-- (`emptyClassEnv`) is reachable from `emptyDeclEnvs` ← `initialGraphCtx`,
-- which the `interners` initializer builds.
--
-- Fields, in order: this interface's identity key (`ifaceTabKey` lifted
-- through `regKeyOfTab`, the same mint `oblIfaceKeys` uses);
-- the declaring module's ordinal (A-3.1's `demOrd`, the scope); the interface
-- reference (spelling + identity); its declared type parameters, by name and
-- position; its methods as `(name, raw Ty, graded scope)` triples — the scope
-- is `declGradedScope typarams methods`, computed ONCE per interface exactly
-- as `methodRowsInto` already does, not re-derived
-- per method; its raw `Super` list, unelaborated; its per-typaram kind
-- signature, POSITIONAL with its declared type parameters — each parameter's resolved slot
-- kinds (`ifaceParamKindsDecl`); and, its REQUIRED-method
-- names — `requiredMethodNames methods`, the SAME pure computation the retired
-- required-names writer stored under the
-- SAME `regKeyOfTab (ifaceTabKey ifaceOrigin name)` key, so relocating
-- impl-completeness onto this row is a population/lifetime move on the Module
-- arm and not a re-key (the historical single-program arm was on a
-- bare first-match scan).
--
-- The last field is the declaration's `ifaceNameLoc`: a whole-program check over
-- the rows (an interface cycle, a phantom method) has no construct around it, so
-- it is located at the interface's name.
--
-- The SCOPE component of each `ceMethods` triple is `declGradedScope typarams
-- methods`, shared across every method of one interface. `ceMethodTyAt` consumes it
-- beside the raw Ty when checking an impl body; separating those lookups would let
-- same-named interfaces disagree on which graded scope elaborates the method.
public export data CeRow =
  CeRow RegKey Int IfaceRef (List String) (List (String, Ty, List (String, List Kind))) (List Super) (List (List Kind)) (List String) (Option Loc)

-- The registry.  `ceRows` is the population in build order (ordinal order
-- across modules, declaration order within one); `ceByKey` is the single
-- identity-keyed index — CE's read shape is "what does interface I mean
-- here", a single-row lookup, not IE's "every impl matching a goal"
-- candidate-set collection, so ONE `Registry` (not a `MultiRegistry`)
-- suffices: an interface identity resolves to exactly one declaration.
public export data ClassEnv = ClassEnv {
  ceRows : List CeRow,
  ceByKey : Registry CeRow,
  ceAcyclic : Bool,  -- no interface of `ceRows` lies on a superinterface cycle; False also where nothing decided it
}

-- ── #2563: the METHOD namespace, keyed by declaration identity (stage K) ──────
-- Which interface declaration does the method spelling `n` mean in module M?  One
-- table answers it for every driver: `deMethods`, folded with the rest of
-- `DeclEnvs` from the stamped graph (so every driver builds the same one), and
-- read at M's ordinal through `declEnvVisibleAt`.
--
-- The answer is per (module, spelling) and is computed on first read and memoized in
-- `ModuleCtx` (`methodScopeHere`).  Never rebuild a per-module projection of the whole
-- table: that is O(modules × methods), the shape `compiler/AGENTS.md` keeps finding.
--
-- The payload every reader consumes: the declaring interface, its typarams, the
-- method's declared `Ty`, and the interface's graded scope (#822 — stored with the
-- `Ty` it elaborates so the two are never resolved apart).
export type MethodEntry = (IfaceRef, List String, Ty, List (String, List Kind))

-- A polarity table with its name index: the rows, newest first, and the same
-- rows bucketed by bare type name in that order.  The index of a table that
-- extends another shares the older table's buckets, so a chain of tables costs
-- its new rows and not a rebuild per table.
export type PolarityTable = (List (TabKey, List Polarity), OrdMap (List (TabKey, List Polarity)))

public export data MethodRow = MethodRow {
  mrIdent : Ident,  -- `mkIdent NsMethod ifaceOrigin mname`: the declaration itself
  mrOrd : Int,  -- the declaring module's ordinal (prelude = 0)
  mrIface : RegKey,  -- the declaring interface's `CE` key
  mrEntry : MethodEntry,
}

-- `meExports` / `meIfaceExports` are module id → what that module's row CARRIES,
-- folded dependency-first so an `export import` chain of any depth resolves.  Neither
-- holds a private interface (see `declMethodIdentsOf`), and
-- the prelude is keyed under `"core"`.  `meIfaceExports` keeps each row's method LIST
-- rather than a `CE` key because `selectIfaceRows` narrows a row to the methods a
-- member list names (S1-NS, per method), which a key cannot express; `meIfaceKeys`
-- says which declaration each interface name of the module's surface is.
-- `meSubjectExports` / `meSubjectIfaceExports` hold, for each test subject, its row
-- under `frontend.visibility.FullView`: the exported row, its private interfaces and
-- what its written plain imports carry.  Only its sibling reads them
-- (`importerMethodRows`, `importerIfaceIndex`).
public export data MethodEnv = MethodEnv {
  meByName : OrdMap (List MethodRow),  -- spelling → its declarations, in ordinal order
  meExports : OrdMap (List (String, Ident)),
  meIfaceExports : OrdMap (List (String, List String)),
  meIfaceKeys : OrdMap (List (String, RegKey)),
  meCoreIfaceSet : OrdMap Unit,  -- every method name in the `"core"` row of `meIfaceExports`
  meSubjectExports : OrdMap (List (String, Ident)),
  meSubjectIfaceExports : OrdMap (List (String, List String)),
}

-- What one spelling means in one module:
--   * `MsAbsent` — no visible declaration;
--   * `MsOne r`  — the scope decides `r` (or only `r` is visible);
--   * `MsMany ifs` — two or more declarations are admitted (`ifs`, sorted, the set
--     S2-DECL (d) decides by cardinality) and none is the answer, so every
--     single-winner reader sees no declaration.
public export data MethodScope =
  | MsAbsent
  | MsOne MethodRow
  | MsMany (List IfaceRef)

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

-- What a driver hands a drive as its first argument: the stdlib ownership of the
-- loader's module list, the trace sink (`None`: every trace off), the selected
-- target profile's `IO` grants and name (`""` for none), carried as data so this
-- module need not import `types.target_profile`.  [diPreludeKey] is the desugar-cache
-- generation pair of the two prelude trees the drive is handed, when its driver
-- knows it: the tree arm continues from the prelude's shipped trees only under it.
-- [diSibling] holds one pair per module the driver's loader classified as its
-- subject's test sibling: that importer sees the subject's full view
-- (`frontend.visibility.viewOf`).  [diRejected] names the modules resolve rejected
-- (`frontend.resolve.resolvedRejectedModules`); a drive entry that holds the
-- program fills it, every other record leaves it empty.  [diScopeAnswers] is what
-- each module's resolve scope answers (`frontend.resolve.resolvedScopes`), filled
-- with [diRejected]; a drive's mark sets refuse a record without it.
public export data DriveInputs = DriveInputs {
  diExecutedMainDriver : Option EntryKey,
  diManifestRequests : List ManifestSelector,
  diStdlibOwned : OrdMap Unit,
  -- The modules of the drive that are increments of one module, as the inputs
  -- of a REPL session are: each holds what any of them declares as its own.
  diIncrements : OrdMap Unit,
  diFlatEntryIsStdlib : Bool,
  diTrace : Option TraceSink,
  diIoJoinGrants : List (String, EffParamTy),
  diProfileName : String,
  diPreludeKey : Option (Int, Int),
  diSibling : List SiblingPair,
  diRejected : List String,
  diScopeAnswers : Option ScopeAnswers,
}

-- What the program's module scopes answer, by module id: a bare name's class at
-- rungs 2 to 5, an alias key's binding, and the declaration a spelling names,
-- typed as `MarkSets` holds them, since this module cannot name
-- `frontend.name_scope.NameScope`.  [saNamespace] is the declaration a spelling
-- names in one namespace, which resolve's origin stamp writes, a constructor or
-- record head at `NsCtor`; [saPrelude] is
-- the same answer from the prelude rung alone over the prelude a drive checks
-- the program after, for the runtime catalog, which no module's scope holds.
-- [saSpellings] are the spellings a module's scope binds in a namespace other than the
-- values'.  [saRuntime] is the runtime catalog the prelude rung answers its externs from.
public export data ScopeAnswers = ScopeAnswers {
  saScopeClass : String -> String -> ScopeClass,
  saAliasKey : String -> String -> AliasKeyBinding,
  saReference : String -> String -> Option NameRef,
  saNamespace : String -> Ns -> String -> Option NameRef,
  saSpellings : String -> Ns -> List String,
  saPrelude : List Decl -> PreludeAnswer,
  saRuntime : List Decl,
}

-- What the prelude rung binds a spelling to in a namespace.  The same alias as
-- `frontend.resolve.ScopeAnswer`: `frontend` may not import `types`, so each side
-- declares its own.
export type PreludeAnswer = Ns -> String -> Option NameRef

-- The drive's scope answers, or the gap that left a drive without them: a
-- function of its own so a test can read the text, since a `test` cannot catch
-- the panic `driveScopeAnswers` raises on the gap.
export
scopeAnswersIn : Option ScopeAnswers -> Result String ScopeAnswers
scopeAnswersIn =
  okOr
    "drive entered with no scope answers (no `withRejected` filled its inputs)"

-- The drive's scope answers; a drive that never filled them is refused, since
-- marking and stamping without them would answer every name with none.
export
driveScopeAnswers : Option ScopeAnswers -> ScopeAnswers
driveScopeAnswers answers = match scopeAnswersIn answers
  Ok found => found
  Err gap => panic gap

-- What the prelude rung of the drive [inputs] over its prelude [core] answers,
-- which the runtime catalog's signatures are stamped from.
export
drivePrelude : DriveInputs -> List Decl -> PreludeAnswer
drivePrelude inputs core =
  (driveScopeAnswers inputs.diScopeAnswers).saPrelude core

-- The source keys of a keyed drive, one per module, and whether it records the
-- interfaces of the modules it checks.  A `ReadOnly` drive serves what the process
-- cache already holds and records nothing: a one-shot verb's drive.  The two arms
-- are two ways of driving, not a success and a failure, so `Result` would misname them.
-- `RecordingForFiles` is `RecordingWithTrees` for a process that writes the recorded
-- interfaces out and drives no second time: an interface it records leaves out what
-- no file holds and only a later drive's hit would read.  Its third field holds,
-- for each module the drive names by what its importers observe of it, the
-- digest of its declarations as an importer reads them: a module checked here
-- is recorded under that, its interface and its imports' identities
-- (`module_interface_sexp.observedIdentity`), so an importer seeded from a file
-- is served exactly when that is what its file was checked against.  Its fourth
-- field holds, for a module no file was seeded for, the identity the files of a
-- module importing it were recorded against (`serve_policy.knownIdentity`).
-- `ServingWithin` is `RecordingWithFiles` for a drive over part of a graph, the
-- modules resolve did not reject; its last field is the whole graph's modules in
-- drive order.  A module is keyed as a recording drive of the whole graph keys it,
-- a module left out standing in the key with the rows it gave the last recording
-- drive it was in, so what such a drive recorded is served.  A module checked is not
-- recorded: it was checked without the modules left out, whose impls and
-- interfaces a recording must have seen.
-- lint-disable-next-line rule-clone-type
public export data StepKeys =
  | Recording (List (Option String))
  | ServingWithin (List (Option String)) (OrdMap String) (List String)
  | RecordingWithFiles (List (Option String)) (OrdMap String)
  | RecordingWithTrees (List (Option String)) (OrdMap String)
  | RecordingForFiles (List (Option String)) (OrdMap String) (OrdMap String) (OrdMap String)
  | RecordingWithValues (List (Option String)) CompletedMains
  | ReadOnly (List (Option String))
  | ReadOnlyTrees (List (Option String))

-- What one graph drive is handed besides its output selection: [daValueMain] is the
-- caller's value-main candidate (`autoPrintWanted`), [daExecutes] names the `async`
-- driver of a caller that runs or emits the trees, [daPreludeKey] is the
-- desugar-cache generation pair of the prelude interface (`checkCoreMemoized`), and
-- [daKeyed] is the full chain key with one source key per module before the entry,
-- for a drive that serves module interfaces, and whether it records them.
public export data DriveArgs = DriveArgs {
  daInputs : DriveInputs,
  daValueMain : Bool,
  daExecutes : Option String,
  daPreludeKey : Option (Int, Int),
  daKeyed : Option (String, StepKeys),
  daRuntime : List Decl,
  daCore : List Decl,
  daModules : List (String, List Decl),
}

-- What a drive hands back to its caller, as plain data frozen at the drive's end
-- (after the drain and the sticky rollback): the answers a driver asks of the
-- drive it ran.  No `Decl`, no closure and no live cell: `doInvocationView`'s
-- schemes are re-minted copies, and the rest is booleans and immutable tables.  It is not a `TcReport` field because
-- `types.publish` cannot import this module.
--
-- `doStickyDiags` is the sticky list as the drive left it, newest first, not yet
-- deduplicated by its readers; `doFfiAliases` and `doOrdIndex`
-- are the two tables of the declaration envelope that `checkedFfiExternTypeNamesModules`
-- reads.  `doEffvarNext` is the drive's effect-variable counter at its end: a
-- consumer that mints effect variables over `doInvocationView`'s schemes
-- (`lastInvocationOps`) starts its own counter there, so its ids cannot collide with
-- an id the drive's schemes hold.  `doServed` names the modules the
-- drive served from recorded interfaces instead of checking, newest first.  `doInitOrders` is
-- `CrossRun.initOrdersRef` in drive order, the prelude's row first; a module a
-- diagnostics drive served has no row, and an absent row is not an empty one.
-- `doCarried` holds, for a module the drive's caller seeded from a file, the
-- raw-tree rows that file carries (`driver.diagnostics.rawPassRows`); no drive
-- of this directory fills it.
public export data DriveOutputs = DriveOutputs {
  doManifestRequests : List ManifestRequest,
  doManifests : List CapabilityManifest,
  doEntryOutcome : EntryOutcome,
  doHadTypeErrors : Bool,
  doHadMatchWarnings : Bool,
  doInvocationView : InvocationView,
  doGrantsEnabled : Bool,
  doEffectDomains : List (String, Param),
  doStickyDiags : List (String, TcDiag),
  doIfaceExports : OrdMap (List (String, List String)),
  doFfiAliases : List (TabKey, AliasDecl),
  doOrdIndex : OrdMap Int,
  doEffvarNext : Int,
  doServed : List String,
  doInitOrders : List (String, List String),
  doCarried : OrdMap (List TcDiag),
}

-- The outputs of a program no drive checked.
export
emptyDriveOutputs : Unit -> DriveOutputs
emptyDriveOutputs _ = DriveOutputs {
  doManifestRequests = [],
  doManifests = [],
  doEntryOutcome = noEntryOutcome,
  doHadTypeErrors = False,
  doHadMatchWarnings = False,
  doInvocationView = InvocationView [] [] [],
  doGrantsEnabled = False,
  doEffectDomains = [],
  doStickyDiags = [],
  doIfaceExports = omEmpty,
  doFfiAliases = [],
  doOrdIndex = omEmpty,
  doEffvarNext = 0,
  doServed = [],
  doInitOrders = [],
  doCarried = omEmpty,
}

export
withPublishedManifests : List ManifestRequest ->
  List CapabilityManifest ->
  DriveOutputs ->
  DriveOutputs
withPublishedManifests requests manifests outputs = { outputs |
  doManifestRequests = requests,
  doManifests = manifests,
}

export
manifestDriverFor : DriveInputs -> Option String -> Option EntryKey
manifestDriverFor _ (Some name) =
  Some EntryKey { moduleId = "async", binding = name }
manifestDriverFor inputs None = inputs.diExecutedMainDriver

-- `Windowed a` — a list+counter pair, not kept in step "by
-- convention" across module reset/push/error-rollback, per-channel, but ONE value whose
-- ONLY mutators are its own five ops.  wPush/wRestore are the sole writers, so
-- the invariant cannot drift; wMark/wWindow replace the `N0 = …N.value` snapshot +
-- prefix-take bracket over the first `…N.value - N0` items that every channel repeats.
-- The call-obligation lists are ported onto this — see
-- `compiler/types/typecheck.mdk`'s `obls` field below.  #841 ported
-- the impl-obligation list onto it too (the `implObls` field); the dictionary
-- application channel lives on `GraphRun.goals` since #2547 unit 2.
--
-- [resting] are stretches of the channel whose settled entries `wLive` passes over, the
-- newest first and none overlapping another.
public export data Windowed a = Windowed {
  items : Ref (List a),
  n : Ref Int,
  resting : Ref (List (Resting a)),
}

-- The entries a channel gained between the marks [rsFrom] and [rsTo]: [rsLive] are those
-- a local boundary can still act on, and [rsOlder] is the channel below [rsFrom].  The
-- others rest while each variable of [rsOn] is free and at a level deeper than the
-- boundary that reads them.
public export data Resting a = Resting {
  rsFrom : Int,
  rsTo : Int,
  rsLive : List a,
  rsOlder : List a,
  rsOn : List (Ref Tyvar),
}

-- U1b (#1482): ONE dict slot of a constrained callee — the interface the slot
-- discharges, paired with the scheme-var id it is keyed on.
--
-- This exists so that NO consumer of a callee's constraint slots ever holds two
-- parallel lists again.  `qualConstraintFor` used to return `(List Int, List String)`
-- built from two INDEPENDENT table lookups each defaulting to `[]` — a hit on the ids
-- table with a miss on the ifaces table produced a length mismatch BY CONSTRUCTION, not
-- by corruption, which the downstream zips then silently truncated away.  `CSlot` construction
-- is now the single place an id list meets an iface list, and the mismatch policy lives
-- there, once.
--
-- [csId] is 0 for a predicate over no type variable: its lead is its first argument.
public export data CSlot = CSlot { csIface : IfaceRef, csId : Int }

-- B-4 (#1318): a non-authoritative view of ONE predicate-owned dictionary slot.
-- `PSArgsUnknown` is not `PSArgsKnown []`: the former means the legacy argument-vector
-- row was absent or its prefix ended before this slot, while the latter is a known
-- nullary predicate.  [psBoundIds] is likewise the whole ordered id projection for the
-- predicate.  Function slots currently contribute one lead id; impl-`requires` slots
-- contribute every id in their argument vector.
public export data PredicateSlotArgs = PSArgsUnknown | PSArgsKnown (List Mono)

public export data PredicateSlot = PredicateSlot {
  psIface : IfaceRef,
  psArgs : PredicateSlotArgs,
  psBoundIds : List Int,
}

-- The predicates a binder's declaration writes, and the types it writes them for: its
-- signature's, with the head's at an impl method.  [scGives] is whether the body receives
-- a dictionary for each.  An annotation's receives none: its predicates say which rows and
-- authorities the goals it covers have, and what gives those their evidence is the binder
-- the annotated expression is in.
public export data StatedContext = StatedContext {
  scSlots : List PredicateSlot,
  scTypes : List Mono,
  scGives : Bool,
}

-- [slots] with their argument vectors dropped, as the bare cross-module table stores
-- them: a vector from a different same-named definer is worse than none.
export
predicateSlotsWithoutArgs : List PredicateSlot -> List PredicateSlot
predicateSlotsWithoutArgs slots =
  map
    (s => PredicateSlot {
      psIface = s.psIface,
      psArgs = PSArgsUnknown,
      psBoundIds = s.psBoundIds,
    })
    slots

-- [entry] with its slots' vectors dropped; an entry that carries none is returned as it is.
export
predicateSlotRowWithoutArgs : (a, List PredicateSlot) -> (a, List PredicateSlot)
predicateSlotRowWithoutArgs entry =
  if any slotCarriesArgs (snd entry) then
    (fst entry, predicateSlotsWithoutArgs (snd entry))
  else
    entry

slotCarriesArgs : PredicateSlot -> Bool
slotCarriesArgs s = match s.psArgs
  PSArgsKnown _ => True
  PSArgsUnknown => False

-- The bare cross-module function-slot table (`CrossRun.crossModuleFunPredicateSlotsRef`):
-- its rows, newest first and stripped of their vectors, which a module's seed and an
-- interface's prefix read, and the first-wins index over those rows, which lookups
-- read.  A row's slot sequence is decided once, where the row is written
-- (`setFunConstraintEntry`), so a module takes every row it was seeded with as it is.
-- Built only by `funSlotTableOf`, `funSlotTablePrepend`, `funSlotTableAfterModule` and
-- `funSlotTableWithout`, each of which keeps `fstFirst` the first-wins index of `fstRows`.
export data FunSlotTable = FunSlotTable {
  fstRows : List (String, List PredicateSlot),
  fstFirst : OrdMap (List PredicateSlot),
}

-- A table over [rows], which come from outside a module pass (the prelude interface,
-- or nothing).
export
funSlotTableOf : List (String, List PredicateSlot) -> FunSlotTable
funSlotTableOf rows = funSlotTablePrepend rows funSlotTableEmpty

funSlotTableEmpty : FunSlotTable
funSlotTableEmpty = FunSlotTable { fstRows = [], fstFirst = omEmpty }

-- [t] with [front] in front of its rows, as a served module interface replays them.
export
funSlotTablePrepend : List (String, List PredicateSlot) ->
  FunSlotTable ->
  FunSlotTable
funSlotTablePrepend front t =
  let rows = map predicateSlotRowWithoutArgs front
  { t |
    fstRows = rows ++ t.fstRows,
    fstFirst = omFromPairs (reverseL rows) t.fstFirst,
  }

-- [t] without the names [dropped] answers for: their rows leave the list and
-- their entries leave the index.
export
funSlotTableWithout : (String -> Bool) -> FunSlotTable -> FunSlotTable
funSlotTableWithout dropped t =
  match filter (row => dropped (fst row)) t.fstRows
    [] => t
    gone => { t |
      fstRows = filter (row => not (dropped (fst row))) t.fstRows,
      fstFirst = fold (index row => omDelete (fst row) index) t.fstFirst gone,
    }

-- [t] after one module's pass, whose table is now [rows], stripped: the module's own
-- rows, the first of each name in [own], in front.  Every name the module did not
-- write keeps its first row.
export
funSlotTableAfterModule : List (String, List PredicateSlot) ->
  OrdMap (List PredicateSlot) ->
  FunSlotTable ->
  FunSlotTable
funSlotTableAfterModule rows own t = FunSlotTable {
  fstRows = rows,
  fstFirst =
    omFromPairs (entries (omMapValues predicateSlotsWithoutArgs own)) t.fstFirst,
}

export
funSlotRows : FunSlotTable -> List (String, List PredicateSlot)
funSlotRows t = t.fstRows

-- The rows of [t] whose names are in [names], in order; no row when no name is.
export
funSlotRowsNamed : OrdMap Unit ->
  FunSlotTable ->
  List (String, List PredicateSlot)
funSlotRowsNamed names t =
  if any (n => omHasKey n t.fstFirst) (omKeys names) then
    filter (e => omHasKey (fst e) names) t.fstRows
  else
    []

-- Rows of the drive's modules, each under the module that defines its name and the name,
-- newest first: the rows as one list, which an interface's prefix reads, and the same
-- rows filed under their module.  A module asks for rows of the modules it imports and
-- for its own, so no read walks the whole graph's.
export data QualTable a = QualTable {
  qtRows : List ((String, String), a),
  qtModules : OrdMap (QualModule a),
}

-- One module's rows, newest first, in one list and by name.
data QualModule a = QualModule {
  qmRows : List (String, a),
  qmNamed : OrdMap (List a),
}

export
qualEmpty : QualTable a
qualEmpty = QualTable { qtRows = [], qtModules = omEmpty }

export
qualTableOf : List ((String, String), a) -> QualTable a
qualTableOf rows = qualPrepend rows qualEmpty

-- [t] with [front] in front of its rows.
export
qualPrepend : List ((String, String), a) -> QualTable a -> QualTable a
qualPrepend [] t = t
qualPrepend front t = QualTable {
  qtRows = front ++ t.qtRows,
  qtModules = fold fileQualRow t.qtModules (reverseL front),
}

fileQualRow : OrdMap (QualModule a) ->
  ((String, String), a) ->
  OrdMap (QualModule a)
fileQualRow modules ((mid, name), payload) =
  let known =
    optionOrElse
      (_ => QualModule { qmRows = [], qmNamed = omEmpty })
      (omLookup mid modules)
  omInsert
    mid
    QualModule {
      qmRows = (name, payload) :: known.qmRows,
      qmNamed =
        omInsert
          name
          (payload :: optionOr [] (omLookup name known.qmNamed))
          known.qmNamed,
    }
    modules

export
qualRows : QualTable a -> List ((String, String), a)
qualRows t = t.qtRows

-- The rows of module [mid].
export
qualModuleRows : String -> QualTable a -> List (String, a)
qualModuleRows mid t = match omLookup mid t.qtModules
  Some m => m.qmRows
  None => []

-- The rows of the name [name] of module [mid].
export
qualRowsAt : String -> String -> QualTable a -> List a
qualRowsAt mid name t = match omLookup mid t.qtModules
  Some m => optionOr [] (omLookup name m.qmNamed)
  None => []

-- The first-wins index a module's lookups read over its `funPredicateSlotsRef`: the
-- module's own rows (the list's leading `psxOwnRows`) over the rows of the cross-module
-- table it was seeded from, which answers no name in `psxMasked` (the names the module
-- declares, see `selfDeclArities`).  A lookup answers what a first-match scan of the
-- list answers.
export data PredicateSlotIndex = PredicateSlotIndex {
  psxOwn : OrdMap (List PredicateSlot),
  psxOwnRows : Int,
  psxMasked : OrdMap Unit,
  psxBase : FunSlotTable,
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

-- The index of [rows] alone.
export
predicateSlotIndexOf : List (String, List PredicateSlot) -> PredicateSlotIndex
predicateSlotIndexOf rows =
  (predicateSlotSeed rows omEmpty funSlotTableEmpty).pssIndex

-- What `predicateSlotSeed` returns: the seeded rows and the index that answers for them.
public export data PredicateSlotSeed = PredicateSlotSeed {
  pssRows : List (String, List PredicateSlot),
  pssIndex : PredicateSlotIndex,
}

-- The list [own] in front of [base]'s rows whose names [masked] lacks, and its index.
export
predicateSlotSeed : List (String, List PredicateSlot) ->
  OrdMap Unit ->
  FunSlotTable ->
  PredicateSlotSeed
predicateSlotSeed own masked base =
  let rows =
    if any (n => omHasKey n base.fstFirst) (omKeys masked) then
      filter (e => not (omHasKey (fst e) masked)) base.fstRows
    else
      base.fstRows
  let index = PredicateSlotIndex {
    psxOwn = omFromPairs (reverseL own) omEmpty,
    psxOwnRows = length own,
    psxMasked = masked,
    psxBase = base,
  }
  PredicateSlotSeed { pssRows = own ++ rows, pssIndex = index }

export
predicateSlotIndexLookup : String ->
  PredicateSlotIndex ->
  Option (List PredicateSlot)
predicateSlotIndexLookup k x = orElseWith (omLookup k x.psxOwn) (_ =>
  if omHasKey k x.psxMasked then None else omLookup k x.psxBase.fstFirst)

-- [x] with a row for [k] in front of every other.
export
predicateSlotIndexInsert : String ->
  List PredicateSlot ->
  PredicateSlotIndex ->
  PredicateSlotIndex
predicateSlotIndexInsert k slots x =
  { x | psxOwn = omInsert k slots x.psxOwn, psxOwnRows = x.psxOwnRows + 1 }

-- How many leading rows of the list [x] indexes are the module's own.
export
predicateSlotIndexOwnRows : PredicateSlotIndex -> Int
predicateSlotIndexOwnRows x = x.psxOwnRows

-- The module's own first rows.
export
predicateSlotIndexOwn : PredicateSlotIndex -> OrdMap (List PredicateSlot)
predicateSlotIndexOwn x = x.psxOwn

-- One method-level predicate and the stable positions of every quantified variable
-- it mentions.  The positions, unlike allocation-local tyvar ids, survive the
-- separate scheme builds used by module discovery and final elaboration.
-- [mpsRowIds] and [mpsAuthIds] are every row and authority variable the scheme
-- the predicate was built with quantifies, in scheme order, so an occurrence's
-- rows and authorities pair with them by position.
public export data MethodPredicateSlot = MethodPredicateSlot {
  mpsPredicate : PredicateSlot,
  mpsPositions : List Int,
  mpsRowIds : List Int,
  mpsAuthIds : List Int,
}

-- The interface predicate attached to an ordinary return method before call-site
-- instantiation.  Every interface formal occupies one ordered position.  An absent
-- formal stays absent: no fresh inference variable is manufactured for a name the
-- method scheme does not quantify.  The occurrence's own variable for it is the
-- request's `mrrOmitted`.
public export data MethodPredicateTemplate = MethodPredicateTemplate {
  mptInterface : IfaceRef,
  mptArguments : List (Option Mono),
}

-- One interface-method declaration, its scheme, and the method-level predicate slots
-- built from that scheme's own type-variable allocation.  Rows stay local to environment
-- setup: they carry live cells and are not a cache or published solver artifact.
public export data MethodSchemeRow = MethodSchemeRow {
  msrIface : IfaceRef,
  msrName : String,
  msrTyparams : List String,
  msrType : Ty,
  msrScheme : Scheme,
  msrPredicateTemplate : MethodPredicateTemplate,
  msrMethodSlots : List MethodPredicateSlot,
}

public export data MethodInstantiationSubst = MethodInstantiationSubst {
  misTypeSubst : List (Int, Mono),
  misEffectSubst : List (Int, Ref Effvar),
  misAuthSubst : List (Int, Authority),
}

public export data MethodTrackedInstantiation = MethodTrackedInstantiation {
  mtiBody : Mono,
  mtiForce : EffRow,
  -- the scheme's residual obligations under this occurrence's substitution
  mtiResidual : List AuthResidual,
  mtiSubstitution : MethodInstantiationSubst,
}

-- One complete ordinary-return judgment, owned by the occurrence request.  The
-- selected row is retained only as projection data for route lowering: every match
-- decision is represented by [mrrOutcome], and no consumer may select again.
public export data MethodReturnResolution = MethodReturnResolution {
  mrrWanted : Wanted,
  mrrOutcome : SolverOutcome,
  mrrSelectedRow : Option ImplRow,
}

-- One ordinary method occurrence, tied to the declaration row that supplied its
-- scheme.  The producer instantiates method-level slots immediately from that row and
-- its tracked substitution, then retains only the declaration descriptor and live
-- occurrence.  A marked return site adds the goal id minted at recordSite; the
-- unmarked checker keeps None rather than minting an unconsumed evidence id.
public export data MethodReturnRequest = MethodReturnRequest {
  mrrIface : IfaceRef,
  mrrName : String,
  mrrTyparams : List String,
  mrrType : Ty,
  mrrOccurrence : Mono,
  mrrEnclosing : String,
  mrrLoc : Option Loc,
  mrrScope : ScopeId,
  mrrGoalEv : Option EvId,
  mrrQualifiedBody : Mono,
  mrrPredicateTemplate : MethodPredicateTemplate,
  -- the occurrence's variable for each typaram the declared type never mentions
  -- (`omittedParamVars`); it fills an absent template position only when no given
  -- answers the template (`methodReturnPredicateFromTemplate`)
  mrrOmitted : List (String, Mono),
  mrrResolution : Ref (Option MethodReturnResolution),
}

public export data NumAnchorTestObservation = NumAnchorTestObservation {
  natoCase : String,
  natoHasRow : Bool,
  natoIface : String,
  natoSchemeBody : String,
  natoDeclaredType : String,
} deriving (Eq, Debug)

public export data MethodRowTestObservation = MethodRowTestObservation {
  mrtoSchemeIds : List Int,
  mrtoSlotBoundIds : List (List Int),
  mrtoSlotPositions : List (List Int),
  mrtoSlotIdsAtPositions : List (List Int),
  mrtoSlotArgumentIds : List (List Int),
  mrtoCounterBefore : Int,
  mrtoCounterAfterFirst : Int,
  mrtoCounterAfterSecond : Int,
  mrtoFirstSchemeIds : List Int,
  mrtoSecondSchemeIds : List Int,
  mrtoFirstRowSlotIds : List (List Int),
  mrtoSecondRowSlotIds : List (List Int),
  mrtoRegistryAfterSecondSlotIds : List (List Int),
  mrtoSameNameForward : List (String, String, Int, Int),
  mrtoSameNameReverse : List (String, String, Int, Int),
  mrtoConstantRowCount : Int,
  mrtoConstantSchemeIdCount : Int,
  mrtoConstantBodyIsFunction : Bool,
  mrtoConstantSlotCount : Int,
  mrtoAttributedRowCount : Int,
  mrtoAttributedParamIface : String,
  mrtoAttributedParamTyparams : List String,
  mrtoNumAnchors : List NumAnchorTestObservation,
} deriving (Eq, Debug)

-- B-2.2-f (#1113): how many of a constrained callee's slots were PRESENT BEFORE
-- the transitive super expansion APPENDED any.
-- That wording is the correction, and the direction of the old one matters.  This
-- comment used to say "DECLARED by its own `=>` context", which is FALSE on a live
-- path: `setFunConstraintEntry`'s second caller mints slots from INFERRED constraint
-- ids, with no `=>` context anywhere, and those are recorded as `CDPLen` too.  The
-- BEHAVIOUR is right — the operative property is "not appended by
-- the super expansion", and an inferred slot is not appended — but a reader taking the
-- old definition literally would conclude the inferred path OVER-records and "fix" it
-- by lowering the count, withholding identity from real slots.  Do not.
-- Carried per ENTRY, beside the ids table (never inside `CSlot`) — the
-- recursive-call arm (`realizeRecDictApps` -> `slotRoutes`) reads
-- `funPredicateSlotsRef` as a bare `List Int` and constructs no `CSlot` at all, so a
-- per-slot field could not serve it.
--
-- two-valued on purpose.  Absence is NOT `0` and NOT `Option Int`:
--   * `0` is a genuinely RECORDED state (`registerMember` guards on the constraint
--     list, not on the surviving slots, so an entry with zero declared slots is real),
--     so spelling absence `0` makes the two indistinguishable;
--   * `Option Int` collapses at the read site through one invisible `optionOr 0`
--     (99 uses of `optionOr` in `compiler/`), which is exactly the erasure this
--     distinction exists to survive.
-- `CDPUnknown` has no prelude eliminator and the token exists nowhere else in the
-- tree, so "is any site collapsing absence into a length?" is one grep.
--
-- FAIL-CLOSED: `CDPUnknown` means WITHHOLD identity (behaves as prefix 0).  The
-- opposite default stamps identity onto APPENDED super slots, which is the defect this
-- sidecar exists to prevent.
public export data CDeclaredPrefix = CDPUnknown | CDPLen Int

-- B-2.2-f (#1113): the result of the ONE declared-slot resolution.  The slots and the
-- declared prefix must come from the SAME entry decision (qual hit / known-import miss
-- / bare fallback) — a second accessor re-deriving that choice is the drift
-- `qualConstraintKey` was factored out to remove.  See `declaredConstraintFor`.
--
-- S-xmod-vector-supply (#1868/#1867): [cdArgs] joins the SAME entry decision for the
-- same reason.  It is the callee's slot-parallel predicate ARGUMENT VECTORS — a
-- legitimate PREFIX of [cdSlots], never a parallel list a reader must re-align (a slot
-- past its end reads `[]`, i.e. "no vector recoverable", via `zipSlotVecs`).  Resolving
-- it through a SECOND `qualConstraintKey` call was the available alternative and is
-- exactly the drift this record exists to prevent: the vectors and the slots they
-- describe would then be free to come from different modules' entries.
public export data CDeclared = CDeclared {
  cdSlots : List CSlot,
  cdPrefix : CDeclaredPrefix,
  cdArgs : List (List Mono),
}

-- FIX-shadow-arity-skew: the shadow route's expanded dict slots, the SAME three
-- slot-parallel projections `inferDictAtFound` hands `pushDictApp` — monos, route WORDS
-- (iface spellings), and each slot's call-instantiated predicate ARGUMENT VECTOR.  The
-- vectors are the shape `declaredConstraintFor` fills its `cdArgs` from
-- (`predicateSlotArgs`).  Selecting a slot with the SCALAR `routesOfMonosTop` goal would
-- shatter a multi-argument predicate into `Ix Int _`, first-declared-wins.  They travel as ONE record
-- for the reason `CDeclared` does: three parallel lists a reader must re-align is the
-- hazard `CSlot` was introduced to remove, and `callArgVecsV` only guarantees
-- slot-parallelism with the `callSlotMonos` output computed from the same expansion.
-- [sdArgVecs] empty ⇒ `routesOfMonosTopV` IS `routesOfMonosTop`, term for term.
public export data ShadowDicts = ShadowDicts {
  sdMonos : List Mono,
  sdIfaces : List IfaceRef,
  sdArgVecs : List (List Mono),
}

public export data Predicate = Predicate { iface : IfaceRef, args : List Mono }

-- The impl-`requires` adapter keeps the dict parameter name beside the carrier rather
-- than pretending it is part of predicate identity.  Unlike a function CSlot, this
-- producer already owns the predicate's complete ordered bound-id vector.
-- #991: every arm below is now LIVE — stamped by the producer that records the
-- obligation, on the ONE storage shape (`UObligation`).  The three arms that read
-- "impl channel, not yet ported" until #991 were dead because that channel stored a
-- bare 5-tuple with no provenance slot at all; it does not any more (see
-- `OblProjection`).  `prov` is still documentary — no checker branches on it (§2.3(a));
-- it is stamped so the I2 uniform-deferral work does not need a second migration.
public export data Provenance =
  -- +,-,*,/,%, ==,/=,<,>,<=,>=, ++, unary -  (recordIfaceObligation)
  | POperator
  -- a numeric literal's Num obligation  (inferNumLitBare)
  | PNumLit
  -- a registered interface-method occurrence  (recordImplObligation)
  | PMethodOcc
  -- a constrained-fn call's shattered dict slot / signature constraint occurrence
  | PCallSlot
  -- re-instantiation of a binding's deferred predicate (schemeObligationsRef)
  | PSchemeReinst
  -- a method-level `=>` constraint slot
  | PMethodLevel

-- ── #991: HOW an obligation's DISPATCH VECTOR is obtained ────────────────────────
-- The call channel projects its vector at RECORD time (the producer already has the
-- instantiated monos).  The impl channel CANNOT: `recordImplObligation` records a
-- method OCCURRENCE mono against the method's DECLARED type, and the projection
-- `dispatchMonosOf typarams mty occ` is only meaningful once inference has grounded
-- the shared cells — improvement, determination and defaulting at each group's close
-- unify through them after the occurrence is recorded.  Projecting at record time
-- would therefore read a vector that is empty or under-determined.
--
-- this is the fact #991's body did not have.  It predicted "byte-identical target:
-- checker semantics are already unified, this changes only the record shape" and
-- proposed dropping the tuple onto `UObligation` outright.  A straight port would have
-- moved a CHECK-time projection to RECORD time — a semantics change, not a shape
-- change.  Carrying the deferral as an explicit arm keeps the projection where it was
-- (`uOblArgs`, called by the checker) while still giving both channels ONE record.
--
-- `pred.args` IS EMPTY on an `OpMethodOcc` obligation, and reading it directly is
-- the one way to get a wrong answer here.  `uOblArgs` is the ONLY legal reader of an
-- obligation's dispatch vector; it is total over all arms.  (An empty vector is inert
-- at the gate — `checkOneCallObligation` returns on `isEmptyL args` — so a stray direct
-- read would be SILENT, which is why there is a single accessor rather than a rule.)
public export data OblProjection =
  | OpProjected
  -- typarams, declared method type, occurrence, and the occurrence's variable for
  -- each typaram the declared type never mentions (`methodOmittedVars`)
  | OpMethodOcc (List String) Ty Mono (List (String, Mono))
  | OpExactReturn MethodReturnRequest
  | OpNumLit Mono

public export data UObligation = UObligation {
  pred : Predicate,
  originId : Int,
  prov : Provenance,
  loc : Option Loc,
  uoScope : ScopeId,
  oblProj : OblProjection,
}

-- The legacy absorption trail records concrete bounds introduced into a tail.
-- Store the cell, not only its stable identity: later links can move the live
-- representative, and the boundary checks need its current residual leaves.
-- Windows isolate bodies, matching the obligation channel's scope.
public export data AbsorptionEvent = AbsorptionEvent {
  atom : Atom,  -- the concrete atom absorbed into a shared tail
  cell : Ref Effvar,  -- resolve the absorbing tail live at query time
  loc : Option Loc,  -- the enclosing construct's span at the unify, for the diagnostic seam (None-safe)
}

-- #1155 (F-3c): [pdaLoc] is the enclosing construct's span snapshotted at the RECORD
-- site, the same reason and the same shape as `PendingEntry`'s 6th field and
-- `implObls`' 5th element — `resolveDictApps` runs post-HM, outside every
-- construct.  `resolveDictApps` hands it down as the walk's `sxSite`.
public export data PendingDictApp = PendingDictApp {
  -- The goal's OWN cell, minted with the goal.  It is not the
  -- `EDictAt` node's cell: the node carries `pdaEv` and the reader looks that up in
  -- the published table, so this cell is private to the solver — the stampers' write target, read back once
  -- by `recordEvidence` and by nothing outside `compiler/types/typecheck.mdk`.
  pdaRoutesRef : Ref (List Route),
  -- This application's evidence id, the same field `PendingEntry` carries
  -- as its 7th and for the same reason.  Taken from the node (`inferDictAt`), not
  -- minted here, so the id names the occurrence rather than the moment the goal was
  -- queued — that is what makes the node's lookup find this goal's answer.
  pdaEv : EvId,
  pdaMonos : List Mono,
  pdaIfaces : List IfaceRef,
  pdaArgVecs : List (List Mono),
  pdaEncl : String,
  pdaLoc : Option Loc,
  -- the occurrence's own span.  A recursive use of a local is queued only when its
  -- binder generalizes, so there [pdaLoc] is the span of the binding around it.
  pdaAt : Option Loc,
  pdaScope : ScopeId,
  -- the callee as written, which the completeness judgment's diagnostic names
  pdaCallee : String,
  -- the type of this use, which the value restriction asks what is left to generalize
  pdaOccurrence : Mono,
}

-- Method-level-constraint dict-passing.  `methodPredicateSlotsRef` is the sole
-- per-run authority: each method constraint owns one complete PredicateSlot and the
-- stable quantifier positions needed to instantiate it at an occurrence.  Positions
-- survive the separate fresh-id scheme builds used by discovery and elaboration;
-- dictionary cardinality is the number of MethodPredicateSlot records, never the
-- number of bound ids inside a predicate.  The pending method-dict list carries the resulting
-- instantiated PredicateSlots until `resolveMethodDicts` routes them after inference.
--
-- Every row is keyed by `methodSlotKey`: the declaring interface's identity plus the
-- method's declared name, never the bare spelling.  An occurrence reads the row of
-- the declaration its module admits for the spelling (`methodIfaceHere`), so a
-- same-spelled method of another interface, in this module or any other, cannot
-- lend it predicate slots or an arity.  Cross-run snapshots retain the same payload.
public export data PendingMethodDict = PendingMethodDict {
  pmdRoutesRef : Ref (List Route),
  -- This application's evidence id — see `pdaEv`.
  pmdEv : EvId,
  pmdSlots : List PredicateSlot,
  pmdEncl : String,
  pmdScope : ScopeId,
  -- the method cell's `ecInner`
  pmdInner : Ref Inner,
}

-- An extern that binds a C symbol: its name, its module, and the heads of its
-- argument types and result.
public export data ForeignSymbol = ForeignSymbol {
  fsExtern : String,
  fsModule : String,
  fsHeads : (List String, String),
}

-- The method rows of the interfaces a drive has read, and what the modules ask of
-- them.  A row's scheme is quantified, so one row serves every module that names its
-- method; its predicate slots name the variables of that scheme and go with it.
public export data MethodRowUniverse = MethodRowUniverse {
  mruRows : Registry MethodSchemeRow,  -- by interface identity and method (`methodRowsByIdentity`)
  mruIfaces : OrdMap Unit,  -- the interfaces built, by rendered identity
  mruSlots : OrdMap (Option (List MethodPredicateSlot)),  -- each row's own slots by `methodSlotKey`, for the rows that have some
  mruNumLit : Option MethodSchemeRow,  -- the row a numeric literal is modelled through (`pickNumLitRow`)
  mruReturnPos : OrdMap Unit,  -- the methods no argument of which mentions the interface (`returnPosMethodNames`)
}

export
emptyMethodRowUniverse : MethodRowUniverse
emptyMethodRowUniverse = MethodRowUniverse {
  mruRows = regEmpty,
  mruIfaces = omEmpty,
  mruSlots = omEmpty,
  mruNumLit = None,
  mruReturnPos = omEmpty,
}

-- #158 PR2: the per-run cross-module accumulators declared above (the six
-- crossModule* dict-arity mirrors of #143/#144, plus the #154 universe*/obUniv* universe
-- accumulators) are bundled into ONE typed record so their survive/clear lifecycle is a
-- TYPE FACT, not prose.  `freshCrossRun` constructs exactly the field-Refs that
-- `mintGraphCtx` installs, so "what survives a module" == "what CrossRun holds"
-- == "what a per-run reset clears" — enforced by the constructor: a new accumulator cannot
-- be added to the survive-set without appearing in freshCrossRun (and thus the reset).
-- This is a record OF Refs (fields stay `Ref …`), NOT a record of values: the grow helpers
-- (appendUniverseAccums / appendDataUniverse) and the Module-arm copies
-- mutate the field-Refs in place, so no whole-record copy is allocated per grow/push.
public export data CrossRun = CrossRun {
  -- The method rows of every interface a module of the drive has read, built once for
  -- the drive (`growMethodRows`).
  universeMethodRowsRef : Ref MethodRowUniverse,
  universeMethodDispatchIdxByIdRef : Ref (List ((IfaceRef, String), Int)),  -- #1351: the interface dispatch-index universe, keyed ((IfaceRef, method name), Int).  Its bare-name-keyed predecessor `universeMethodDispatchIdxRef` was RETIRED by L5 (CONTRACT) once `dispatchIdxScoped` stopped falling back to it — read via `methodDispatchIdxByIdRef`.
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
  builtinClassesRef : Ref BuiltinClasses,  -- #1446 P1 + #1539 / DICT §8 I7: the four operator/literal classes' identities AND presence, read off the PRELUDE's own DInterface decls — see seedBuiltinClasses
  -- B-4 (#1318): one cross-run row per function, one carrier element per dictionary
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

-- self/mutually-recursive constrained-fn call sites.  At such a site the callee's
-- own constraints are not yet registered (its letrec group is still inferring),
-- so funConstraintsRef can't map its routes inline.  Defer them: RecDictApp holds
-- (routes ref to fill, callee name, the ENCLOSING fn's name, the live occurrence
-- mono).  realizeRecDictApps fills the routes after inference, forwarding the
-- enclosing fn's OWN dict parameter (RDict) for each constraint — the dict already
-- in scope in its body — rather than rebuilding one (which it cannot, the type is
-- still the constraint variable).  Mirrors the reference's recursive_promoted_usages
-- / realize_recursive_dict_apps (Phase 115/136).
-- The 5th field is this application's evidence id — see `pdaEv`.
public export data RecDictApp =
  RecDictApp (Ref (List Route)) String String Mono ScopeId EvId

-- The construct that demands a value join's alternatives agree.
public export data JoinContext =
  | JoinIf
  | JoinElselessIf
  | JoinList
  | JoinCons
  | JoinArray
  | JoinMatch
  | JoinArgument
  | JoinClause
  | JoinAppend

-- ── graph-lifetime state (#2547 unit 1, ARCH M1) ─────────────────────────────
-- What a module's `ModuleCtx` mint does NOT clear: the cells that must outlive a module so a
-- whole-graph resolve pass (#2548) can read them at quiescence, and the two counters
-- that keep every tyvar/effvar id unique across the graph so an entry recorded in one
-- module can never alias one recorded in another.  Minted once per graph by
-- `graphLineageRun` — from `mintGraphCtx` (every Module driver's preamble)
-- and from every graph preamble, including the one-module projection.
--
-- The channels are still drained per module today, by the stamper sequence in
-- `elabModuleStamp`, and that drain must see exactly this module's
-- entries: `recordModuleStart` notes each channel's length as the module begins and
-- `moduleRanges` keeps the (module id, marks) pairs — every entry a module records is
-- consed after its mark, contiguously, because modules are processed one at a time.
-- `moduleWindow` cuts the slice.  A graph-end drain takes the same slices from
-- `moduleRanges` instead of from its head.
--
-- Deliberately still per-module: `funPredicateSlotsRef` (keyed by bare binding NAME —
-- graph-global it would collide across modules; it is seeded from and written back to
-- CrossRun's tables per module already).  It is NOT a given table: its readers are the
-- DECLARED-slot consumers (`declaredConstraintFor`, `declaredConstraintIds`,
-- `inferDictAtFound`, `goalIdsClaimed`).
public export data GraphMarks = GraphMarks { mGoals : Int, mNumlit : Int }

public export data AssumptionTraceKind =
  | ATDirectPredicate
  | ATSuperclassProjection
  deriving (Eq, Debug)

public export data AssumptionTraceEntry = AssumptionTraceEntry {
  atGoalScope : ScopeId,
  atBinder : EvidenceBinderId,
  atKind : AssumptionTraceKind,
}

public export data NumericPredicateTraceStage =
  | NPTProduced
  | NPTChecked
  | NPTReturn
  | NPTArithmetic
  deriving (Eq, Debug)

public export data NumericPredicateTraceEntry = NumericPredicateTraceEntry {
  nptStage : NumericPredicateTraceStage,
  nptPredicate : ClassPredicate,
  nptScope : ScopeId,
  nptOrigin : Option Loc,
  nptSelectedInterface : Option IfaceRef,
  nptRoute : Option Route,
  nptPrerequisites : List Route,
}

public export data MethodReturnTraceStage =
  | MRTProduced
  | MRTChecked
  | MRTStamped
  deriving (Eq, Debug)

public export data MethodReturnTraceEntry = MethodReturnTraceEntry {
  mrtStage : MethodReturnTraceStage,
  mrtInterface : IfaceRef,
  mrtMethod : String,
  mrtArguments : Option (List Mono),
  mrtScope : ScopeId,
  mrtOrigin : Option Loc,
  mrtGoal : Option EvId,
  mrtPublished : Option EvVal,
  mrtQualifiedBody : Option Mono,
  mrtWanted : Option Wanted,
  mrtOutcome : Option SolverOutcome,
  mrtRoute : Option Route,
  mrtPrerequisites : List Route,
}

-- A drained ordinary-return observation safe to retain in a memo.  It deliberately
-- excludes Monos, ScopeIds, evidence binders, ImplRows, and the request's resolution
-- Ref; those values belong to the request that produced the closed route.
public export data MethodReturnMemoView = MethodReturnMemoView {
  mrmvInterface : String,
  mrmvMethod : String,
  mrmvArguments : Option (List String),
  mrmvOutcome : String,
  mrmvPrerequisites : List (String, List String),
  mrmvEvidence : String,
} deriving (Eq, Debug)

-- One given: the predicate a dictionary parameter discharges, and the parameter.  The
-- predicate is a `PredicateSlot`, whose `psIface` carries the interface's identity beside
-- its spelling and whose `psArgs` is the whole argument vector (`slotStates`).
--
-- Ownership is nominal: `geBinder` carries the binding scope and slot ordinal.
-- Readers prove that binder scope is the goal scope or one of its lexical ancestors;
-- rendering to the existing `$dict_<owner>_<slot>` ABI spelling happens only after a
-- final assumption answer has been chosen.
public export data GivenEntry = GivenEntry {
  geSlot : PredicateSlot,
  geBinder : EvidenceBinderId,
  geProvenance : GivenProvenance,
}

-- The givens one scope declares, newest first: all of them, and those of each interface by
-- its declaration identity (`tc_env.oblIfaceKey`), which is how a goal reads them.
public export data ScopeGivens = ScopeGivens {
  sgAll : List GivenEntry,
  sgByIface : Map TabKey (List GivenEntry),
}

-- A given is either declared (a signature slot, an impl `requires` slot) or the
-- projection of a declared given onto one of its interface's transitive supers.
public export data GivenProvenance =
  | DirectGiven
  | ProjectedGiven EvidenceBinderId (List Int)
  deriving (Eq)

-- #2705 (M2 phase 2): the solver's working cells for ONE `EMethodAt` node, keyed by
-- the node's `EvId`.  The node itself carries no cell any more — a reader outside
-- `compiler/types/typecheck.mdk` gets the answer from the published table (`evMethodRoutesIn`) — but the
-- stampers still write through `Ref`s (every goal destination is an `EvDest` over
-- one), so the cells live here, minted with the node (`mintMethodCell`) and read
-- back by `cellEntriesFrom` when the table is published.  It owns five cells:
-- the interface identity the occurrence resolved to, the selected denotation's
-- pre-use arrow arity, the dispatch route, the selected impl's `requires` dicts,
-- and the method's own `=>` dicts.
-- Two channels carry one fact: inside `compiler/types/typecheck.mdk` a reader dereferences the live
-- cell, outside it reads the published snapshot, and "no cell is written after the
-- last publish" is a discipline of the drain's schedule, not a type.  The mutable
-- half is what the target's evidence-bindings step retires; until then it is the
-- solver's working store and nothing else may write it.
public export data EvCell = EvCell {
  ecId : EvId,
  -- the `ifaceWordOf` word of the interface whose method this occurrence denotes;
  -- `""` while undecided and for an occurrence that denotes a standalone
  ecIface : Ref String,
  ecArity : Ref (Option Int),
  ecTag : Ref Route,
  ecImpl : Ref (List Route),
  ecMeth : Ref (List Route),
  -- the occurrence's span and spelling, written when it is inferred, for the
  -- completeness judgment's diagnostic (`judgeEvidence`); `None` and `""` for a
  -- node no inference reached
  ecLoc : Ref (Option Loc),
  ecName : Ref String,
  -- what the stampers built below the top level of the three routes, noted by every
  -- goal that writes them (`Obligation.oInner`)
  ecInner : Ref Inner,
}

-- The solver's working cell for one site node, keyed by the `EvId` the mark pass
-- minted into it (`mintOpSite`).  The writers obtain the same `Ref` the node
-- carried before it carried an id; `cellEntriesFrom` reads each back into the
-- published table, under the node's id, for the readers in `types/route_key.mdk`.
public export data SiteCell =
  -- an operator or wide literal: its dispatch route, and the operator's token as its
  -- `OpPlace` has it, `noDeclLoc` for a literal
  | OpSite (Ref Route) Loc
  -- a numeric literal: its defaulted float and its `fromInt` route
  | LitSite (Ref (Option Float)) (Ref Route)
  -- a field access or record update: its resolved record head
  | HeadSite (Ref String)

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
  -- set once any constructor with an existential binder is registered, so a
  -- program without one pays nothing per pattern
  anyExistentialsRef : Ref Bool,
  -- #2547 unit 2: the ONE channel for the route-stamped site goals (return sites,
  -- arg stamps, binop/unop sites, arithmetic sites) — see `Obligation`.
  goals : Ref (List Obligation),
  -- #991 ask 3, RULED: the numeric-literal channel STAYS BESPOKE — it is
  -- Float-DEFAULTING machinery, not obligation checking, so it is
  -- deliberately NOT ported onto `UObligation` like `implObls` was.
  numlitRefs : Ref (List (Mono, Ref (Option Float), Int, Ref Route)),
  -- the numlit channel's length, maintained by `pushNumlit` beside every write, so a
  -- mark is O(1) — the goals channel's `goalsN`, for the one other windowed channel
  numlitN : Ref Int,
  -- The given environment, by the ordinal of the scope each given is declared in.  A goal reads the scopes on its own chain and no other (`givensOnChain`), so a
  -- given of a sibling scope, or of another module, never answers it.
  gGiven : Ref (Map Int ScopeGivens),
  moduleRanges : Ref (List (String, GraphMarks)),
  -- #2548: one `StampCtx` per module that finished elaborating, NEWEST FIRST, cut at
  -- the point that module's stampers used to run.  `drainStampQueue` replays them in
  -- module order at graph end.  See `StampCtx`.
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
  -- #2705: the method-occurrence cells, indexed by the node's evidence ORDINAL less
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

-- One binder awaiting the drain: its id, source name, type cell, for a
-- function binder the declared parameter count its return type is read after,
-- and whether the binder's function has a declared type signature.
public export data PendingBinder =
  PendingBinder BinderId String Mono (Option Int) Bool

-- The places of the literals of one type variable, joined in constant time as
-- variables are.
public export data LitLocs = LitAt Loc | LitJoin LitLocs LitLocs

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
-- (`seedCheckRun`): the oracle built from the module's decls and an empty list.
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

-- The cells of one module's state (`ModuleCtx.mcCells`).  This is a record OF Refs
-- (fields stay `Ref …`), NOT a record of values: the hot accumulators (typeErrors,
-- poisonedVars, localBindRefs, …) are pushed with `setRef x (v :: x.value)`, so the
-- field must be a Ref for that to stay one Ref-write — a record of values would rebuild
-- the whole record on every push.  (`obls` and `implObls` are the
-- exceptions: each a small `Windowed a` VALUE whose own two fields are Refs — see
-- `wPush` — so pushing through one is still one Ref-write, not a whole-record rebuild.)
--
-- The fields after `markingRef` are the module's inputs and tables.  `checkBodyImpl`
-- writes each before any read, except `currentModuleRef`, `matchOracle` and
-- `matchWarnings`, which the mint sets: the module id, and the `CheckRunSeed` (or, on a
-- path that does not seed, the previous record's oracle and warnings).
-- A field read `r.f`, or a record update `{ r | f = v }`, held for the type of
-- `r`: the receiver's type, the types its resolution unifies through (a read's
-- result variable; an update's assigned values), whether it is a `.value`
-- read, and the action that resolves it against the receiver as it then is.
-- A `.value` read has an answer for a receiver that never gets a type, the
-- `Ref` read; anything else held is then ambiguous.
public export data HeldFieldRead =
  HeldFieldRead Mono (List Mono) Bool (Unit -> Unit)

-- The members of a module's closed groups that hold a variable no scheme quantifies.
-- `lmMonos` holds their types, newest first.  `lmIds` holds the ids of their variables
-- that no scheme quantifies and no error explains, and `lmCells` the variables
-- themselves, as `liveMemberIds` last read them: a variable bound since is still in
-- both, and what it was bound to is in neither.
public export data LiveMembers = LiveMembers {
  lmMonos : List Mono,
  lmCells : List (Ref Tyvar),
  lmIds : OrdMap Unit,
}

export
noLiveMembers : LiveMembers
noLiveMembers = LiveMembers { lmMonos = [], lmCells = [], lmIds = omEmpty }

public export data ModuleCells = ModuleCells {
  currentScope : Ref ScopeCursor,
  -- #2705 / S2-DECL (d): method occurrences whose bare spelling has two or more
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
  dataParamNameIndexRef : Ref (OrdMap (List (TabKey, List Kind))),  -- #2158: dataParamKindsRef's rows bucketed by `tabKeyName`, each bucket in the list's order (`tabNameIndex`), kept in lockstep at every write site (freshModuleCtx / declEnvSeedDataUniverse / recordParamKinds) so `noImplHintFor`'s bare-name membership test and a head's kind lookup (`kindScopeOf`) are O(log n) instead of an O(n) scan. Same bare-name semantics as `tabHasName` — collapses TkIdent/TkBare and module identity by design (#1111 A-2.3), not a stricter key.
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
  implObls : Windowed UObligation,  -- #841: pendingImplObligations/N, ported onto Windowed; #991: onto UObligation
  poisonedVars : Ref (Map Int Unit),  -- read through `isPoisoned`, written through `poisonVars`
  deferrableVarIds : Ref (Map Int Unit),  -- #838 I2: QUANTIFIED (forwarded) var ids of every generalized scheme — `undeterminedGoalExempt` defers a goal on these into the scheme
  liveMembersRef : Ref LiveMembers,  -- the types of the module's closed top-level members that generalization left a variable open in: a later group can still ground it (DICT-SEMANTICS §6.2 T2), so no boundary judges a goal on it (`liveMemberIds`)
  quiescentGoalsRef : Ref (List (OrdMap Unit, GoalWindow, UObligation)),  -- the goals on such a variable, newest first, each with its boundary's rigid variables and window (`judgeQuiescentGoals`)
  heldLiveGoalsRef : Ref (List (OrdMap Unit, GoalWindow, UObligation)),  -- the goals a boundary held without a verdict because it owns none of their variables and one is such a variable, newest first, with the same boundary data (`recordLiveRoots`)
  heldWrittenGoals : Windowed HeldWrittenGoal,  -- the goals over a written context's variables that were open at its binder's close, newest first (`settleWrittenGoals`)
  annotatedGoalsRef : Ref (List AnnotatedGoal),  -- the goals that an annotation's predicates answer but for rows and authorities, newest first (`settleWrittenGoals`)
  determinedRowsRef : Ref (Map Int (List (ImplRow, List Mono))),  -- the instance a determination commit or a boundary's verdict chose, with the goal's arguments, filed under the variable heading the goal (`fileDeterminedRow`)
  declaredSigVarIds : Ref (OrdMap Unit),  -- every variable a closed binder declares, which `matchEqPairs` and determination hold rigid: a top-level signature's, an impl head's, a method's and a generalized local's quantified variables (an annotated local's included), and a default body's receiver variables; `declareRigidVars` adds them. An expression annotation's variables are held only at their own close (`checkWrittenContext`)
  tupleCallCandidates : Ref (List (Mono, String, Option (Loc, String))),
  numlitVarLocs : Ref (Map (List Int) Unit),  -- the span of every literal (`locSpanKey`), for `numlitReframeLoc`
  patLitPending : Ref (List (Mono, Int, Option Loc)),  -- integer literal PATTERNS inferred since the enclosing pattern site began, awaiting `settlePatLits`
  patLitOpen : Ref (List Mono),  -- the types of `patLitDeferred` that were variables when `openPatLits` last read them
  patLitDeferred : Ref (List (Mono, Int, Option Loc)),  -- integer literal patterns whose scrutinee type was still unknown at their site (`settlePatLitsGo`)
  matchChecksDeferred : Ref (List (Mono, List Arm, Option Loc)),  -- matches whose scrutinee type was unknown after their arms (`checkDeferredMatches`)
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
  obls : Windowed UObligation,  -- #838 I1: the call channel (pendingCallObligations/N), ported onto Windowed
  absorptions : Windowed AbsorptionEvent,  -- #839 2a: row-unifier atom-discard trail (write-only in 2a); windowed per body by the existing obls brackets
  -- #837: keyed by (binding-name, binding-id) — the id from resolve's
  -- stampTopScope, so a where-helper `g`'s obligations can no longer leak onto
  -- an unrelated top-level `g` (retires the three snapshot/restore windows).
  schemeObligationsRef : Ref (List ((String, Int), List VecObl)),
  -- #837: each TOP-LEVEL value binder → its stampTopScope id, set once per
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
  typeErrors : Windowed TcDiag,  -- issue 1146: the diagnostic OUTPUT channel, on the Windowed discipline
  typeErrorMsgSetRef : Ref (OrdMap Unit),  -- #2068: membership INDEX over typeErrors' rendered messages and message-at-site keys — see recordTypeError
  typeErrorSitesRef : Ref (OrdMap ReportSites),  -- where each message was reported, by message and help (`helpedKey`) — see recordTypeError
  exprPartsRef : Ref (Map Int (List (Loc, Loc))),  -- a span that poses one goal with others of its expression, by where it starts, with a span that stands for them all — see noteExprPart
  ambiguitySitesRef : Ref (OrdMap Bool),  -- the spans holding a `T-AMBIGUOUS-INSTANCE`, each with whether its message names the goal (`pushAmbiguityAt`)
  ambiguityVarsRef : Ref (Map Int Unit),  -- the boundary-owned variables a boundary has reported a `T-AMBIGUOUS-INSTANCE` on (`pushBoundaryAmbiguity`)
  errorsDetected : Ref Int,  -- issue 1146: the CONTROL signal split out of it — see recordTypeError / erredDuring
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
  -- #2544 (M4): the module whose body `checkBodyImpl` is inferring.  Read by `recordTypeError` to tag each residual diagnostic with its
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

-- DICT-SEMANTICS §3 W2: the one termination measure every `requires` walk shares.  A
-- walk is the path from its seed to the goal being resolved, innermost first, each goal
-- with its `monoSizes`, and the non-shrinking steps it may still take.  A step to a goal
-- strictly smaller than its parent is free; any other step spends one unit; a goal
-- equal to one already on the path is a cycle.  Between two spending steps the size
-- strictly decreases, and the spending steps are bounded, so every walk is finite.  The
-- path is a value passed down one walk, never shared between walks.  The walk's
-- `WalkMemo` is the one part every branch of the walk shares.
public export data ReqWalk =
  ReqWalk (List (IfaceRef, List Mono, Int)) Int WalkMemo

-- Where the counters that number type variables, and effect and authority variables,
-- stood at some point: what is numbered from there on was minted since.
public export data MintMarks = MintMarks { mmTyvars : Int, mmEffvars : Int }

-- The goals one walk has already followed, so a goal its `requires` reach along
-- many paths (`Tag (Wrap a) requires Tag a, Tag2 a` and its twin) is followed once
-- per walk rather than once per path (#1924).  It is allocated where a walk starts
-- (`reqWalkStart`, `reqWalkSeed`) and lives only as long as that walk.
--
-- A walk that unifies an instance's head with an open goal mints a variable for each
-- part of the head the goal does not fix, afresh on every path.  Nothing binds one while
-- the walk runs, so two goals that differ only in the variables minted since the walk
-- started ([wmMarks]) are judged alike, have the same goals below them and the same routes: the judged,
-- followed and route tables hold one entry for both (`walkGoalRenamed`, `routeWalkRecorded`).
--
-- An entry is keyed on the whole goal (`sameIfaceDecl` and `monoVecSameGiven`, in a
-- bucket named by `enteredGoalKey`) and on the fuel left after entering it.  What a walk does below
-- a goal depends on that goal, that fuel and its path, and the path only decides
-- cycles.  A recorded subtree cannot hide one: a goal X on a later path that the
-- subtree below G reaches also reaches G, so the first walk below G, with G on its
-- path, met G again and reported a cycle.  A subtree that raised an error is recorded
-- like any other: every error of a walk is reported at the walk's one site, so judging
-- the goal again could only repeat it.  The routes of a rejected program are never
-- emitted, so the route walk records what it built below a goal that was cut as well.
--
-- A walk whose fuel ran out is over (`wmStopped`): each step it takes after that is
-- `ReqStopped`.  A context that keeps growing its goal reaches a new goal at every
-- step, so no record of the goals already judged bounds its branches.
--
-- A solving walk (`residualPredsOf`, `goalResiduals`, superContextLeaves)
-- records the residuals below a goal (`wmSolved`).  Each such walk is run by one
-- function whose other arguments are fixed for the walk, so the goal and the fuel are
-- the whole key.  It records only a subtree whose residuals hold no type or effect
-- variable minted while solving it (`solvedReusably`), so a hit returns exactly what
-- solving again would.  The
-- prerequisite walk (`nestedRequireGoals`) records the goals it has followed
-- (`wmFollowed`).
public export data WalkMemo = WalkMemo {
  wmMarks : MintMarks,
  wmRoutes : Ref (OrdMap (List RouteWalkEntry)),
  wmJudged : Ref (OrdMap (List (IfaceRef, List Mono))),
  wmSolved : Ref (OrdMap (List SolvedGoalEntry)),
  wmFollowed : Ref (OrdMap (List (IfaceRef, List Mono))),
  wmStopped : Ref Bool,
}

-- The residuals a solving walk left below one goal, deduplicated (`dedupWalkGoals`).
public export data SolvedGoalEntry = SolvedGoalEntry {
  sgeIface : IfaceRef,
  sgeGoals : List Mono,
  sgeResiduals : List (IfaceRef, List Mono),
}

-- The routes the route walk built below one goal, with everything they were built
-- from: the prerequisites of the goal's selected instance [rweRow], or, where there is
-- none, the one dictionary of the goal as a super.
public export data RouteWalkEntry = RouteWalkEntry {
  rweIface : IfaceRef,
  rweGoals : List Mono,
  rweRow : Option ImplRow,
  rweEncl : String,
  rweScope : ScopeId,
  rweRoutes : List Route,
  -- what building [rweRoutes] noted below a destination's top level, replayed on a hit
  rweInner : Inner,
}

-- What entering a goal gives a walk.  A cycle carries the goal whose `requires` posed
-- the repeat and the repeated goal; running out of fuel carries the goal reached, and
-- every step the walk takes after that is stopped.
public export data ReqStep =
  | ReqOn ReqWalk
  | ReqCycle IfaceRef (List Mono) IfaceRef (List Mono)
  | ReqDeep IfaceRef (List Mono)
  | ReqStopped

-- ── the invocation summary's view (#3463) ─────────────────────────────────
-- What `types/effect_invocation.mdk` reads of a checked program, as the last
-- module `checkBodyImpl` checked saw it (the entry of a single drive):
-- every constructor it can name, from its own environment and from the
-- identity-keyed universe (so two same-spelled constructors both count), and
-- its variance and kind tables, its own declarations over everything it
-- imports.  Written once per module, right after its data environment is
-- built; a drive's caller reads it through `DriveOutputs` (`lastInvocationOps`).
public export data PublishedInvocationView =
  PublishedInvocationView (List PubScheme) (List (TabKey, List Polarity)) (List (TabKey, List Kind))

public export data InvocationView =
  InvocationView (List Scheme) (List (TabKey, List Polarity)) (List (TabKey, List Kind))

-- What an `InvocationView` is read out of (`invocationViewOf`): a module's data
-- environment as its check left it, or a view a served interface recorded.  A module
-- keeps the environment, not the view, because the view lists every constructor in
-- reach and a drive reads the entry's alone.
public export data InvocationBasis =
  | CheckedBasis (SpellingPop Scheme) (List (TabKey, List Polarity)) (List (TabKey, List Kind))
  | RecordedBasis InvocationView

-- The variables one signature binds: its row tails (and row-kinded type
-- arguments) and its authority binders, each name to one fresh cell shared by
-- every occurrence in that signature.  A binder is an authority only where
-- its written domain, an effect atom or an index names it; its domain is that
-- label's.  [svKinds] are the slot kinds of the constructor variables the signature
-- applies, where its interface or its constraints declare them.  [svAlias] is the use
-- of an alias whose right-hand side the scope is of, absent where the text read is the
-- signature's own.
public export data SigVars = SigVars {
  svRows : List (String, Ref Effvar),
  svAuths : List (String, Ref Authvar),
  svKinds : List (String, List Kind),
  svAlias : Option AliasUse,
}

-- An alias where it is used: its name, the place, the label of each of its `Authority`
-- parameters, the type each parameter is given, and the alias whose right-hand side the
-- use is in.  A report reads it; no judgment does.
public export data AliasUse = AliasUse {
  auName : String,
  auLoc : Option Loc,
  auLabels : List (String, EffLabel),
  auGiven : List (String, Ty),
  auWithin : Option AliasUse,
}

public export data ValueScheme = ValueScheme {
  vsScheme : Scheme,
  vsDeclared : Option CDeclared,
}

-- ebBuiltBy — the constructor that built the binding's value, known where an
--   as-pattern bound the name over that constructor's pattern (`x@(C ..)`),
--   with that as-pattern's binder.  Every other binding of a name has none, so
--   a shadowing one forgets it.
public export data EnvBinding = EnvBinding {
  ebValue : ValueScheme,
  ebMethodRow : Option MethodSchemeRow,
  ebStandalone : Option ValueScheme,
  ebBuiltBy : Option (BinderId, Ident),
}

-- ── environment ───────────────────────────────────────────────────────────
-- The type environment uses the shared `OrdMap` (support.ordmap): a persistent
-- String-keyed weight-balanced tree.  The env is looked up on EVERY variable
-- occurrence and carries the whole prelude + every imported module's public
-- bindings, so an assoc-list env made inference O(n^2); OrdMap gives O(log n)
-- lookup and structure-sharing inserts (the branching/backtracking inference env
-- stays valid).  Insert OVERWRITES on equal keys, matching the old assoc-list
-- "newest binding shadows older" semantics (prepend + first-match).
-- alphaLets (3rd field, EFFECTS WS-2 / E3 precision): same-function-body
-- `let`-bound (name, rhs) pairs in scope, seeded into α's known-prefix analysis
-- so an outer-body `let dest = "idp.example.com/page"` then `fetch dest` recovers
-- the literal prefix instead of collapsing to ⊤.  Intraprocedural ONLY —
-- accumulated as infer descends ELet/ELetGroup/block lets (PVar / single-clause
-- zero-arg only, mirroring α's own binding rule); read at the fill site via α's
-- initial lets.  A literal laundered through a helper stays ⊤ (spec §5
-- non-goal).  Sound: only turns over-rejections into acceptances.
-- The 4th field (`teIsLocal`) is a name→is-local channel — a FAITHFUL
-- lexical-scope carrier for "does this name currently denote a body-local
-- binding?", in place of a table reset at body entry.  It
-- is immutable and restored on inference return, so an out-of-scope local is
-- simply ABSENT — no stale entries, no lifetime management (the exact wish the
-- old `(name, schemeIds)` key worked around).  Only `extendLocalVar[s]` set it;
-- top-level / interface-method / ctor / SCC seeds use `extendVar[s]` and leave
-- it absent.  Read by `lookupLocalFlag` at the two `recordImplObligation` guards.
public export data TcEnv = TcEnv {
  teVars : OrdMap EnvBinding,
  teCtors : SpellingPop Scheme,
  teAlphaLets : List (String, AlphaBinder),
  teIsLocal : OrdMap Bool,
  teDyn : DynCtx,
}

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
--     "do requires a monad" at the block's span.  The one Ref in the record is
--     minted by the `EDoOrigin` arm and set by the first such report, so a later
--     mismatch in the same chain is plain; a nested chain mints its own.
--   dcCallee — while unifying one argument or result of an application, the
--     spelling of the application's head when that head is not a body-local
--     binder; a mismatch there can name a selectively imported head as the cause.
--   dcArgument — while unifying one argument of an application with the slot it
--     fills, or a part of one with the slot of that part (`ArgumentRead`).
--   dcBuilding — while reading an argument that builds a value against the type
--     its parameter declares: the application's head, as `dcCallee` has it, and
--     that type.
--   dcTupleCall — while applying a function to a tuple of as many elements as the
--     function takes arguments: the help and the edit for a call written `f(a, b)`,
--     which a mismatch there carries.
--   dcBlame — while a pattern meets the type of what it matches: where the part of
--     the pattern that a mismatch of two types comes from is written.
--   dcPins — inside a method body: the variables the body must leave free, and where
--     it fixed one.
--   dcMethodMismatch — while unifying an interface default body against its
--     declared type: a leaf mismatch names the method.
--   dcGroup — inside the inference of a top-level binding group: that group's
--     record.  Absent in a tail body and anywhere outside a group.
--   dcPerformSites — inside an impl method body whose signature charges an
--     effect variable only in a result index: each call there that runs a row
--     with a variable tail, with the call's span, newest first.  The body's
--     effect checks after inference name the call that ran the variable.  The
--     one Ref is minted per such body.
--   dcModule — the record of the module the walk is checking (or of the stamp
--     context the drain entered).
public export data DoCtx = DoCtx {
  doLoc : Loc,
  doDeferred : Bool,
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

-- One place a text authority still open was read as a whole path or program
-- label: the binding, the order, where, and whether the binding has a written
-- type, None until the scope the reading is in closes.  A place kept where
-- two qualifiers were equated is a reading once [wrAwaited] has taken its
-- domain's top (`readConfirmed`).  [wrWhy] is None for those; a text no
-- pattern holds where a path is compared, passed where a pattern is taken,
-- is kept the same way with the reason.
public export data WholeLabelRead = WholeLabelRead {
  wrFn : String,
  wrOrder : String,
  -- the label the variable's binder names, where it names one
  wrLabel : String,
  wrWhy : Option PathRefusal,
  wrLoc : Option Loc,
  wrDeclared : Option Bool,
  wrAwaited : Option (Ref Authvar),
}

-- One finding of the escape walk: the member, where it is reported, the
-- report, and the atoms its body performs beyond its signature's row.
public export data PendingEscape = PendingEscape {
  peMember : String,
  peLoc : Option Loc,
  peMessage : String,
  peExtras : List Atom,
}

-- The declared variables of one method body, by the id each is known by, and the span
-- of the first unification that fixed one or made it another's.  A variable bound to
-- one the body introduced is followed under the new id.  [pwRows] are the row
-- variables of an impl's head: a unification no other row can absorb fixes one of
-- them (`fixesHeadRow`, compiler/types/tc_unify.mdk), and the impl is refused for it
-- once its body is checked (`checkImplHeadRigidity`, compiler/types/tc_global.mdk).
public export data PinWatch = PinWatch {
  pwVars : Ref (List (Int, String)),
  pwRows : List (String, Ref Effvar),
  pwPins : Ref (List (String, Option Loc)),
}

-- [dcForcing]: the expression is evaluated while a top-level value is forced,
-- with no function around it.  [dcBody]: the body of the innermost function the
-- expression is in.
-- What is unified against the type a parameter declares: a whole argument, with its
-- application, the slot's type and the argument's, all of which a mismatch inside them
-- names; or a part of an argument that builds a value, before the argument has a type.
public export data ArgumentRead =
  | WholeArgument Expr Mono Mono
  | PartOfArgument Mono

public export data DynCtx = DynCtx {
  dcJoin : Option JoinContext,
  dcNonCovariant : Bool,
  dcDo : Option DoCtx,
  dcMethodMismatch : Option String,
  dcCallee : Option String,
  dcArgument : Option ArgumentRead,
  dcBuilding : Option (Option String, Mono),
  dcTupleCall : Option (String, Option (Loc, String)),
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
  dcTupleCall = None,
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

-- a constrained-function occurrence (`f` where `f : C a => …`): instantiate f's
-- scheme (the call's type), and record the routes ref + the instantiated
-- constraint monos so resolveDictApps can pick a dict route once the call's args
-- pin those monos.  funConstraintsRef[f] gives f's constraint tyvar ids, mapped
-- through the instantiation subst to this call's fresh vars.
-- ── dictionary-abstracted local bindings ─────────────────────────────────────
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

-- ── authority grants (EFFECTS-SEMANTICS §8) ──────────────────────────────────
-- A use of a binding whose scheme quantifies authorities receives, for each of
-- them, the authority inference solved at that use, so that the runtime can
-- confine a file path to what the program was granted.  The pipeline is the
-- dictionary one with a different payload: the marker gives every such use an
-- `EDictAt` identity (`mintGrantOnly` when the name takes no dictionary),
-- inference records the use's authority cells under that id (`inferGrantedAt`),
-- and `grantPass` applies the solved authorities as ordinary `List String`
-- terms.  A source binding takes one leading parameter per quantified authority,
-- after its dictionary parameters.  A parameterized file extern and an interface
-- method take them after their value arguments, which is why every use of one
-- is saturated: a method's leading arguments are the ones dispatch reads.
--
-- A source binding whose type names a bounded label beside a row variable it
-- quantifies takes a tail grant for the pair, after its authorities: what the
-- variable stands for at the call, of that label (EFFECTS-SEMANTICS §2.3).  Its id
-- is `tailGrantId`'s, which no authority variable has, so the binder tables and a
-- recursive use carry it as they carry an authority's.
--
-- An enclosing binder whose own parameter a grant forwards: a top-level or local
-- binding, or a method body (its parameter name and the ids it binds).
public export data GrantBinder =
  | TopGrantBinder String String
  | LocalGrantBinder String
  | BodyGrantBinder String (List Int)

-- One recorded use: its callee, the authority cells it instantiated (in grant
-- order), or, for a use inside the callee's own recursive group, the callee's
-- own quantified ids; the value arity after which a file extern
-- takes its grants; the binders enclosing the use, innermost first; and, for
-- each tail grant the callee takes after its authorities, the label and the row
-- the use instantiated that tail with.
public export data GrantOcc = GrantOcc {
  goCallee : String,
  goCells : List Authority,
  goRecIds : List Int,
  goTrailing : Option Int,
  goChain : List GrantBinder,
  goTails : List (String, EffRow),
}

-- An interface method that takes grants: the value arity its written type
-- spells, the binder names of its authorities in grant order, and the number of
-- tail grants that follow them.
public export data MethodGrant = MethodGrant {
  mgArity : Int,
  mgNames : List String,
  mgTails : Int,
}

-- What a use of a name denotes, for its grants: a source binding (grants lead its
-- arguments), a catalog file extern (grants follow its value arguments), or a
-- binding that takes none (any other extern).
public export data GrantCallee = SourceCallee | FileExternCallee | NoGrantCallee

public export data GrantState = GrantState {
  -- keyed by the use's evidence ordinal
  gsOccs : Ref (Map Int GrantOcc),
  -- the uses the marker identified for their grants alone
  gsGrantOnly : Ref (Map Int Unit),
  -- `mid|name` of a top-level binder, and a renamed local binder: the ids its
  -- scheme quantifies, in grant order
  gsTopIds : Ref (OrdMap (List Int)),
  gsLocalIds : Ref (OrdMap (List Int)),
  -- `iface word#method` of an interface method that takes grants
  gsMethods : Ref (OrdMap MethodGrant),
  -- a method body's scope ordinal: its grant binder
  gsBodies : Ref (Map Int GrantBinder),
  -- the scheme and authority substitution of the last value instantiation, with
  -- its row substitution, and of the last method candidate's
  gsLastInst : Ref (Option (Scheme, List (Int, Authority), List (Int, Ref Effvar))),
  gsLastMethodInst : Ref (Option (Scheme, List (Int, Authority), List (Int, Ref Effvar))),
  -- the authority variables no caller supplies: an existential a pattern opened,
  -- and an instance head's index inside the instance's method bodies
  gsSourceless : Ref (Map Int Unit),
  gsFresh : Ref Int,
  gsBounds : Ref (OrdMap (List (EffRow, List GrantBinder))),
  gsValueBounds : Ref (OrdMap (List (Mono, List GrantBinder))),
  gsPassingModule : Ref String,
  -- the rows of `gsValueBounds` that are the passing module's
  gsPassingValueBounds : Ref (OrdMap (List (Mono, List GrantBinder))),
  -- the sites of the passing module whose bound the pass has placed: of a value, of a body
  gsPlacedValues : Ref (OrdMap Unit),
  gsPlacedBodies : Ref (OrdMap Unit),
}

-- The key a top-level binder's grant ids are recorded under.
export
grantTopKey : String -> String -> String
grantTopKey mid n = "\{mid}|\{n}"

-- Record [ids] as the grant ids under [key], or delete its row when [ids] is empty:
-- no binder that takes no grant has a row.
export
setGrantIds : Ref (OrdMap (List Int)) -> (String, List Int) -> Unit
setGrantIds table (key, []) = table := omDelete key table.value
setGrantIds table (key, ids) = table := omInsert key ids table.value

-- The key an interface method's grants are recorded under.
export
methodGrantKey : String -> String -> String
methodGrantKey ifaceWord method = "\{ifaceWord}#\{method}"

-- The binder-name and grant state belong to the lineage (`Lineage`), so a row
-- outlives the drive that wrote it, and each table is kept by what its key is:
--   * each drive starts empty occurrence tables (`gsOccs`, `gsGrantOnly`).
--     A saved module restores the rows under its evidence ordinals;
--   * a variable id or scope ordinal the drive mints afresh (`lasQuantified`,
--     `gsSourceless`, `gsBodies`) and a module's file-bound site (`gsBounds`,
--     `gsValueBounds`) are cleared when the lineage starts (`graphLineageRun`); a
--     served module's sourceless ids and bounds come back with its trees;
--   * a name a module owns (`mid|name` in `gsTopIds`, a renamed local `x$mid$decl$k$lb`
--     in `lasBinders`, `lasRecOccs` and `gsLocalIds`, `mid::Iface#method` in
--     `gsMethods`) is minted again by every check of that module id, so each check
--     and each tree serve of the module replaces the row under every such key it
--     decides, deleting the rows it has none for (`setGrantIds`, `forgetLocalRows`
--     in `types/module_interface.mdk`).
-- The `gsLast*` and `gsPassing*` cells are set before each read.

-- How the constructors of one type disagree about a field: a constructor that
-- does not declare it, two that declare it at different (0-based,
-- declaration-order) positions, or two that declare it with different types.
public export data CtorFieldConflict =
  | CtorWithholds String
  | CtorSlotsDiffer String Int String Int
  | CtorTypesDiffer String Mono String Mono

-- ── §8 I7: The built-in classes, and why they are a closed enum ─────────────────
-- `DICT-SEMANTICS.md` §8 I7 (ratified 2026-08-10): *an OPERATOR's class, and a numeric
-- literal's class, are fixed by the language definition.  They are not resolved by
-- name, and no user declaration can capture them.*  The eight synthetic occurrences in
-- `compiler/types/typecheck.mdk` (the five operator handlers, `inferNumLitBare`, and the two `Num` gates)
-- have no AST node and no declaration site to read an origin from, so P1 (#1446) needs
-- a supply route for them that is neither invented nor user-writable.
--
-- the key is this enum, not a name, and that is the whole point.  The obvious route
-- — re-value the registered-interface table (`OrdMap Unit` → `OrdMap TyConOrigin`) and have the
-- operators read the origin they already gate on — was considered and REJECTED: that
-- table was written by the per-method registrar for every interface, prelude
-- or user, so a user `interface Num` would both satisfy the gate and SUPPLY the origin.
-- That is exactly the capture I7 qualification 4 forbids, reached through the gate.
-- With a four-constructor enum the capture is not merely unlikely, it is
-- UNREPRESENTABLE: there is no way to name a fifth built-in class, and the only
-- population path reads a PRELUDE declaration list (`seedBuiltinClasses`).
--
-- The member set is DERIVED from the synthetic sites, not chosen:
--   grep -n 'recordIfaceObligation B' compiler/types/typecheck.mdk   -- the 5 operators
-- plus `inferNumLitBare`'s direct `Num`.  `Num`/`Eq`/`Ord`/`Semigroup`, and no others —
-- `Display`/`Mappable`/… are ordinary interfaces reached only through a named method
-- occurrence, which is an I4 occurrence resolved by name and needs nothing from here.
public export data BuiltinClass = BNum | BEq | BOrd | BSemigroup

-- The four classes' identities AND their PRESENCE, read off the PRELUDE's own
-- `DInterface` declarations.  (Named `…Origins` until #1539; it carries the presence
-- half too now, so the name would have lied.)
--
-- Origin: plain `TyConOrigin` rather than `Option TyConOrigin` because
-- `OriginUnresolved` is the honest answer in both of the cases an `Option` would
-- distinguish — a prelude-free program (nothing declares the class, and nothing
-- implements it either, so any key answers the same) and a prelude whose declarations
-- this pass sees unstamped (the prelude-FLATTENED internal passes) — and in both the
-- impl side keys `TkBare` too, so writer and reader stay symmetric.  No sentinel, no
-- per-site decision about an empty origin (§8 I6.3).
--
-- presence is a separate field and cannot be derived from the origin (#1539).  The
-- second bullet above is exactly why: on the prelude-FLATTENED arms a PRESENT prelude
-- declares `Num` with `OriginUnresolved`, so `bcNum == OriginUnresolved` does NOT mean
-- "no prelude".  A gate that read the origin as a presence test would answer False with
-- the prelude loaded and switch every operator's obligation OFF — no golden would move,
-- because a check that stops firing moves no output, which `AGENTS.md` grades as a
-- severity INCREASE.  The two questions are independent; keep two fields.
public export data BuiltinClasses = BuiltinClasses {
  bcNum : TyConOrigin,  -- one field per BuiltinClass constructor; keep these two comments (#829)
  bcEq : TyConOrigin,
  bcOrd : TyConOrigin,
  bcSemigroup : TyConOrigin,
  bcNumPresent : Bool,
  bcEqPresent : Bool,
  bcOrdPresent : Bool,
  bcSemigroupPresent : Bool,  -- adding a member means adding a constructor AND two fields here
  bcPreludeSeeded : Bool,
}

-- One admitted declaration's answer at an occurrence, or the whole admitted set's:
-- the instance it selects (with the declaration and the parameter vector it was
-- selected at), no instance, or no answer.  A declaration has no answer when the
-- occurrence's type does not instantiate its own declared type (inference typed the
-- occurrence against one declaration of the set, chosen by scope order, so a
-- mismatch says which declaration came first, not which one is meant), when its
-- receiver has no head (rigid, or still ungrounded at quiescence), or when it has no
-- method row here; the set has none when two or more declarations select or any one
-- has no answer, since the declarations have then not been shown to agree
-- (SHADOW-SEMANTICS S2-DECL (d), (e)).  A set whose one selecting declaration
-- cannot be routed at the occurrence is unroutable (`routableSelection`).
public export data AdmittedAnswer =
  | Selects IfaceRef ImplRow (List Mono)
  | SelectsNothing
  | Undecided
  | Unroutable IfaceRef

-- A selected standalone value contributes its own forcing row and constraints.
-- Preparing a method candidate must not charge this alternate binding.
public export data SelectedValueOccurrence = SelectedValueOccurrence {
  svoScheme : Scheme,
  svoInstance : MethodTrackedInstantiation,
  svoDicts : ShadowDicts,
}

-- The scope an arm or a clause gives the existentials its pattern opened:
-- its body runs one level deeper, and the opened cells are raised to that
-- level, so a cell bound into anything the scope did not create — a clause
-- parameter, an enclosing binding's variable — is lowered by the ordinary
-- level discipline and found at the close.
public export data ExistentialScope = ExistentialScope (List (Ref Authvar)) Int

-- One record instantiation's substitution: its type params and its
-- authorities, applied together to any field on demand.
public export data RecordSubst =
  RecordSubst (List (Int, Mono)) (List (Int, Ref Effvar)) (List (Int, Authority))

-- One explicit description of a numeric-defaulting boundary.  Member and local-group
-- boundaries carry the just-exited HM level used by BOTH defaulting and ambiguity
-- rejection.  An SCC carries that level for ambiguity rejection while retaining its
-- legacy unrestricted SCC defaulting policy; method bodies carry their owned
-- inference level while retaining the body-local surviving-channel rule.
-- These four policies preserve the existing candidate sets while making the
-- outliving channels named data instead of positional arguments:
--   * member: roots in one member, excluding its arguments; a root its type does
--     not mention is handed to the enclosing boundary (`handOffNumVars`);
--   * group (a where component): none; every root outside the arrows of its
--     members' types is handed to the enclosing boundary, as is a variable of a goal
--     that one member's type has and another's lacks (`handOffPartialVars`);
--   * SCC: the group rule plus the existing per-member fallback;
--   * body-local: roots absent from the boundary's explicit surviving-channel set.
public export data NumBoundaryDisposition =
  | NumBoundaryOwnedMember Int
  | NumBoundaryOwnedGroup Int
  | NumBoundaryOwnedScc Int
  | NumBoundaryOwnedMethodBody Int

public export data NumBoundary = NumBoundary {
  nbDisposition : NumBoundaryDisposition,
  nbMembers : List Mono,
  nbSurvivingIds : OrdMap Unit,
  nbDefaultObls : List UObligation,
  nbAmbiguityObls : List UObligation,
  nbGuard : NumGuard,
}

-- What D3 clause 3 reads at one boundary: the goals it tests, the variables the
-- boundary holds for every instantiation, and, at a member or group, the level
-- below which a goal variable is an enclosing binder's.  Such a variable is held
-- too, seeds D3 clause 2's connection (`tiedSurvivors`), and is left out of this
-- boundary's ambiguity registration.
public export data NumGuard = NumGuard {
  ngGoals : List UObligation,
  ngRigidIds : OrdMap Unit,
  ngOuterBelow : Option Int,
}

-- D3 clause 3 at work over one boundary.  Its goals are taken once, before the
-- first candidate is grounded, so the outcome does not depend on candidate order.
public export data ArmedGuard = ArmedGuard {
  agWindow : GoalWindow,
  agRigidIds : OrdMap Unit,
  agOuterBelow : Option Int,
  agWithheld : Ref (List Mono),
}

-- ── scope-aware arg-position prepass (emit path; D3a shadow guard) ───────────
-- The three name sets carried through the scope-threaded rewrite (rp = return-
-- position methods, dn = constrained-fn dict names, an = arg-position methods).
-- #2189: rp/dn/an are OrdMap-backed SETS, not `List String` scanned by
-- `contains` — the same treatment bound already gets below, and for the same
-- reason: they grow with the program while the rewrite visits every EVar.
-- The fourth field is called once per `EDictAt` the rewrite mints, with the callee
-- name and the minted evidence id; `noDictHook` for every marker except the
-- schedule's group-recursive one, which pushes the application's goal from it.
-- The fifth field answers whether a use of a name that takes no dictionary
-- needs a grant identity (`mintGrantOnly`).
public export data ArgRw =
  ArgRw (String -> Bool) (OrdMap Unit) (String -> Bool) (String -> EvId -> Unit) (String -> Bool)

public export data MethodTemplateGivenResult =
  | MethodTemplateGivenNone
  | MethodTemplateGivenOne GivenEntry
  | MethodTemplateGivenMany

-- a user impl, reduced to what coherence needs: iface + head-arg monos (fresh
-- vars).
-- CohImpl iface head-tys ownerModuleId headLoc.  The 3rd field is the id of the
-- module that PHYSICALLY declares this impl, which names BOTH modules in a cross-module conflict.  The 4th is the span of
-- the impl's head type constructor (#414), so a conflict can point AT an impl instead
-- of fabricating a file-start caret; `None` for a synthesized impl with no source
-- span (e.g. desugar's `deriving` lowering, which builds `tyConUnresolved tyName None`).
--
-- The 1st field is an `IfaceRef` — the interface's SPELLING plus its
-- I4 identity — not a bare `String`.  It was a bare `String` compared with
-- `if1 == if2` until this unit, which is why two UNRELATED modules that each
-- declared their own interface spelled `Same` and each impl'd it at a shared head
-- were reported as conflicting (#1438's coherence reach; the false reject is
-- pinned, pre-fix, at `test/must_fail_fixtures/1438-*`).  See `cohSameIface` for
-- WHICH identity predicate is correct here and why the other one is a severity
-- increase.
public export data CohImpl = CohImpl IfaceRef (List Mono) String (Option Loc)

-- ── shared one-sided matcher core ────────────────────────────────
-- cohSubsumes (Mono-space), tySubsumes (AST-space) and matchTyMono (AST head-
-- pattern vs Mono) are the SAME one-sided, consistency-enforcing structural match
-- in three node spaces: only the GENERAL side's vars bind, a var bound twice must
-- be CONSISTENT (its two specific bindings structurally equal), and effect rows
-- are ignored for coherence/ranking (§7's single-meaning law).  Impl-goal
-- matching supplies matchEqMono instead, because repeated variables are full
-- typing equations, including rows and authorities.  The frontends differ in (a) how
-- a node is destructured into a var / children / leaf and (b) the specific-side
-- equality used for the consistency check.  [matchOneSided] is that shared core:
-- it walks a worklist of (general, specific) pairs, threads a key→specific subst,
-- and returns it (None on a head-mismatch OR an inconsistent re-bind).  The Bool
-- frontends are `isSome ∘ matchOneSided`; matchTyMono returns the subst itself.
-- Enforcing consistency HERE is what makes matchTyMono a genuine SUBSTITUTION
-- (DICT-SEMANTICS §3 inst): an `xs ++ ys` combine would accept an inconsistent
-- non-linear-head match (e.g. `Get (Box a) a` vs `Get (Box Int) Bool`) and so
-- could false-match and select the wrong impl's requires.  cohOverlap is NOT a
-- frontend of this core — it is two-sided unification (both sides' vars bind), the
-- coherence-overlap check, and stays separate.
--   MVar k   — the general node is a variable keyed [k]; bind/consistency-check it.
--   MKids ps — heads agree; recurse on these (general, specific) child pairs.
--   MOk      — leaf success (matching TCons, or two effect rows).
--   MFail    — head mismatch (no match).
public export data MStep k g s = MVar k | MKids (List (g, s)) | MOk | MFail

-- ── F-3d (#614/#311): the declaration-time sweep is CLASSIFIED, not deleted ──
-- DICT-SEMANTICS §6.1 choice-point 2 commits to condition **(c)** — per-goal unique
-- ⊑-minimum — and licenses at most a WARNING at declaration time on (a)-violations
-- ("An implementation MAY additionally warn at declaration time on (a)-violations as
-- an early diagnostic, but acceptance is per-goal").  So the (a) sweep is demoted.
--
-- BUT the mutual-subsumption arm of `cohClassify` (tc_global) is NOT (a).  It is
-- STRICTLY STRONGER, and the extra strength is exactly the class C1 requires rejecting
-- — so demoting the whole arm would have widened acceptance past the spec, silently.
-- §11's C1 row states the strength (the sweep passes a pair only when one head is
-- `cohStrictlyMoreSpecific` than the other, so mutually-subsuming heads are rejected —
-- closing, in the implementation, the ladder hole §6.1.2's records), and §6.1.2 states why it matters: two **α-equal** heads are mutually ⊑,
-- hence **⊑-COMPARABLE**, hence they SATISFY (a) — while §6 C1 rejects them outright
-- ("so are α-equal duplicate heads (mutually ⊑, hence **two** ⊑-minimal elements,
-- not one)").  **(a) ⇏ (c).**  Demoting an (a)-violation is what the spec licenses;
-- demoting a C1 violation is not, and nothing downstream would catch it — F-3c's
-- goal-site reject cannot see this class either, because `entryCovers` is
-- `tyHeadEqV || tyStrictlyMoreSpecificV`, so two equal heads cover each other,
-- `findMostSpecificEntry` returns `Some`, and `reportAmbiguousOverlap` never runs
-- (that function's own says so: "Only ⊑-INCOMPARABLE OVERLAP lands here").
--
-- Hence the two classes, split on mutual subsumption:
--
--   HARD (`CohScan`'s first field, still `T-CONFLICTING-IMPL`) — the two heads are
--     mutually ⊑, i.e. α-equal up to renaming.  A §6 C1 violation at every goal that
--     matches them, and NO third impl can rank the pair.  Unchanged behaviour:
--     `test/typecheck_error_fixtures/{dup_impl,overlapping_impls}.mdk`,
--     `test/check_json_fixtures/conflicting_impl_duplicate.mdk`,
--     `test/dict_fixtures/s6-c1-duplicate-heads-rejected.mdk` and
--     `test/run_check_agreement_fixtures/p0_1_overlapping_impls.mdk` all still reject.
--     Strictly, (c) is per-GOAL, so a duplicate pair no goal ever poses is legal
--     under it; this site is goal-blind and keeps over-rejecting there exactly as it
--     did before F-3d.  That residue is deliberately UNCHANGED — F-3d is a widening
--     and this is the one place it declines to widen, because the widening would be
--     into a class nothing else rejects.
--
--   SOFT (`CohScan`'s second field, the new `W-INCOMPARABLE-IMPLS`) — the two heads
--     are ⊑-INCOMPARABLE.  A condition-(a) violation ALONE.  (c) may well accept the
--     program: the §6.1 separating case adds a third impl that is ⊑ both, and at the
--     goal that third impl is the unique minimum.  Acceptance now belongs to the
--     goal-site `min⊑` reject (F-3c / #1155), which is a HARD error at a closed goal.
--     That reject sees a pair only in a module whose scope holds both impls.  A pair
--     whose two modules do not import each other is in no such module's scope unless
--     a third imports both, and each of the two commits its own open goals to its own
--     impl; that pair is HARD (DICT-SEMANTICS §8 I5.4, `cohUnrelated`).
--
-- the scan now collects one of each class, not "the first conflict".  Returning a
-- single classified verdict would have made a soft pair found first HIDE a hard pair
-- found later — an error → nothing transition, i.e. the loud-to-silent regression
-- this whole stage is gated on not committing.  `cohScanDone` stops the sweep once
-- both slots are filled, so the clean-program cost (the only cost paid on a compile
-- that succeeds) is byte-for-byte the old full O(pairs) scan.
--
-- #414: each payload is the message PLUS the span to blame — the scan runs over a
-- `reverseL`-ed list, so the outer element `e1` is the LATER-declared impl of the
-- pair, which is also the head the message names FIRST.  Blaming it keeps caret and
-- wording consistent.  The two cross-module pushes deliberately drop the span (see
-- `globalCoherenceConflict`) — a span is only useful to a consumer that files the
-- diagnostic against the span's OWN file, which today only the single-file
-- `checkCoherence` path does.
public export data CohScan =
  CohScan (Option (String, Option Loc)) (Option (String, Option Loc))

-- Which sweep is running, threaded as a value instead of inferred from
-- the module ids, which say nothing about it (`cohSoftInScope`).
-- The whole-graph sweep carries `deReach` (module id to its transitive imports):
-- an incomparable pair is an error there when neither module reaches the other
-- (DICT-SEMANTICS §8 I5.4).
-- Not an `Option`: the per-module sweep is a different sweep, not a missing table.
-- lint-disable-next-line rule-clone-type
public export data CohSweep =
  | CohSweepOwn
  | CohSweepGlobal (OrdMap (OrdMap Unit))

-- ── TYPECHECK-AUDIT C7: canonical-impl-key registry ────────────────────────
-- One entry per USER impl (regardless of `requires`): the methods it defines (to
-- match a method site), its head tycon (to detect a head-tag collision), its
-- head-arg type pattern (matched against the site's concrete result mono), and its
-- canonical impl key.
-- The route normally keeps the bare head tycon (the established head-tag dispatch
-- the native Core-IR/LLVM backend keys symbols by); it is UPGRADED to the full
-- canonical key ONLY when two impls share that head tycon for the method (the C7
-- case, e.g. Pair Int Bool vs Pair Bool Int).  This keeps every single-impl-per-head
-- site — i.e. all existing code and the native backend — byte-identical, while
-- letting eval's narrowMethod pick the right VTypedImpl by its key field when the
-- heads genuinely collide.
-- #203: the last three fields (iface, full impl type-args, requires) were added so
-- this ALL-impls registry (every user impl, requires-bearing or not) can serve as the
-- single most-specific-wins selector for EVERY resolution position (§6 uniform
-- resolution).  ImplBuckets OMITS no-requires impls, so it cannot see the specific
-- `List Int` sibling next to a general `List a`; KeyBuckets carries every impl plus its
-- requires, so `ieSelectRowByIface` / `ieSelectRowByMethod` return the min⊑ winner's OWN
-- requires ([] for a no-requires specific impl — never the general sibling's).
-- #1128 (F-3b): the trailing Int is the entry's DECLARATION INDEX — its position in
-- the flat, forward-ordered entry list this table was built from.  It exists for one
-- reason: a fully-general `impl C a` has NO head tycon, so it buckets under
-- `noneHeadTag` rather than beside its concrete siblings, and every goal-head lookup
-- must now UNION two buckets.  A bare `bucketOf tag ++ bucketOf noneHeadTag` would
-- make "concrete always first" the tie-break `pickMostSpecificEntry` falls back on
-- when no unique min⊑ exists — i.e. an arbitrary internal constant, invisible to the
-- declaration-order permutation differential (which permutes SOURCE order and leaves
-- bucket order untouched, so both permutations agree and the row passes either way).
-- With the index the union is a stable merge on declaration order, which is the
-- tie-break `compiler/types/typecheck.mdk` already documents AND the one that gate can see.
-- The second field is the entry's PROJECTED HEAD, not its head tycon NAME:
-- `keyEntryOfRow` computes a `HeadKey`, and keeping it lets this registry
-- be keyed by the head's IDENTITY instead of its spelling, so two same-named
-- types declared in two modules do not share a bucket.
--
-- The projected head field remains a bare-name bucket key.  Live route producers
-- may choose that short word or the impl's canonical key; eval and both emitters
-- accept both aliases.  Re-keying this table by identity is still a separate change.
public export data KeyEntry =
  KeyEntry (List String) (Option HeadKey) Ty String String (List Ty) (List Require) Int

-- Caller-supplied policy for the UNDETERMINED arm of routeOf (the constraint var is
-- pinned by NEITHER an argument nor the result).  KeepNone (the nested element-dict
-- recursion) keeps the existing RNone; CountImpls iface (a TOP-LEVEL
-- constrained-call site) routes by the instances of [iface] the goal can still reach
-- (`routeUndeterminedTop`).  A VARIANT (not a
-- callback) so a nested element-position caller STRUCTURALLY cannot
-- raise T-AMBIGUOUS-INSTANCE — the type forbids it, so a blanket RNone→RKey can never
-- corrupt element-dict routing (the fear the three variants were "kept SEPARATE" for).
-- CommitSuper (a dictionary's super segment, `superRouteAt`) commits the instance the
-- checker's super judgment selects for the goal (`committedSuperRoute`).
-- lint-disable-next-line rule-clone-type
public export data Undetermined = KeepNone | CountImpls IfaceRef | CommitSuper

-- The SiteKind-parametrized entailment core.  ONE `assum → inst → fallback`
-- ladder that both the genuine return-position method resolver (`resolveSite`, EKReturn)
-- and the nested/top constrained-call router (`routeOfD`, EKNestedTop) route through.
-- Returns `(primary route, element-dict route list)`.  Genuine sites carry their element
-- routes in the SEPARATE implRef (primary is `RKey key []`), so `snd` is non-empty and
-- the adapter stamps it into implRef; nested/top PACK their `requires` into the primary
-- RKey (byte-identical to the pre-S3b `routeOfD`) and leave `snd` empty.
--   * assum: every kind reads the given that states its goal (`givenFor`).  EKReturn routes
--     RDictFwd when the method is return-position (name∈rpNames), else RDict; the others
--     route RDict.
--   * inst: EKReturn selects one row for its canonical key and element routes;
--     EKNestedTop stamps the
--     canonical key of the min⊑ winner + `argImplRequiresRoutesForRow`-packed requires (under
--     the shared W2 measure, `reqWalkEnter`).
--   * fallback: EKReturn → RNone; EKNestedTop → the caller-supplied `Undetermined` policy.
-- Arg-position + operator sites are wired in (EKArg / EKOp below).
public export data EntailKind =
  -- return-position method site: the method's full (un-stripped) mono (for
  -- ifaceParamMonos), and whether the method is return-position.
  | EKReturn Mono Bool
  -- Numeric return sites carry the producer's fixed class predicate.  The method
  -- name remains separate because the route-word collision ABI is method-keyed.
  | EKNumReturn ClassPredicate Mono Bool (Option Loc)
  -- nested-element / top-level constrained call: iface, undetermined policy, and the
  -- `requires` walk that reached this goal (`ReqWalk`, the shared measure; `reqWalkStart`
  -- at a seed site).  See `argImplRequiresRoutesForRow`.
  -- The predicate's goal args PAST arg 0.  Arg 0 stays in `entail`'s
  -- own [m] (it keys assum and supplies the head tag), so this field holds only the
  -- TAIL — storing the whole vector would duplicate arg 0 and let the two copies
  -- drift.  `[]` at every caller with no vector to offer, which is the singleton.
  -- Same pattern as EKReturn/EKArg carrying the fullMono only THEY need.
  | EKNestedTop IfaceRef Undetermined ReqWalk (List Mono)
  -- Arg-position stamp (resolveArgStamp).  assum →
  -- RDict (never RDictFwd; arg-position); inst = same canonical
  -- RKey primary as EKReturn but element routes via argImplDictRoutesForEncl keyed on
  -- the (default-reduced) method; fallback = RNone (the load-bearing do-nothing arm).
  -- #609: also carries the method's full occurrence mono, so this kind can recover
  -- the interface's whole param vector (ifaceParamMonos) exactly as EKReturn does.
  -- Without it the arm could only ever see arg 0, and the arg-position leg is the
  -- one an ordinary `ix 1 'x'` call takes.  The list is the site's `SKArg`
  -- omitted-typaram variables (`occurrenceParamMonos`).
  | EKArg Mono (List (String, Mono))
  -- Operator site (resolveOpSite), with whether it is binary.  Its goal is the operator's
  -- built-in class at the operand's type.  inst = stampOpRouteVal (builtin head → RNone, else RKey with reqs PACKED in — no
  -- separate implRef); fallback = RNone.  Both do-nothing arms preserved by the adapter's
  -- RNone guard (op-site refs are always Ref RNone-seeded — parser/desugar).
  | EKOp Bool
  -- Arithmetic operator site with the producer's exact prelude Num predicate.
  -- Selection and assumption lookup use this identity and its complete args;
  -- the method name remains separate for the route-word ABI.
  | EKPredicateOp Bool ClassPredicate

-- ── Error-path B4: missing-impl dispatch-obligation check ──────────────────
-- The `No impl of … for …` reject.  For each recorded interface-method occurrence, recover the types the
-- interface params resolved to at this site (dispatchMonosOf), and — ONLY when
-- they are all CONCRETE (a resolved head tycon, no remaining polymorphic var, so
-- a constrained-generic `Ord a =>` site whose receiver is still `a` is correctly
-- deferred to the caller) — verify the program declares a matching impl.  None →
-- `No impl of <iface> for <args>`.  An impl block (even one defaulting every
-- method to its interface default body) creates a head entry, so a default-method
-- call on a type WITH an impl is satisfied; a default-method call on a type with
-- NO impl is rejected — both matching the oracle.
-- The KEYED impl universe consumed by the obligation checkers below: the impl
-- env's two interface-keyed buckets, concrete-head impls keyed "iface|tag" and
-- HEADLESS-receiver impls keyed by iface (matched against ANY receiver), under the
-- env's scope.  It is a view of the env (`ieUniverse`), not a second table, so the
-- obligation check and the selector read the same rows.
-- Both buckets are IDENTITY-KEYED registries.  What each
-- key carries, and what it deliberately does NOT:
--   * the INTERFACE half is an IDENTITY key on both the writer and every reader
--     `tabKeyOf NsIface` over the occurrence's `TyConOrigin`, see
--     `oblIfaceKey`.  An impl that HAS an identity is additionally indexed under its
--     bare spelling, for goals that cannot supply one: see `oblIfaceKeys`.
--   * the RECEIVER-HEAD half is the `TabKey` inside the `HeadKey` that
--     `headTyconTy` projected, so it carries the head's declaring module
--     wherever the pipeline has one (module path) and lands in `TkBare`
--     wherever it does not (flat path, while #1115 is open).
-- `MultiRegistry` rather than `Registry (List …)`: these buckets are explicitly
-- COMMUTATIVE — every impl ever added is kept, none can be lost to arrival
-- order — which is the invariant the ratchet asks a cross-module table to
-- declare.  `ieIndexRows` files them so that within one bucket
-- the FORWARD declaration order is semantic (`findMatchingImplReqsU`).
public export data ImplUniverse =
  ImplUniverse ImplScope (MultiRegistry ImplRow) (MultiRegistry ImplRow)

-- What an undetermined goal's counted candidates decide (DICT-SEMANTICS §3, §4.2
-- OD3).  None leaves the goal no instance.  One is the instance.  So is one that
-- matches the goal as it stands and is ⊑ every other candidate: min⊑ selects it,
-- and no binding of the goal's variables can make another instance more specific.
-- Anything else is ambiguous.
public export data GoalReach = ReachNone | ReachOne ImplRow | ReachMany

-- A goal a boundary held for a live root, kept for the drain: its module, the binding
-- its verdict is reported for, and the verdict it waits for.
public export data LiveGoal = LiveGoal {
  lgModule : String,
  lgBinding : Int,
  lgVerdict : HeldVerdict,
  lgGoal : UObligation,
}

-- The verdict a held goal waits for: whether it is determined, with its boundary's rigid
-- variables less the live ones and its boundary's window (`undeterminedVectorVerdict`),
-- or whether the context a binder wrote gives it (`judgeWrittenGoal`).
public export data HeldVerdict =
  | HeldUndetermined (OrdMap Unit) GoalWindow
  | HeldWritten WrittenContext

-- A boundary's goals by position in the window, and the positions of the goals on
-- each free variable, so a commit is tested against the siblings that share a
-- variable it binds rather than against the whole window.  An entry may be stale
-- after a commit re-files a goal; a stale entry costs one test and nothing else.
-- `gwPredsByVar` files the first goal of each predicate alone, and one goal of those with
-- open rows or authorities whose types are alike but for them, for a test whose verdict on
-- a goal depends neither on the scope that poses it nor on such an index.
public export data GoalWindow = GoalWindow {
  gwGoals : List (Int, UObligation),
  gwByIndex : Map Int UObligation,
  gwByVar : Ref (Map Int (Map Int Unit)),
  gwPredsByVar : Ref (Map Int (Map Int Unit)),
}

-- Who wrote a context: a member's signature, a method's (with the words that name its
-- body, and its declared type), or an expression annotation (with the scope it stands in,
-- whose givens are not the annotation's to give).
public export data DeclaringBinder =
  | DeclaredBySignature
  | DeclaredByMethod String Ty
  | DeclaredByAnnotation ScopeId

-- What a binder's written type gives its body, for `checkWrittenContext`.
public export data WrittenContext = WrittenContext {
  wcBinder : DeclaringBinder,
  -- the member, its type and its variables, one entry per type the binder writes
  wcVarMaps : List (String, Ty, List (String, Mono)),
  -- the variables the type quantifies; a predicate over one is this binder's to give
  wcVars : OrdMap Unit,
  -- every variable the body's caller chooses, an impl head's included
  wcRigid : OrdMap Unit,
  -- the givens the body's scope does not hold yet
  wcGivens : List PredicateSlot,
  -- the goals another check of the body reports
  wcReported : IfaceRef -> List Mono -> Bool,
}

-- A goal over a written context's variables that its binder closed over while another of
-- the goal's variables was open.  The variables an annotation declares are its own only
-- while they stand: when the annotated expression does not generalize, its uses can
-- bind them.  [hwFrozen] is the goal and its context with those variables replaced by
-- ones nothing can bind.
public export data HeldWrittenGoal = HeldWrittenGoal {
  hwContext : WrittenContext,
  hwGoal : UObligation,
  hwFrozen : Option (WrittenContext, UObligation),
}

-- A goal of an annotated expression that a predicate of the annotation's context has the
-- types of, while it did not have its rows and authorities when the annotation was checked:
-- the boundaries around it solve those.
public export data AnnotatedGoal = AnnotatedGoal {
  agContext : WrittenContext,
  agGoal : UObligation,
}

-- A super goal a goal's construction builds, entered on the walk that reached the goal.
public export data SuperGoalEntry = SuperGoalEntry {
  sgWalk : ReqWalk,
  sgIface : IfaceRef,
  sgArgs : List Mono,
}

public export data ScopedImplMethod = ScopedImplMethod {
  simMethod : ImplMethod,
  simScope : ScopeId,
}

-- Which kind of method body `inferMethodBody` is checking.  An impl body answers
-- for one instance head, in the scope `scopeImplMethods` minted for it beside its
-- siblings.  A default body is inferred once, for every instance that inherits
-- it, in a scope of its own where the receiver is a given.  The kind is not an
-- optional site: each differing step names the case it serves.
-- lint-disable-next-line rule-clone-type
public export data MethodBodyKind = ImplBody ImplBodySite | DefaultBody

-- An expression whose file bound waits for a row to be settled, with the scope
-- it was met in.  [FunctionInSlot] is a function-valued expression, the type it is
-- used at and its own; [CalledAtRow] is a callee, the row of the arrow it
-- is applied at, and whether the call is made while a top-level value is forced
-- (`dcForcing`); [FunctionBody] is the body of a function of so many parameters and
-- the function's type; [ForcedBody] is the body of a top-level value and
-- the row forcing it performs; [InstanceOf] is a name, its scheme's body and the
-- type it is used at; [ComposedOf] is a composition, its two functions' types and
-- its own.  [PackedFlow] is no expression's bound but a type flowing from [Mono] to
-- [Mono], upper first, that may change the bound of a function inside a container.
public export data FileBoundCandidate =
  | FunctionInSlot Expr Mono Mono ScopeId
  | InstanceOf Expr Mono Mono ScopeId
  | ComposedOf Expr (List Mono) Mono ScopeId
  | CalledAtRow Expr EffRow ScopeId Bool
  | FunctionBody Expr Int Mono ScopeId
  | ForcedBody Expr EffRow ScopeId
  | PackedFlow (Option Loc) Mono Mono

-- A call made inside a function's body: the callee, the row of the arrow it is
-- applied at, the scope the call was met in, and the body.
public export data OwnCall = OwnCall Expr EffRow ScopeId Expr

-- What an instance head settles for the goal it was selected for.  [HeadHolds]
-- carries the head's variables as the goal gives them, type and row variables
-- alike.  [HeadRowsDiffer] is a head that has the goal's shape and writes
-- another effect row.
public export data HeadScope =
  | HeadHolds (List (String, Mono))
  | HeadShapeDiffers
  | HeadRowsDiffer

-- What a walk over a selected instance is for.  [JudgesHead] is the checker's
-- walk: every row and authority of its goal is settled, so it holds the
-- instance to them and reports a difference.  [ReadsHead] is a walk run for a
-- residual (a binder's context, an impl head's): the goal's rows are the
-- binder's still, to be quantified or solved, so it reads the instance's
-- prerequisites under the shape match and leaves the verdict to the checker.
public export data HeadUse = JudgesHead | ReadsHead

-- What a goal's qualifiers owe the type its evidence was built at, one per
-- position where either side is qualified.  [QualifierTop] is a qualifier
-- facing an unqualified type, which is the type at its domain's top;
-- [QualifierSame] is two qualifiers at one position.
public export data QualifierDebt =
  | QualifierTop Authority
  | QualifierSame Authority Authority

-- One open effect scope: the file-value channel as it stood at the open, and
-- the length of each obligation channel then and of the goals held for a written context,
-- so the close reads the goals the scope recorded.
public export data OpenEffectScope = OpenEffectScope {
  oesFlows : (List (Option Loc, Mono, Mono), Int),
  oesImplObls : Int,
  oesObls : Int,
  oesHeld : Int,
}

-- An impl body's site.  [ibImplTvMap] and [ibHeadSig] are the head's scope: its
-- type variables, and its row variables and authority binders.
public export data ImplBodySite = ImplBodySite {
  ibImplTvMap : List (String, Mono),
  ibHeadSig : SigVars,
  ibHeadMonos : List Mono,
  ibRequires : List Require,
  ibScope : ScopeId,
}

-- The declared method type instantiated for one body.
--   * [mbiSurvivors]: the caller-owned type variables W3 requires to survive the
--     body: the non-head variables of an impl body, every signature variable of a
--     default body (the default must be parametric in the receiver too).
--   * [mbiNamedVars]: each signature variable name's mono (an impl body maps its
--     interface params to the head monos), which the method-level dictionary givens
--     are published over and the head-prerequisite verdict is read against.
--   * [mbiSigVars]: the signature's row variables and authority binders, which its
--     `=>` context is read under as its body was.
--   * [mbiCheckedForce]: read where the body's own forcing row is checked.  An impl
--     body elaborates its written leading row again at that point, so a row naming
--     several tail variables gets a join cell of its own there.
public export data MethodBodyInstance = MethodBodyInstance {
  mbiExpected : Mono,
  mbiContractForce : EffRow,
  mbiCheckedForce : Unit -> EffRow,
  mbiSigVars : SigVars,
  mbiSurvivors : List (String, Mono),
  mbiDeclared : List (String, Mono),
  mbiNamedVars : List (String, Mono),
}

-- What checking a body against its declared type reports to the steps after it.
-- [mbcLaundered] reads, once the body's goals are settled, the atoms its arrows took into
-- a declared row.  [mbcPerformedAt] is the span of the call that ran an effect variable,
-- in a body that collects them (`dcPerformSites`).
public export data MethodBodyCheck = MethodBodyCheck {
  mbcLaundered : Unit -> List Atom,
  mbcEagerIndexed : List String,
  mbcPerformedAt : Option Loc,
}

-- W3-inst (DICT-SEMANTICS §3): an impl head's type variables are the instance's
-- quantifiers, and its bodies are checked against them as a signature's body is
-- against its own.  Each head variable's union-find root while it is still a
-- variable; a variable already fixed to a constructed type is absent.  A head
-- variable in an `Effect`-kinded slot is related to a row by the first body
-- that builds or matches the type, and it is still a variable while that row
-- has no atoms and an unbound tail.  The two sorts count their ids separately,
-- so a root carries its sort.
-- lint-disable-next-line rule-clone-type
public export data HeadVarRoot = TypeVarRoot Int | RowVarRoot Int deriving (Eq)

-- The rows and the authorities that a declaration names, by id.
public export data DeclaredIndices = DeclaredIndices {
  dxRows : Map Int Unit,
  dxAuths : Map Int Unit,
}

-- [smDeclaredVars]: every variable the member's declared type leaves to a caller,
-- under its written name: a type variable, a row (`TEff`) or an authority
-- (`TAuth`).
public export data ScopedMember = ScopedMember {
  smName : String,
  smMono : Mono,
  smOwned : BindingSummary,
  smDeclared : Ref DeclaredIndices,
  smDeclaredVars : Ref (List (String, Mono)),
  smSigned : Ref Bool,
  smRecursive : Ref (Option EnvBinding),
  smForce : Option EffRow,
  smForceBound : Ref (Option EffRow),
  smScope : ScopeId,
}

-- A signed member's `=>` context at the instance its body is checked against.
-- [crSigVars] is that instance's table: the context is read under the variables
-- the signature's body was.
public export data ConstraintReg = ConstraintReg {
  crName : String,
  crScope : ScopeId,
  crSigVars : SigVars,
  crIfaceMonos : List (IfaceRef, List Mono),
  crArgVecs : List (List Mono),
}

public export data ScopedScheme = ScopedScheme {
  ssName : String,
  ssScheme : Scheme,
  ssScope : ScopeId,
}

-- What a binding's scheme does with the authorities of its type.
public export data BindingRole =
  -- an unsigned binding that generalizes: it quantifies them
  | RoleQuantifies
  -- one the value restriction keeps monomorphic: they are the enclosing
  -- scope's, which bounds them at its uses
  | RoleMonomorphic
  -- a signed binding: it publishes its signature, whose universals are rigid
  -- in its own scope and never leave it
  | RoleDeclared

-- Import selection precedes the ordinary environment's last-write overlay.
-- A name can export both a method and a standalone. Preserve both schemes and
-- their shared cells; neither spelling nor type shape identifies the supplier.
public export data ModuleBindings = ModuleBindings {
  mbSchemes : List (String, Scheme),
  -- Only standalone definitions owned by this module, before method overlays.
  mbStandaloneSchemes : OrdMap Scheme,
  -- What each interface method's scheme requires of a use, by `methodContextKey`: the
  -- interface's own predicate, and the method's context.
  mbMethodContexts : OrdMap (List VecObl),
}

-- [xbExtern]: the binding is a foreign declaration, which takes no grant ahead of
-- its arguments however its scheme reads.
public export data ExportBinding = ExportBinding {
  xbScheme : Scheme,
  xbStandalone : Option Scheme,
  xbExtern : Bool,
  xbDictionary : Bool,
}

-- A local binder as the hover table keeps it: [lbContext] is the predicates its
-- scheme generalized over, empty for a binder that generalizes nothing.
public export data LocalBinder = LocalBinder {
  lbName : String,
  lbLoc : Option Loc,
  lbMono : Mono,
  lbContext : List VecObl,
}

public export data ModuleSeed = ModuleSeed {
  msSchemes : List (String, Scheme),
  msImportedValues : OrdMap Scheme,
  -- every value name an import of the module supplies
  msImportedNames : OrdMap Unit,
  -- the imported names that denote an extern
  msImportedExterns : OrdMap Unit,
  msImportedDictNames : List String,
  -- by every name an import supplies, the key of the declaration its row is
  -- (`importSupplierKey`, `types/typecheck.mdk`), or `None` for a row the import
  -- form does not bind; `None` for the whole table in a seed no import made
  msSuppliers : Option (OrdMap (Option String)),
}

-- Shared preamble of the ONE graph driver (`driveGraphK`), and of the schemes-only
-- drivers (`checkModules`, `checkModulesPartialLast`) beside it: reset the
-- cross-module accumulators, derive the graph identity indexes and the
-- declaration envelope, register abstract record types, compute the mark sets,
-- and run the core pass.  `graphPreamble` below is the function; the
-- schemes-only drivers read a subset of its components.
--
-- The caller acquires type-constructor identity FIRST
-- (`stampGraphTyOrigins`, the resolve→typecheck channel) and hands this preamble
-- the ALREADY-STAMPED prelude and modules.  It is not done here, where one line
-- would serve both callers: each caller stamps first and hands the stamped decls
-- in, so the preamble's result does not carry them back out.
-- ── the core pass's cache key ────────────────────────────────────────────────
-- The prelude (runtime + core) is typechecked at the head of EVERY driver entry
-- (`graphPreamble` below): `medaka check`, the LSP on each didChange, and
-- the playground on each keystroke all pay it again for the same two decl lists.
-- So the diagnostics arm caches the core pass's result as a value
-- (`PreludeInterface`, types/prelude_interface.mdk) keyed by the prelude trees'
-- identity plus the section chosen by the drive's IO join; the identity a caller
-- hands down EXPLICITLY as the desugar cache's generation
-- pair (`desugaredPreludeKey`, frontend/desugar_cache.mdk; the K-suffixed entry
-- points below).  An unkeyed call (`None`) never hits and never stores: the AST
-- carries mutable Refs and no equality, so identity cannot be recovered from the
-- decls themselves, and a caller that hands in a MODIFIED prelude
-- (`autoPrintPinCore`) must not be able to hit by accident.

-- ── prelude-preamble memo ────────────────────────────────────────────────────
-- The whole-graph derivations below run on every analyze, and on an LSP keystroke
-- almost everything they walk is the PRELUDE: the entry module's source changed,
-- its imports' did not, and core's cannot change under a process.  So the
-- prelude's own contribution to each is derived once and RESUMED -- the envelope
-- fold from its accumulator (`DeclEnvAcc`), the three graph identity indexes from
-- core's rows, the mark sets from core's decl-level facts.  On a warm analyze
-- the preamble is a large share of the work, most of it `buildDeclEnvs` and
-- `markSetsOf`.
--
-- The key is the SAME `desugaredPreludeKey` generation pair `checkCoreMemoized`
-- uses, and for the same reason: the AST carries mutable Refs and no equality, so
-- identity cannot be recovered from the decls, and a caller handing in a MODIFIED
-- prelude (`autoPrintPinCore`) passes `None` and must not be able to hit.  An
-- unkeyed call neither hits nor stores, so a one-shot `run`/`build` pays exactly
-- what it paid before -- no key is hashed and no source is concatenated.
--
-- what a hit may carry: every field must be a pure function of coreDecls.  Not
-- "holds no `Ref`" -- that is weaker, and the weaker reading is what let an
-- effect-domain READ into an earlier draft of this record.  Two consequences:
--   * no `Decl` and no `Ref`.  The tree is re-stamped into FRESH decls on every
--     analyze (`stampGraphTyOrigins`), so a shared decl would hand this analyze a
--     live cell minted into an older tree.  A `Scheme` is excluded for the same
--     reason read the other way -- it carries live union-find cells -- so
--     `externSchemes` is still derived per analyze.
--   * no read of process-global state either, however immutable the RESULT looks:
--     a cached value derived through such a read is a function of WHEN it was
--     first taken, and a hit pins that reading for the process.  `DeclEnvAcc`'s
--     own note carries the worked instance (the atom seed, and why it is derived
--     per call instead).
--
-- Two things a hit does not do, neither of them load-bearing: it retains
-- `pmfConstrainedNames` (every `=>`-constrained prelude name) for the process
-- lifetime, where the parent recomputed it transiently;
-- and it does not re-walk the prelude, so `opBump` (`support/opcount.mdk`, default
-- off, profiler-only) counts the prelude's steps once per process rather than once
-- per analyze.
public export data PreludePreamble = PreludePreamble {
  ppEnvAcc : DeclEnvAcc,
  ppMarkFacts : PreludeMarkFacts,
}

-- preludeKey: the desugar-cache generation pair identifying `runtimeDecls` /
-- coreDecls (see the core pass's cache key above); `None` = unkeyed, no cache.
-- What a graph drive is asked to PRODUCE.  It is one driver either way
-- (`driveGraphK`): the same preamble, the same per-module worker, the same
-- graph-end drain.  The selection names the three points where the two output
-- contracts genuinely part company — the promotion-eligible seed, the core pass
-- (the tree arm needs core's dict-passed decls back, so it continues from the
-- prelude interface only when the shipped trees are held too), and whether the
-- marked trees are dict-passed and published.
--   * `GOutDiags` — per-module diagnostics and schemes.  What `check`, the LSP,
--     the playground, MCP and `medaka test`'s gate consume.
--   * `GOutTrees` — the same diagnostics PLUS the elaborated, dict-passed trees,
--     the residual and the evidence table.  What `run`, `build`'s child,
--     `medaka test`'s phases and the emit entries consume.
public export data GraphOut = GOutDiags | GOutTrees

-- ── serving modules from their interfaces ─────────────────────────────────────
-- A drive's serve policy (`foldModules`), consulted once for each module before the
-- entry.  It serves the module from a recorded interface (`ServeHit`: the module's
-- own export bindings, its private bindings when the drive's test sibling imports
-- it and none otherwise, its payload, and the policy for the next module), or has it
-- checked (`ServeCheck`: given the module's record after its check, its own export
-- and private bindings and the payloads so far, newest first, it returns those
-- payloads and the policy for the next module).  `msServed` names the modules served, newest first, and `msFrozen`
-- the oldest payloads already frozen, which the drive's graph-end freeze skips.  The
-- interfaces themselves are `types/module_interface.mdk`'s.
public export data ModuleServe e = ModuleServe {
  msServed : List String,
  msFrozen : Int,
  msStep : String -> List Decl -> ModuleCtx -> ServeStep e,
}

public export data ServeStep e =
  | ServeHit (List (String, ExportBinding)) (List (String, ExportBinding)) e (ModuleServe e)
  | ServeCheck (ModuleCtx -> List (String, ExportBinding) -> List (String, ExportBinding) -> List (String, e) -> (List (String, e), ModuleServe e))

-- ── THE graph driver ─────────────────────────────────────────────────────────
-- What a whole-graph drive produces, for either output selection.  `gdPerMod`,
-- `gdCoreSchemes` and `gdCoreContexts` are filled on both; `gdCore`, `gdModules`
-- and `gdResidual` are the tree arm's and are empty on `GOutDiags`.  `gdEvTable`
-- is the whole evidence table the tree arm returns (what `ElabResult` carries, and
-- the report's `cpEvidence`), and on `GOutDiags` the goal half only (the drain's
-- per-goal entries).
public export data GraphDrive = GraphDrive {
  gdPerMod : List ModDiags,
  gdCoreSchemes : List (String, PubScheme),
  -- core's own contexts, keyed by bare name, snapshotted after the core pass
  gdCoreContexts : OrdMap (List VecObl),
  gdCore : List Decl,
  gdModules : List (String, List Decl),
  gdResidual : List (String, TcDiag),
  gdEvTable : EvTable,
  -- The whole-graph per-method disposition table, filled on both
  -- arms exactly like `gdEvTable` — the whole-graph IE/CE it is built from
  -- (`declEnvsRef`) is complete by the graph preamble above, before either
  -- arm's own work begins.
  gdDispositions : DispositionTable,
  gdBinders : BinderTypeTable,
  -- The drive's frozen outputs as one value (`types/publish.mdk`'s `TcReport`).
  gdReport : TcReport,
  -- The drive's graph record as the drive left it.  Its `Ref` fields are the
  -- process's, so a later drive writes them.
  gdGraph : GraphCtx,
  -- The drive's frozen answers to the post-drive questions.
  gdOutputs : DriveOutputs,
}

-- ── TYPED multi-module elaboration (bootstrap eval front-end) ──────────────
-- The BINDER-TYPE table and selected entry outcome an elaboration produced.
public export data ElabFacts = ElabFacts {
  efManifests : List CapabilityManifest,
  efBinders : BinderTypeTable,
  efEntryOutcome : EntryOutcome,
  efInitOrders : List (String, List String),
}

-- The facts of a drive whose outputs are [outputs] and whose binder rows are
-- [binders].
export
elabFactsOf : DriveOutputs -> BinderTypeTable -> ElabFacts
elabFactsOf outputs binders = ElabFacts {
  efManifests = outputs.doManifests,
  efBinders = binders,
  efEntryOutcome = outputs.doEntryOutcome,
  efInitOrders = outputs.doInitOrders,
}

-- `ElabResult` is what a multi-module elaboration returns: the core decls, the
-- elaborated modules, and three diagnostic/evidence views over the same run.
-- `erCore` is the elaborated CORE decls (prelude, post dict-pass).
-- `erModules` is the elaborated user MODULES, in load order, trees refs filled.
-- `erPerModule` is the PER-MODULE diagnostics, one `(mid, (errs, warns))` per user
-- module in load order, with the whole-graph coherence verdict attached to the
-- entry module: the same list `driveGraphK GOutDiags` returns, produced by the same
-- `checkModuleFullDiags` worker.  It is NOT a partition with the residual below:
-- `recordTypeError` writes both channels, so every per-module error is in the
-- residual too; the residual additionally holds what the graph-end drain raised
-- (after every module closed), and this list additionally holds the coherence
-- verdict, which `globalCoherenceConflict` pushes to neither channel.  A consumer
-- renders ONE of them for errors, this one to report as `check` does, the
-- residual to gate on `hadTypeErrors`, never both.
-- `erResidual` is the RESIDUAL: every diagnostic this elaboration recorded and left
-- standing, tagged with its module id, per goal with its own `Loc`, in push order.
-- Callers that gate on `hadTypeErrors` render it instead of a deflection; the emit
-- driver's #2089 gate prints it.  It is the same list the sticky channel holds, cut
-- to this call.
-- `erEvidence` is the EVIDENCE TABLE: the whole table this elaboration produced, keyed
-- by `EvId`: every goal it solved, every method occurrence and every minted site.  It
-- is unchanged by `mangleUnitsEv`, so a caller that lowers mangled trees lowers
-- against this same table.
-- `erDispositions` is the whole-graph per-method DISPOSITION TABLE
-- (`compiler/types/disposition.mdk`).  `erFacts` bundles the binder-type table and the
-- selected entry outcome (`ElabFacts`).
public export data ElabResult = ElabResult {
  erCore : List Decl,
  erModules : List (String, List Decl),
  erPerModule : List (String, (List TcDiag, List TcDiag)),
  erResidual : List (String, TcDiag),
  erEvidence : EvTable,
  erDispositions : DispositionTable,
  erFacts : ElabFacts,
}

-- `markGroupClauses` rewrites a module's method occurrences to `EMethodAt` and its
-- `=>`-constrained function occurrences to `EDictAt`.  The method names are gathered
-- over the whole loaded graph, so they are filtered here to `SHADOW-SEMANTICS.md` S1's
-- `nameable in M` (§1.0; ruling #1375) with the module's own decls: an interface the
-- module cannot name must not claim its occurrences of a same-named imported
-- standalone.  The filter sits at the consuming module; keyed on the definer instead
-- it would fail closed.  The dict names are `=>`-constrained functions, not interface
-- methods, and are not filtered: dropping one under-applies a dict-passed callee.
--
-- The mark inputs for ONE module, minus the dict-name set: the return-position /
-- method-constraint names and the arg-dispatch names, each
-- filtered to what is nameable in the module (the S1 filter below).  Computed once
-- per module by `checkBodyImpl` and applied to each binding group as the schedule
-- reaches it (`markGroupClauses`); the dict-name set is the one input the schedule
-- grows, so it lives beside this in `ModuleMarking`, not in it.
--
-- Each is asked name by name: the names of the graph's methods number with its modules,
-- and a module writes few of them.
public export data MarkCtx = MarkCtx {
  mcRp : String -> Bool,
  mcAn : String -> Bool,
}

-- ── #2548 / DICT §6.2 T4: the stamper order, written once ────────────────────
-- One step per route-stamping resolver, plus the Float literal stamp.  #1116: the
-- sequence is a VALUE rather than nine hand-copied calls, so the schedule that
-- runs it states its order in one vocabulary.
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

-- Everything one module's stampers read, cut at the moment they used to run.
--
-- `scModuleCtx` is the module record captured by reference, its run fields whole
-- rather than field by field.  `checkBodyImpl` mints a fresh `ModuleCtx` for the next
-- module, so the record captured here is frozen from that point on and replaying it
-- reproduces, exactly, the tables the per-module drain read — including the ones a
-- graph-end read would silently get wrong (`funPredicateSlotsRef` is scoped to its
-- module and its importers, so at graph end it is the ENTRY module's table, missing
-- every earlier module's rows; `realizeRecDictApps` reads it).
-- Naming a subset of fields here would make the drain's correctness depend on a
-- reachability argument over `entail`'s transitive reads, which nothing checks.
-- What is deliberately NOT captured is the tyvar substitution, which is not on
-- `ModuleCtx` at all: the drain therefore resolves every module's goals against the
-- FINAL, whole-graph solution, which is the point of draining at quiescence.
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

-- #2705 (M2 phase 2): the name sets the mark pass consumes, computed ONCE per driver
-- entry from the whole (stamped) graph, by the check drivers' preamble and by
-- `elaborateModules` alike — solving is not optional, so both drivers mark, and
-- they must mark the same tree the same way.
--
-- `msReturnMarks` holds the return-position and method-constrained methods and the
-- graph-wide standalone shadows; `moduleMarkCtx` scopes them to the module it marks.
-- `msArgMarks` is the arg-dispatch NAME
-- set (names only — the indices are answered by the identity-keyed
-- `argDispatchIdxByIdRef`, written here so a marked tree can be inferred by
-- whichever driver marked it). `msPreludeDictNames` holds the dictionary functions
-- available from the implicit prelude.
public export data MarkSets = MarkSets {
  msReturnMarks : OrdMap Unit,
  msArgMarks : OrdMap Unit,
  msPreludeDictNames : OrdMap Unit,
  -- What a module's scope binds a bare name to at rungs 2 to 5, by module id
  -- and name (`frontend/name_scope.mdk`).
  msScopeClass : String -> String -> ScopeClass,
  -- What a module's scope binds an alias key to, by module id and key: a dotted
  -- spelling `A.n`, or the local `k` of `import m.{n as k}` (SHADOW-SEMANTICS L10).
  msAliasKey : String -> String -> AliasKeyBinding,
  -- The declaration a module's scope binds a spelling, bare or dotted, to, by
  -- module id and spelling: the stamp's answer for an occurrence no local or own
  -- top-level binder holds.  Nothing when the scope binds none or two.
  msReference : String -> String -> Option NameRef,
  -- The declaration a module's scope binds a spelling to in one namespace, by
  -- module id: the stamp's answer for a constructor or record head, at `NsCtor`.
  -- Nothing when the scope binds none or two; a head no constructor binds is
  -- rejected by resolve.
  msNamespace : String -> Ns -> String -> Option NameRef,
  -- The spellings a module's scope binds in one namespace, by module id
  -- (`ScopeAnswers.saSpellings`).
  msSpellings : String -> Ns -> List String,
  -- Whether the module graph declares the identity: a value, interface method
  -- or constructor of the module it names, private declarations included.
  msDeclared : Ident -> Bool,
}

-- An alias key's binding in a module's scope: a value, one interface method by
-- its identity, two or more declarations (the methods among them by identity,
-- then the declaring module of each value among them), or no answer (the scope
-- binds nothing there, or the drive installed no scopes).
public export data AliasKeyBinding =
  | AliasKeyValue
  | AliasKeyMethod Ident
  | AliasKeyAmbiguous (List Ident) (List String)
  | AliasKeyUnknown
  deriving (Eq, Debug)

-- A bare name's binding at rungs 2 to 5 of the ladder (docs/spec/SHADOW-SEMANTICS.md
-- L2): a value, an interface method, or neither (unbound there, or ambiguous).
public export data ScopeClass =
  | ScopeValue
  | ScopeMethod
  | ScopeOther
  deriving (Eq, Debug)

-- What `graphPreamble` returns: the runtime seed rows, the prelude's schemes, its
-- published rows (present only when the pass closed core), its contexts, its
-- shipped trees (empty on the diags arm), the mark sets, and the record the core
-- pass leaves current, which the drive's first module starts from.
public export data GraphPreamble = GraphPreamble {
  gpRuntimeSeed : List (String, Scheme),
  gpCoreSchemes : ModuleBindings,
  gpCorePub : Option (List (String, PubScheme)),
  gpCoreContexts : OrdMap (List VecObl),
  gpCoreTree : List Decl,
  gpMarkSets : MarkSets,
  gpCoreCtx : ModuleCtx,
}

-- The prelude-only half of `markSetsOf`'s inputs.  Every field is a pure value
-- of coreDecls alone, holding only `String`/`Int`/`IfaceRef` rows -- see
-- `PreludePreamble` for why nothing decl-shaped may live here.
public export data PreludeMarkFacts = PreludeMarkFacts {
  pmfReturnPos : List String,
  pmfMethodConstraints : List String,
  pmfArgDispatch : List (String, Int),
  pmfArgDispatchById : List ((IfaceRef, String), Int),
  pmfConstrainedNames : List String,
}

-- ── Marking on the schedule (ARCH §E) ────────────────────────────────────────
-- Marking is the `EVar` → `EDictAt`/`EMethodAt` rewrite; every input it needs is
-- declaration-level EXCEPT the promoted set — the unsignatured functions that infer
-- a constraint and so gain a leading dict parameter — which only inference can
-- supply.  A whole-tree pre-pass therefore had to be re-run once per layer of a
-- promoted call chain.  Instead `checkBodyImpl`
-- marks each binding group as the schedule reaches it, after its callees have
-- generalized: a callee promoted in an earlier group (or module — the loader orders
-- modules dependency-first) is already in the set when its caller's group is marked,
-- so one sweep marks what the fixpoint's closing sweep marked.  The one place a
-- callee has NOT generalized when its caller is marked is its own group; those
-- occurrences are rewritten when the group closes (`markRecursiveOccurrences`),
-- carrying the goal inference would have pushed for them.
--
-- One module's marking state: the mark context (`moduleMarkCtx`), the binding-id
-- scope resolve's `stampTopScope` minted for the module, and the dict-name set —
-- the module's own signatures, its selected imports, and the functions its
-- earlier groups promoted (`markRecursiveOccurrences`).
public export data ModuleMarking = ModuleMarking {
  mmCtx : MarkCtx,
  mmTop : OrdMap NameRef,
  mmDictSet : Ref (OrdMap Unit),
  -- the value names the module defines at top level or imports: a use of one is
  -- that binding, never a catalog extern of the same spelling
  mmUserNames : OrdMap Unit,
  -- the externs among the names the module declares or imports
  mmExterns : OrdMap Unit,
}

-- The integer binding id typecheck keys a stamped reference's obligations by: the id
-- its module's top-level table holds for a `Global` name, the bare-name fallback 0
-- for a `Local`.
export
refBindingId : ModuleCtx -> String -> NameRef -> Int
refBindingId mctx x (Global _) =
  optionOr 0 (omLookup x mctx.mcCells.schemeDefIdsRef.value)
refBindingId _ _ (Local _) = 0

-- What one `dictPass` call reads a method occurrence's published entry from: the
-- drive's index, and then, by ordinal, the occurrences the call itself mints
-- (`mintMethodCellWith`) after the index was taken.
public export data PassEvidence = PassEvidence EvIndex (Ref (OrdMap EvVal))

-- What a method occurrence's published entry says: its interface word, dispatch
-- route and dict routes (impl dicts first).
public export data PassMethod = PassMethod String Route (List Route)

-- ── UNIFIED per-module fold ───────────────────────────────────────────────────
-- The single home for the identical per-module skeleton the four module drivers
-- (checkModules / checkModulesDiagsChain / checkModulesEntryFull / elaborateModules)
-- share, so the next import-scoped-seed-style fix touches ONE place instead of
-- four (the miss would otherwise be path-specific — LSP-only or emit-only).  It
-- owns: the IMPORT-SCOPED seed (`baseSeed ++ importSeed prog depEnv` — a flat
-- union let `string.reverse` shadow the `list.reverse` a module imports), the
-- per-module PUBLIC accumulator (`pubV = pickSchemes (exportedValueNames prog) schemes
-- ++ reexportSeed coreV prog depEnv`), and the DEPENDENCY-FIRST threading of
-- depEnv (PREPEND `(mid,pubV)::depEnv`, so importSeed's first-match picks the
-- nearest dependency), the data oracle accumulator (`oracleAccExtend` by
-- `publicDataDecls prog`) and the earlier interface declarations, newest first.
-- Each driver supplies:
--   * worker  : prev mid seed oracleAcc priorIfaces prog -> (schemes, extra, mctx) — runs
--               the per-module pass; MUST surface schemes (pubV needs it for the
--               next depEnv) plus its driver-specific payload extra.  [prev] is the
--               record current before the module; [mctx] the one it was checked in,
--               which the next module starts from and the fold returns last.
--   * collect : place mid extra restResult -> result — a foldr combiner, where
--               restResult is the fold over the REMAINING modules (`base` for []).
--               place is `LastModule` only for the terminal (entry) module — the one
--               place checkModulesEntryFull keeps the module's OWN schemes/warns
--               rather than the recursion's.
--   * serve   : the drive's serve policy (`ModuleServe`), `None` for a drive that
--               checks every module.  It is consulted once for each module before the
--               entry; a module it serves skips the worker, and the policy supplies
--               its own export bindings and its payload.  The policy comes back last.
-- foldModules owns ONLY the loop and performs NO mintGraphCtx: the reset
-- boundary stays in each driver's preamble (a reset leaking in here would hand the
-- `check*` drivers a reset they must not have).
-- `Accumulate` is the per-worker "needs" signal gating the two accumulator
-- extensions.  Each worker declares which accumulator it reads; under
-- `AccumulateNone` neither is read, so both are threaded unchanged (no copy of the
-- growing left operand, which would make the graph O(modules^2) in allocation) and
-- a path that consumes neither does O(|prog|) per module.  Under `AccumulateBoth`
-- both are extended by the declarations they use. A checked module restores
-- source order when it consumes the interface prefix.
public export data Accumulate = AccumulateNone | AccumulateBoth

-- Where a module sits in the fold's right-to-left `collect`: the terminal (entry)
-- module, or any earlier one.
public export data ModulePlace = LastModule | NotLastModule

-- What `foldModules` and `workModules` take unchanged for every module: the
-- accumulator policy, the per-module worker, the combiner `collect` applies to the
-- payloads, the base seed rows, and the prelude's export bindings (coreV).
public export data FoldPlan e acc = FoldPlan {
  fpAccumulate : Accumulate,
  fpWorker : ModuleCtx -> String -> ModuleSeed -> OracleAcc -> List Decl -> List Decl -> (ModuleBindings, e, ModuleCtx),
  fpCollect : ModulePlace -> String -> e -> acc -> acc,
  fpBaseSeed : List (String, Scheme),
  fpCoreV : List (String, ExportBinding),
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "BinderId" true) (mem "NameRef" true) (mem "Ns" false) (mem "SiblingPair" true) (mem "Ty" true) (mem "UsePath" false) (mem "TyConOrigin" true) (mem "Ident" true) (mem "Route" true) (mem "EvId" true) (mem "EvVal" true) (mem "EvTable" false) (mem "Arm" true) (mem "Expr" true) (mem "Loc" true) (mem "Field" true) (mem "Variant" true) (mem "Require" true) (mem "Super" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Decl" true) (mem "TabKey" true) (mem "EffParamTy" true))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "PathRefusal" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "SummarySolver" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true) (mem "SolverEvidence" true))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true) (mem "SolverOutcome" true) (mem "Wanted" true))))
(DUse false (UseGroup ("types" "registry") ((mem "regEmpty" false) (mem "RegKey" false) (mem "Registry" false) (mem "HeadKey" true) (mem "MultiRegistry" false) (mem "SpellingPop" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeCursor" true) (mem "ScopeStore" false))))
(DUse false (UseGroup ("types" "report_sites") ((mem "ReportSites" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "ModDiags" false) (mem "PubScheme" true) (mem "CompletedMains" false) (mem "TcReport" false) (mem "EntryOutcome" false) (mem "noEntryOutcome" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderTypeTable" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false) (mem "OracleAcc" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestSelector" false) (mem "ManifestRequest" false) (mem "CapabilityManifest" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "EvIndex" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredTable" false))))
(DData Public "ObligationSite" () ((variant "ObligationSite" (ConNamed (field "osLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "osBody" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "osFn" (TyCon "String")) (field "osCovering" (TyCon "Bool"))))) ())
(DData Public "RecordInfo" () ((variant "RecordInfo" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "OrdMap") (TyCon "Mono"))))) ())
(DData Public "Kind" () ((variant "KType" (ConPos)) (variant "KRow" (ConPos)) (variant "KAuth" (ConPos (TyCon "EffLabel") (TyCon "Bool"))) (variant "KArrow" (ConPos (TyCon "Kind") (TyCon "Kind")))) ())
(DData Public "Polarity" () ((variant "PCo" (ConPos)) (variant "PContra" (ConPos)) (variant "PInv" (ConPos)) (variant "PPhantom" (ConPos))) ())
(DData Public "SiteKind" () ((variant "SKReturn" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono"))) (variant "SKAdmittedReturn" (ConPos (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono"))) (variant "SKExactReturn" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "MethodReturnRequest"))) (variant "SKNumReturn" (ConPos (TyCon "ClassPredicate") (TyCon "Mono"))) (variant "SKArg" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "SKOp" (ConPos)) (variant "SKPredicateOp" (ConPos (TyCon "ClassPredicate")))) ())
(DData Public "PendingEntry" () ((variant "PendingEntry" (ConPos (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Route")) (TyCon "Mono") (TyCon "String") (TyCon "SiteKind") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ScopeId") (TyCon "EvId")))) ())
(DData Public "GoalKind" () ((variant "GKReturnSite" (ConPos)) (variant "GKArgStamp" (ConPos)) (variant "GKBinopSite" (ConPos)) (variant "GKUnopSite" (ConPos)) (variant "GKArithSite" (ConPos)) (variant "GKDictApp" (ConPos)) (variant "GKMethodDict" (ConPos)) (variant "GKRecDictApp" (ConPos))) ())
(DData Public "EvDest" () ((variant "EvRoute" (ConPos (TyApp (TyCon "Ref") (TyCon "Route")))) (variant "EvRoutes" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "GoalPayload" () ((variant "GPSite" (ConPos (TyCon "String") (TyCon "Mono") (TyCon "SiteKind"))) (variant "GPArith" (ConPos (TyCon "Mono"))) (variant "GPDictApp" (ConPos (TyCon "PendingDictApp"))) (variant "GPMethodDict" (ConPos (TyCon "PendingMethodDict"))) (variant "GPRecDictApp" (ConPos (TyCon "RecDictApp")))) ())
(DData Public "Obligation" () ((variant "Obligation" (ConNamed (field "oKind" (TyCon "GoalKind")) (field "oDest" (TyCon "EvDest")) (field "oEv" (TyCon "EvId")) (field "oNode" (TyCon "EvId")) (field "oEncl" (TyCon "String")) (field "oLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "oScope" (TyCon "ScopeId")) (field "oPayload" (TyCon "GoalPayload")) (field "oInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "DeclEnvModule" () ((variant "DeclEnvModule" (ConNamed (field "demOrd" (TyCon "Int")) (field "demId" (TyCon "String")) (field "demDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "demPubDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "demKindEntries" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "demSiblingOrd" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Public "DeclEnvs" () ((variant "DeclEnvs" (ConNamed (field "deModules" (TyApp (TyCon "List") (TyCon "DeclEnvModule"))) (field "deOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "deDefiners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (field "deAmbigValues" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "deAllDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "deData" (TyCon "DataEnv")) (field "deImpls" (TyCon "ImplEnv")) (field "deIfaces" (TyCon "ClassEnv")) (field "deMethods" (TyCon "MethodEnv")) (field "deKindsBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "deNameIndexBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) (field "dePolaritiesBefore" (TyApp (TyCon "OrdMap") (TyCon "PolarityTable"))) (field "deAtomsBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (field "deOwnersBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "deOwnerModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "deReach" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "deScopes" (TyApp (TyCon "OrdMap") (TyCon "ImplScope"))) (field "deAliasesBefore" (TyApp (TyCon "OrdMap") (TyCon "AliasTable"))) (field "deAliasesByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))))) (field "deAliasesAcyclic" (TyCon "Bool")) (field "deOverlayIdx" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))))))) ())
(DData Public "OverlayHit" () ((variant "OverlayHit" (ConNamed (field "ohRow" (TyCon "DeclEnvModule")) (field "ohPublic" (TyCon "Bool")) (field "ohDecl" (TyCon "Decl"))))) ())
(DData Public "DeclEnvAcc" () ((variant "DeclEnvAcc" (ConNamed (field "daOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "daDefiners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (field "daAmbig" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "daData" (TyCon "DataEnv")) (field "daImpls" (TyCon "ImplAcc")) (field "daIfaces" (TyCon "ClassEnv")) (field "daMethods" (TyCon "MethodEnv")) (field "daSeeds" (TyCon "DeclEnvSeedAcc")) (field "daPolarity" (TyTuple (TyCon "PolarityTable") (TyApp (TyCon "OrdMap") (TyCon "PolarityTable")))) (field "daOwnerModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "DeclEnvSeedAcc" () ((variant "DeclEnvSeedAcc" (ConNamed (field "dsKAcc" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "dsOAcc" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "dsNAcc" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dsKinds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dsOwners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "dsNames" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))) ())
(DData Public "DataTypeDecl" () ((variant "DataTypeDecl" (ConNamed (field "dtKey" (TyCon "TabKey")) (field "dtName" (TyCon "String")) (field "dtOrigin" (TyCon "TyConOrigin")) (field "dtParams" (TyApp (TyCon "List") (TyCon "String"))) (field "dtVariants" (TyApp (TyCon "List") (TyCon "Variant")))))) ())
(DData Public "AliasDecl" () ((variant "AliasDecl" (ConNamed (field "adKey" (TyCon "TabKey")) (field "adName" (TyCon "String")) (field "adParams" (TyApp (TyCon "List") (TyCon "String"))) (field "adRhs" (TyCon "Ty")) (field "adOrd" (TyCon "Int"))))) ())
(DData Public "DataEnv" () ((variant "DataEnv" (ConNamed (field "deTypes" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "DataTypeDecl")))) (field "deCtorIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Variant"))))) (field "deRecordIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyApp (TyCon "List") (TyCon "Field")))))) (field "deFieldOwnerIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String"))))) (field "deAliases" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))))))) ())
(DData Public "AliasTable" () ((variant "AliasTable" (ConNamed (field "atRows" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))) (field "atByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))) (field "atRowLed" (TyCon "Bool"))))) ())
(DData Public "InstRef" () ((variant "InstRef" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "ImplRow" () ((variant "ImplRow" (ConPos (TyCon "Int") (TyCon "InstRef") (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource")))) ())
(DData Public "ImplEnv" () ((variant "ImplEnv" (ConNamed (field "ieRows" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "ieRequiring" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "ieOwned" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow")))) (field "ieConcrete" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieHeadless" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieByHead" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieRequiringByHead" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieScope" (TyCon "ImplScope")) (field "ieMalformedHeads" (TyCon "Bool")) (field "ieWrongCount" (TyApp (TyCon "List") (TyCon "ImplRow")))))) ())
(DData Public "ImplScope" () ((variant "ScopeAll" (ConPos)) (variant "ScopeReach" (ConPos (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) ())
(DData Public "ImplAcc" () ((variant "ImplAcc" (ConNamed (field "iaEnv" (TyCon "ImplEnv")) (field "iaSeq" (TyCon "Int"))))) ())
(DData Public "CeRow" () ((variant "CeRow" (ConPos (TyCon "RegKey") (TyCon "Int") (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "List") (TyCon "Super")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "ClassEnv" () ((variant "ClassEnv" (ConNamed (field "ceRows" (TyApp (TyCon "List") (TyCon "CeRow"))) (field "ceByKey" (TyApp (TyCon "Registry") (TyCon "CeRow"))) (field "ceAcyclic" (TyCon "Bool"))))) ())
(DTypeAlias true "MethodEntry" () (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DTypeAlias true "PolarityTable" () (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DData Public "MethodRow" () ((variant "MethodRow" (ConNamed (field "mrIdent" (TyCon "Ident")) (field "mrOrd" (TyCon "Int")) (field "mrIface" (TyCon "RegKey")) (field "mrEntry" (TyCon "MethodEntry"))))) ())
(DData Public "MethodEnv" () ((variant "MethodEnv" (ConNamed (field "meByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow")))) (field "meExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))) (field "meIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "meIfaceKeys" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))) (field "meCoreIfaceSet" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "meSubjectExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))) (field "meSubjectIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))) ())
(DData Public "MethodScope" () ((variant "MsAbsent" (ConPos)) (variant "MsOne" (ConPos (TyCon "MethodRow"))) (variant "MsMany" (ConPos (TyApp (TyCon "List") (TyCon "IfaceRef"))))) ())
(DData Public "GraphCtx" () ((variant "GraphCtx" (ConNamed (field "crossRun" (TyCon "CrossRun")) (field "graphRun" (TyCon "GraphRun")) (field "effectDomains" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))) (field "effectDomainIndex" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Param")))) (field "config" (TyApp (TyCon "Ref") (TyCon "TcConfig"))) (field "trace" (TyApp (TyCon "Option") (TyCon "TraceSink"))) (field "graphRejected" (TyApp (TyCon "List") (TyCon "String"))) (field "declEnvsRef" (TyApp (TyCon "Ref") (TyCon "DeclEnvs"))) (field "abstractRecordTypesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "argDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "dictEligibleRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "dictEligibleSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "builtinExternNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "promotionHarvestRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "mainSchemeRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Scheme")))) (field "markSetsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MarkSets")))) (field "typeErrorsSticky" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "typeErrorsStickyDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))) ())
(DData Public "TcConfig" () ((variant "TcConfig" (ConNamed (field "tcIoJoin" (TyApp (TyCon "List") (TyCon "Atom"))) (field "tcIoJoinProfile" (TyCon "String")) (field "tcStdlibOwned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tcFlatEntryIsStdlib" (TyCon "Bool")) (field "tcIncrements" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tcKey" (TyCon "String")) (field "tcSibling" (TyApp (TyCon "List") (TyCon "SiblingPair")))))) ())
(DData Public "SelectionNote" () ((variant "SelectionNote" (ConNamed (field "snIface" (TyCon "IfaceRef")) (field "snArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "snCandidates" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "snChosen" (TyApp (TyCon "Option") (TyCon "ImplRow")))))) ())
(DTypeAlias true "DispatchRecorder" () (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "SelectionNote")) (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyCon "Unit")))))
(DData Public "DeclarationNote" () ((variant "DeclarationNote" (ConNamed (field "dnVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "dnImpl" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplSource"))))))) ())
(DData Public "DispatchTrace" () ((variant "DispatchTrace" (ConNamed (field "dtRecorder" (TyCon "DispatchRecorder")) (field "dtSelections" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SelectionNote"))))) (field "dtDeclarations" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "DeclarationNote"))))))) ())
(DData Public "TraceSink" () ((variant "TraceSink" (ConNamed (field "tsAssumptionEnabled" (TyCon "Bool")) (field "tsAssumptionEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AssumptionTraceEntry")))) (field "tsNumericPredicateEnabled" (TyCon "Bool")) (field "tsNumericPredicateEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "NumericPredicateTraceEntry")))) (field "tsMethodReturnEnabled" (TyCon "Bool")) (field "tsMethodReturnEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "MethodReturnTraceEntry")))) (field "tsDispatch" (TyApp (TyCon "Option") (TyCon "DispatchTrace")))))) ())
(DData Public "DriveInputs" () ((variant "DriveInputs" (ConNamed (field "diExecutedMainDriver" (TyApp (TyCon "Option") (TyCon "EntryKey"))) (field "diManifestRequests" (TyApp (TyCon "List") (TyCon "ManifestSelector"))) (field "diStdlibOwned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "diIncrements" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "diFlatEntryIsStdlib" (TyCon "Bool")) (field "diTrace" (TyApp (TyCon "Option") (TyCon "TraceSink"))) (field "diIoJoinGrants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy")))) (field "diProfileName" (TyCon "String")) (field "diPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "diSibling" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "diRejected" (TyApp (TyCon "List") (TyCon "String"))) (field "diScopeAnswers" (TyApp (TyCon "Option") (TyCon "ScopeAnswers")))))) ())
(DData Public "ScopeAnswers" () ((variant "ScopeAnswers" (ConNamed (field "saScopeClass" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))) (field "saAliasKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))) (field "saReference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))) (field "saNamespace" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))) (field "saSpellings" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String"))))) (field "saPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeAnswer"))) (field "saRuntime" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeAlias true "PreludeAnswer" () (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DTypeSig true "scopeAnswersIn" (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScopeAnswers"))))
(DFunDef false "scopeAnswersIn" () (EApp (EVar "okOr") (ELit (LString "drive entered with no scope answers (no `withRejected` filled its inputs)"))))
(DTypeSig true "driveScopeAnswers" (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyCon "ScopeAnswers")))
(DFunDef false "driveScopeAnswers" ((PVar "answers")) (EMatch (EApp (EVar "scopeAnswersIn") (EVar "answers")) (arm (PCon "Ok" (PVar "found")) () (EVar "found")) (arm (PCon "Err" (PVar "gap")) () (EApp (EVar "panic") (EVar "gap")))))
(DTypeSig true "drivePrelude" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeAnswer"))))
(DFunDef false "drivePrelude" ((PVar "inputs") (PVar "core")) (EApp (EFieldAccess (EApp (EVar "driveScopeAnswers") (EFieldAccess (EVar "inputs") "diScopeAnswers")) "saPrelude") (EVar "core")))
(DData Public "StepKeys" () ((variant "Recording" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))) (variant "ServingWithin" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (variant "RecordingWithFiles" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingWithTrees" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingForFiles" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingWithValues" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "CompletedMains"))) (variant "ReadOnly" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))) (variant "ReadOnlyTrees" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "DriveArgs" () ((variant "DriveArgs" (ConNamed (field "daInputs" (TyCon "DriveInputs")) (field "daValueMain" (TyCon "Bool")) (field "daExecutes" (TyApp (TyCon "Option") (TyCon "String"))) (field "daPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "daKeyed" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "StepKeys")))) (field "daRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "daCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "daModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DData Public "DriveOutputs" () ((variant "DriveOutputs" (ConNamed (field "doManifestRequests" (TyApp (TyCon "List") (TyCon "ManifestRequest"))) (field "doManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "doEntryOutcome" (TyCon "EntryOutcome")) (field "doHadTypeErrors" (TyCon "Bool")) (field "doHadMatchWarnings" (TyCon "Bool")) (field "doInvocationView" (TyCon "InvocationView")) (field "doGrantsEnabled" (TyCon "Bool")) (field "doEffectDomains" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))) (field "doStickyDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "doIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "doFfiAliases" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (field "doOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "doEffvarNext" (TyCon "Int")) (field "doServed" (TyApp (TyCon "List") (TyCon "String"))) (field "doInitOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "doCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))))))) ())
(DTypeSig true "emptyDriveOutputs" (TyFun (TyCon "Unit") (TyCon "DriveOutputs")))
(DFunDef false "emptyDriveOutputs" (PWild) (ERecordCreate "DriveOutputs" ((fa "doManifestRequests" (EListLit)) (fa "doManifests" (EListLit)) (fa "doEntryOutcome" (EVar "noEntryOutcome")) (fa "doHadTypeErrors" (EVar "False")) (fa "doHadMatchWarnings" (EVar "False")) (fa "doInvocationView" (EApp (EApp (EApp (EVar "InvocationView") (EListLit)) (EListLit)) (EListLit))) (fa "doGrantsEnabled" (EVar "False")) (fa "doEffectDomains" (EListLit)) (fa "doStickyDiags" (EListLit)) (fa "doIfaceExports" (EVar "omEmpty")) (fa "doFfiAliases" (EListLit)) (fa "doOrdIndex" (EVar "omEmpty")) (fa "doEffvarNext" (ELit (LInt 0))) (fa "doServed" (EListLit)) (fa "doInitOrders" (EListLit)) (fa "doCarried" (EVar "omEmpty")))))
(DTypeSig true "withPublishedManifests" (TyFun (TyApp (TyCon "List") (TyCon "ManifestRequest")) (TyFun (TyApp (TyCon "List") (TyCon "CapabilityManifest")) (TyFun (TyCon "DriveOutputs") (TyCon "DriveOutputs")))))
(DFunDef false "withPublishedManifests" ((PVar "requests") (PVar "manifests") (PVar "outputs")) (ERecordUpdate (EVar "outputs") ((fa "doManifestRequests" (EVar "requests")) (fa "doManifests" (EVar "manifests")))))
(DTypeSig true "manifestDriverFor" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "EntryKey")))))
(DFunDef false "manifestDriverFor" (PWild (PCon "Some" (PVar "name"))) (EApp (EVar "Some") (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (EVar "name"))))))
(DFunDef false "manifestDriverFor" ((PVar "inputs") (PCon "None")) (EFieldAccess (EVar "inputs") "diExecutedMainDriver"))
(DData Public "Windowed" ("a") ((variant "Windowed" (ConNamed (field "items" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (field "n" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "resting" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Resting") (TyVar "a")))))))) ())
(DData Public "Resting" ("a") ((variant "Resting" (ConNamed (field "rsFrom" (TyCon "Int")) (field "rsTo" (TyCon "Int")) (field "rsLive" (TyApp (TyCon "List") (TyVar "a"))) (field "rsOlder" (TyApp (TyCon "List") (TyVar "a"))) (field "rsOn" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))))))) ())
(DData Public "CSlot" () ((variant "CSlot" (ConNamed (field "csIface" (TyCon "IfaceRef")) (field "csId" (TyCon "Int"))))) ())
(DData Public "PredicateSlotArgs" () ((variant "PSArgsUnknown" (ConPos)) (variant "PSArgsKnown" (ConPos (TyApp (TyCon "List") (TyCon "Mono"))))) ())
(DData Public "PredicateSlot" () ((variant "PredicateSlot" (ConNamed (field "psIface" (TyCon "IfaceRef")) (field "psArgs" (TyCon "PredicateSlotArgs")) (field "psBoundIds" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Public "StatedContext" () ((variant "StatedContext" (ConNamed (field "scSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "scTypes" (TyApp (TyCon "List") (TyCon "Mono"))) (field "scGives" (TyCon "Bool"))))) ())
(DTypeSig true "predicateSlotsWithoutArgs" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotsWithoutArgs" ((PVar "slots")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "s") "psIface")) (fa "psArgs" (EVar "PSArgsUnknown")) (fa "psBoundIds" (EFieldAccess (EVar "s") "psBoundIds")))))) (EVar "slots")))
(DTypeSig true "predicateSlotRowWithoutArgs" (TyFun (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "predicateSlotRowWithoutArgs" ((PVar "entry")) (EIf (EApp (EApp (EVar "any") (EVar "slotCarriesArgs")) (EApp (EVar "snd") (EVar "entry"))) (ETuple (EApp (EVar "fst") (EVar "entry")) (EApp (EVar "predicateSlotsWithoutArgs") (EApp (EVar "snd") (EVar "entry")))) (EVar "entry")))
(DTypeSig false "slotCarriesArgs" (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))
(DFunDef false "slotCarriesArgs" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psArgs") (arm (PCon "PSArgsKnown" PWild) () (EVar "True")) (arm (PCon "PSArgsUnknown") () (EVar "False"))))
(DData Abstract "FunSlotTable" () ((variant "FunSlotTable" (ConNamed (field "fstRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "fstFirst" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))) ())
(DTypeSig true "funSlotTableOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "FunSlotTable")))
(DFunDef false "funSlotTableOf" ((PVar "rows")) (EApp (EApp (EVar "funSlotTablePrepend") (EVar "rows")) (EVar "funSlotTableEmpty")))
(DTypeSig false "funSlotTableEmpty" (TyCon "FunSlotTable"))
(DFunDef false "funSlotTableEmpty" () (ERecordCreate "FunSlotTable" ((fa "fstRows" (EListLit)) (fa "fstFirst" (EVar "omEmpty")))))
(DTypeSig true "funSlotTablePrepend" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable"))))
(DFunDef false "funSlotTablePrepend" ((PVar "front") (PVar "t")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EVar "predicateSlotRowWithoutArgs")) (EVar "front"))) (DoExpr (ERecordUpdate (EVar "t") ((fa "fstRows" (EBinOp "++" (EVar "rows") (EFieldAccess (EVar "t") "fstRows"))) (fa "fstFirst" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "rows"))) (EFieldAccess (EVar "t") "fstFirst"))))))))
(DTypeSig true "funSlotTableWithout" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable"))))
(DFunDef false "funSlotTableWithout" ((PVar "dropped") (PVar "t")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "dropped") (EApp (EVar "fst") (EVar "row"))))) (EFieldAccess (EVar "t") "fstRows")) (arm (PList) () (EVar "t")) (arm (PVar "gone") () (ERecordUpdate (EVar "t") ((fa "fstRows" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "dropped") (EApp (EVar "fst") (EVar "row")))))) (EFieldAccess (EVar "t") "fstRows"))) (fa "fstFirst" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "index") (PVar "row")) (EApp (EApp (EVar "omDelete") (EApp (EVar "fst") (EVar "row"))) (EVar "index")))) (EFieldAccess (EVar "t") "fstFirst")) (EVar "gone"))))))))
(DTypeSig true "funSlotTableAfterModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable")))))
(DFunDef false "funSlotTableAfterModule" ((PVar "rows") (PVar "own") (PVar "t")) (ERecordCreate "FunSlotTable" ((fa "fstRows" (EVar "rows")) (fa "fstFirst" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "entries") (EApp (EApp (EVar "omMapValues") (EVar "predicateSlotsWithoutArgs")) (EVar "own")))) (EFieldAccess (EVar "t") "fstFirst"))))))
(DTypeSig true "funSlotRows" (TyFun (TyCon "FunSlotTable") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "funSlotRows" ((PVar "t")) (EFieldAccess (EVar "t") "fstRows"))
(DTypeSig true "funSlotRowsNamed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "funSlotRowsNamed" ((PVar "names") (PVar "t")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "t") "fstFirst")))) (EApp (EVar "omKeys") (EVar "names"))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "names")))) (EFieldAccess (EVar "t") "fstRows")) (EListLit)))
(DData Abstract "QualTable" ("a") ((variant "QualTable" (ConNamed (field "qtRows" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))) (field "qtModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))))))) ())
(DData Private "QualModule" ("a") ((variant "QualModule" (ConNamed (field "qmRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))) (field "qmNamed" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))))))) ())
(DTypeSig true "qualEmpty" (TyApp (TyCon "QualTable") (TyVar "a")))
(DFunDef false "qualEmpty" () (ERecordCreate "QualTable" ((fa "qtRows" (EListLit)) (fa "qtModules" (EVar "omEmpty")))))
(DTypeSig true "qualTableOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyApp (TyCon "QualTable") (TyVar "a"))))
(DFunDef false "qualTableOf" ((PVar "rows")) (EApp (EApp (EVar "qualPrepend") (EVar "rows")) (EVar "qualEmpty")))
(DTypeSig true "qualPrepend" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "QualTable") (TyVar "a")))))
(DFunDef false "qualPrepend" ((PList) (PVar "t")) (EVar "t"))
(DFunDef false "qualPrepend" ((PVar "front") (PVar "t")) (ERecordCreate "QualTable" ((fa "qtRows" (EBinOp "++" (EVar "front") (EFieldAccess (EVar "t") "qtRows"))) (fa "qtModules" (EApp (EApp (EApp (EVar "fold") (EVar "fileQualRow")) (EFieldAccess (EVar "t") "qtModules")) (EApp (EVar "reverseL") (EVar "front")))))))
(DTypeSig false "fileQualRow" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))) (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))))))
(DFunDef false "fileQualRow" ((PVar "modules") (PTuple (PTuple (PVar "mid") (PVar "name")) (PVar "payload"))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (ERecordCreate "QualModule" ((fa "qmRows" (EListLit)) (fa "qmNamed" (EVar "omEmpty")))))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "modules")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ERecordCreate "QualModule" ((fa "qmRows" (EBinOp "::" (ETuple (EVar "name") (EVar "payload")) (EFieldAccess (EVar "known") "qmRows"))) (fa "qmNamed" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "payload") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "known") "qmNamed"))))) (EFieldAccess (EVar "known") "qmNamed")))))) (EVar "modules")))))
(DTypeSig true "qualRows" (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))))
(DFunDef false "qualRows" ((PVar "t")) (EFieldAccess (EVar "t") "qtRows"))
(DTypeSig true "qualModuleRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "qualModuleRows" ((PVar "mid") (PVar "t")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "t") "qtModules")) (arm (PCon "Some" (PVar "m")) () (EFieldAccess (EVar "m") "qmRows")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "qualRowsAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "qualRowsAt" ((PVar "mid") (PVar "name") (PVar "t")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "t") "qtModules")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "m") "qmNamed")))) (arm (PCon "None") () (EListLit))))
(DData Abstract "PredicateSlotIndex" () ((variant "PredicateSlotIndex" (ConNamed (field "psxOwn" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (field "psxOwnRows" (TyCon "Int")) (field "psxMasked" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "psxBase" (TyCon "FunSlotTable"))))) ())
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
(DTypeSig true "predicateSlotIndexOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "PredicateSlotIndex")))
(DFunDef false "predicateSlotIndexOf" ((PVar "rows")) (EFieldAccess (EApp (EApp (EApp (EVar "predicateSlotSeed") (EVar "rows")) (EVar "omEmpty")) (EVar "funSlotTableEmpty")) "pssIndex"))
(DData Public "PredicateSlotSeed" () ((variant "PredicateSlotSeed" (ConNamed (field "pssRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "pssIndex" (TyCon "PredicateSlotIndex"))))) ())
(DTypeSig true "predicateSlotSeed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "PredicateSlotSeed")))))
(DFunDef false "predicateSlotSeed" ((PVar "own") (PVar "masked") (PVar "base")) (EBlock (DoLet false false (PVar "rows") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "base") "fstFirst")))) (EApp (EVar "omKeys") (EVar "masked"))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "masked"))))) (EFieldAccess (EVar "base") "fstRows")) (EFieldAccess (EVar "base") "fstRows"))) (DoLet false false (PVar "index") (ERecordCreate "PredicateSlotIndex" ((fa "psxOwn" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "own"))) (EVar "omEmpty"))) (fa "psxOwnRows" (EApp (EVar "length") (EVar "own"))) (fa "psxMasked" (EVar "masked")) (fa "psxBase" (EVar "base"))))) (DoExpr (ERecordCreate "PredicateSlotSeed" ((fa "pssRows" (EBinOp "++" (EVar "own") (EVar "rows"))) (fa "pssIndex" (EVar "index")))))))
(DTypeSig true "predicateSlotIndexLookup" (TyFun (TyCon "String") (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "predicateSlotIndexLookup" ((PVar "k") (PVar "x")) (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "x") "psxOwn"))) (ELam (PWild) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EVar "x") "psxMasked")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EFieldAccess (EVar "x") "psxBase") "fstFirst"))))))
(DTypeSig true "predicateSlotIndexInsert" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyCon "PredicateSlotIndex") (TyCon "PredicateSlotIndex")))))
(DFunDef false "predicateSlotIndexInsert" ((PVar "k") (PVar "slots") (PVar "x")) (ERecordUpdate (EVar "x") ((fa "psxOwn" (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "slots")) (EFieldAccess (EVar "x") "psxOwn"))) (fa "psxOwnRows" (EBinOp "+" (EFieldAccess (EVar "x") "psxOwnRows") (ELit (LInt 1)))))))
(DTypeSig true "predicateSlotIndexOwnRows" (TyFun (TyCon "PredicateSlotIndex") (TyCon "Int")))
(DFunDef false "predicateSlotIndexOwnRows" ((PVar "x")) (EFieldAccess (EVar "x") "psxOwnRows"))
(DTypeSig true "predicateSlotIndexOwn" (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "predicateSlotIndexOwn" ((PVar "x")) (EFieldAccess (EVar "x") "psxOwn"))
(DData Public "MethodPredicateSlot" () ((variant "MethodPredicateSlot" (ConNamed (field "mpsPredicate" (TyCon "PredicateSlot")) (field "mpsPositions" (TyApp (TyCon "List") (TyCon "Int"))) (field "mpsRowIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mpsAuthIds" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Public "MethodPredicateTemplate" () ((variant "MethodPredicateTemplate" (ConNamed (field "mptInterface" (TyCon "IfaceRef")) (field "mptArguments" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))))))) ())
(DData Public "MethodSchemeRow" () ((variant "MethodSchemeRow" (ConNamed (field "msrIface" (TyCon "IfaceRef")) (field "msrName" (TyCon "String")) (field "msrTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "msrType" (TyCon "Ty")) (field "msrScheme" (TyCon "Scheme")) (field "msrPredicateTemplate" (TyCon "MethodPredicateTemplate")) (field "msrMethodSlots" (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) ())
(DData Public "MethodInstantiationSubst" () ((variant "MethodInstantiationSubst" (ConNamed (field "misTypeSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (field "misEffectSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "misAuthSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))))))) ())
(DData Public "MethodTrackedInstantiation" () ((variant "MethodTrackedInstantiation" (ConNamed (field "mtiBody" (TyCon "Mono")) (field "mtiForce" (TyCon "EffRow")) (field "mtiResidual" (TyApp (TyCon "List") (TyCon "AuthResidual"))) (field "mtiSubstitution" (TyCon "MethodInstantiationSubst"))))) ())
(DData Public "MethodReturnResolution" () ((variant "MethodReturnResolution" (ConNamed (field "mrrWanted" (TyCon "Wanted")) (field "mrrOutcome" (TyCon "SolverOutcome")) (field "mrrSelectedRow" (TyApp (TyCon "Option") (TyCon "ImplRow")))))) ())
(DData Public "MethodReturnRequest" () ((variant "MethodReturnRequest" (ConNamed (field "mrrIface" (TyCon "IfaceRef")) (field "mrrName" (TyCon "String")) (field "mrrTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "mrrType" (TyCon "Ty")) (field "mrrOccurrence" (TyCon "Mono")) (field "mrrEnclosing" (TyCon "String")) (field "mrrLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mrrScope" (TyCon "ScopeId")) (field "mrrGoalEv" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mrrQualifiedBody" (TyCon "Mono")) (field "mrrPredicateTemplate" (TyCon "MethodPredicateTemplate")) (field "mrrOmitted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mrrResolution" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MethodReturnResolution"))))))) ())
(DData Public "NumAnchorTestObservation" () ((variant "NumAnchorTestObservation" (ConNamed (field "natoCase" (TyCon "String")) (field "natoHasRow" (TyCon "Bool")) (field "natoIface" (TyCon "String")) (field "natoSchemeBody" (TyCon "String")) (field "natoDeclaredType" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "NumAnchorTestObservation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NumAnchorTestObservation" ((rf "natoCase" (PVar "$der$a0")) (rf "natoHasRow" (PVar "$der$a1")) (rf "natoIface" (PVar "$der$a2")) (rf "natoSchemeBody" (PVar "$der$a3")) (rf "natoDeclaredType" (PVar "$der$a4"))) false) (PRec "NumAnchorTestObservation" ((rf "natoCase" (PVar "$der$b0")) (rf "natoHasRow" (PVar "$der$b1")) (rf "natoIface" (PVar "$der$b2")) (rf "natoSchemeBody" (PVar "$der$b3")) (rf "natoDeclaredType" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "NumAnchorTestObservation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NumAnchorTestObservation" ((rf "natoCase" (PVar "$der$a0")) (rf "natoHasRow" (PVar "$der$a1")) (rf "natoIface" (PVar "$der$a2")) (rf "natoSchemeBody" (PVar "$der$a3")) (rf "natoDeclaredType" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NumAnchorTestObservation {")) (ELit (LString " natoCase = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", natoHasRow = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", natoIface = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", natoSchemeBody = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", natoDeclaredType = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "MethodRowTestObservation" () ((variant "MethodRowTestObservation" (ConNamed (field "mrtoSchemeIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mrtoSlotBoundIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSlotPositions" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSlotIdsAtPositions" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSlotArgumentIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoCounterBefore" (TyCon "Int")) (field "mrtoCounterAfterFirst" (TyCon "Int")) (field "mrtoCounterAfterSecond" (TyCon "Int")) (field "mrtoFirstSchemeIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mrtoSecondSchemeIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mrtoFirstRowSlotIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSecondRowSlotIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoRegistryAfterSecondSlotIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSameNameForward" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int")))) (field "mrtoSameNameReverse" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int")))) (field "mrtoConstantRowCount" (TyCon "Int")) (field "mrtoConstantSchemeIdCount" (TyCon "Int")) (field "mrtoConstantBodyIsFunction" (TyCon "Bool")) (field "mrtoConstantSlotCount" (TyCon "Int")) (field "mrtoAttributedRowCount" (TyCon "Int")) (field "mrtoAttributedParamIface" (TyCon "String")) (field "mrtoAttributedParamTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "mrtoNumAnchors" (TyApp (TyCon "List") (TyCon "NumAnchorTestObservation")))))) ())
(DImpl true "Eq" ((TyCon "MethodRowTestObservation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "MethodRowTestObservation" ((rf "mrtoSchemeIds" (PVar "$der$a0")) (rf "mrtoSlotBoundIds" (PVar "$der$a1")) (rf "mrtoSlotPositions" (PVar "$der$a2")) (rf "mrtoSlotIdsAtPositions" (PVar "$der$a3")) (rf "mrtoSlotArgumentIds" (PVar "$der$a4")) (rf "mrtoCounterBefore" (PVar "$der$a5")) (rf "mrtoCounterAfterFirst" (PVar "$der$a6")) (rf "mrtoCounterAfterSecond" (PVar "$der$a7")) (rf "mrtoFirstSchemeIds" (PVar "$der$a8")) (rf "mrtoSecondSchemeIds" (PVar "$der$a9")) (rf "mrtoFirstRowSlotIds" (PVar "$der$a10")) (rf "mrtoSecondRowSlotIds" (PVar "$der$a11")) (rf "mrtoRegistryAfterSecondSlotIds" (PVar "$der$a12")) (rf "mrtoSameNameForward" (PVar "$der$a13")) (rf "mrtoSameNameReverse" (PVar "$der$a14")) (rf "mrtoConstantRowCount" (PVar "$der$a15")) (rf "mrtoConstantSchemeIdCount" (PVar "$der$a16")) (rf "mrtoConstantBodyIsFunction" (PVar "$der$a17")) (rf "mrtoConstantSlotCount" (PVar "$der$a18")) (rf "mrtoAttributedRowCount" (PVar "$der$a19")) (rf "mrtoAttributedParamIface" (PVar "$der$a20")) (rf "mrtoAttributedParamTyparams" (PVar "$der$a21")) (rf "mrtoNumAnchors" (PVar "$der$a22"))) false) (PRec "MethodRowTestObservation" ((rf "mrtoSchemeIds" (PVar "$der$b0")) (rf "mrtoSlotBoundIds" (PVar "$der$b1")) (rf "mrtoSlotPositions" (PVar "$der$b2")) (rf "mrtoSlotIdsAtPositions" (PVar "$der$b3")) (rf "mrtoSlotArgumentIds" (PVar "$der$b4")) (rf "mrtoCounterBefore" (PVar "$der$b5")) (rf "mrtoCounterAfterFirst" (PVar "$der$b6")) (rf "mrtoCounterAfterSecond" (PVar "$der$b7")) (rf "mrtoFirstSchemeIds" (PVar "$der$b8")) (rf "mrtoSecondSchemeIds" (PVar "$der$b9")) (rf "mrtoFirstRowSlotIds" (PVar "$der$b10")) (rf "mrtoSecondRowSlotIds" (PVar "$der$b11")) (rf "mrtoRegistryAfterSecondSlotIds" (PVar "$der$b12")) (rf "mrtoSameNameForward" (PVar "$der$b13")) (rf "mrtoSameNameReverse" (PVar "$der$b14")) (rf "mrtoConstantRowCount" (PVar "$der$b15")) (rf "mrtoConstantSchemeIdCount" (PVar "$der$b16")) (rf "mrtoConstantBodyIsFunction" (PVar "$der$b17")) (rf "mrtoConstantSlotCount" (PVar "$der$b18")) (rf "mrtoAttributedRowCount" (PVar "$der$b19")) (rf "mrtoAttributedParamIface" (PVar "$der$b20")) (rf "mrtoAttributedParamTyparams" (PVar "$der$b21")) (rf "mrtoNumAnchors" (PVar "$der$b22"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a11")) (EVar "$der$b11"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a12")) (EVar "$der$b12"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a13")) (EVar "$der$b13"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a14")) (EVar "$der$b14"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a15")) (EVar "$der$b15"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a16")) (EVar "$der$b16"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a17")) (EVar "$der$b17"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a18")) (EVar "$der$b18"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a19")) (EVar "$der$b19"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a20")) (EVar "$der$b20"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a21")) (EVar "$der$b21"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a22")) (EVar "$der$b22"))))))))
(DImpl true "Debug" ((TyCon "MethodRowTestObservation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "MethodRowTestObservation" ((rf "mrtoSchemeIds" (PVar "$der$a0")) (rf "mrtoSlotBoundIds" (PVar "$der$a1")) (rf "mrtoSlotPositions" (PVar "$der$a2")) (rf "mrtoSlotIdsAtPositions" (PVar "$der$a3")) (rf "mrtoSlotArgumentIds" (PVar "$der$a4")) (rf "mrtoCounterBefore" (PVar "$der$a5")) (rf "mrtoCounterAfterFirst" (PVar "$der$a6")) (rf "mrtoCounterAfterSecond" (PVar "$der$a7")) (rf "mrtoFirstSchemeIds" (PVar "$der$a8")) (rf "mrtoSecondSchemeIds" (PVar "$der$a9")) (rf "mrtoFirstRowSlotIds" (PVar "$der$a10")) (rf "mrtoSecondRowSlotIds" (PVar "$der$a11")) (rf "mrtoRegistryAfterSecondSlotIds" (PVar "$der$a12")) (rf "mrtoSameNameForward" (PVar "$der$a13")) (rf "mrtoSameNameReverse" (PVar "$der$a14")) (rf "mrtoConstantRowCount" (PVar "$der$a15")) (rf "mrtoConstantSchemeIdCount" (PVar "$der$a16")) (rf "mrtoConstantBodyIsFunction" (PVar "$der$a17")) (rf "mrtoConstantSlotCount" (PVar "$der$a18")) (rf "mrtoAttributedRowCount" (PVar "$der$a19")) (rf "mrtoAttributedParamIface" (PVar "$der$a20")) (rf "mrtoAttributedParamTyparams" (PVar "$der$a21")) (rf "mrtoNumAnchors" (PVar "$der$a22"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodRowTestObservation {")) (ELit (LString " mrtoSchemeIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", mrtoSlotBoundIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", mrtoSlotPositions = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mrtoSlotIdsAtPositions = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", mrtoSlotArgumentIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", mrtoCounterBefore = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", mrtoCounterAfterFirst = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", mrtoCounterAfterSecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", mrtoFirstSchemeIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", mrtoSecondSchemeIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", mrtoFirstRowSlotIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString ", mrtoSecondRowSlotIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a11"))) (ELit (LString ", mrtoRegistryAfterSecondSlotIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a12"))) (ELit (LString ", mrtoSameNameForward = "))) (EApp (EVar "$core.debug") (EVar "$der$a13"))) (ELit (LString ", mrtoSameNameReverse = "))) (EApp (EVar "$core.debug") (EVar "$der$a14"))) (ELit (LString ", mrtoConstantRowCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a15"))) (ELit (LString ", mrtoConstantSchemeIdCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a16"))) (ELit (LString ", mrtoConstantBodyIsFunction = "))) (EApp (EVar "$core.debug") (EVar "$der$a17"))) (ELit (LString ", mrtoConstantSlotCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a18"))) (ELit (LString ", mrtoAttributedRowCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a19"))) (ELit (LString ", mrtoAttributedParamIface = "))) (EApp (EVar "$core.debug") (EVar "$der$a20"))) (ELit (LString ", mrtoAttributedParamTyparams = "))) (EApp (EVar "$core.debug") (EVar "$der$a21"))) (ELit (LString ", mrtoNumAnchors = "))) (EApp (EVar "$core.debug") (EVar "$der$a22"))) (ELit (LString " }"))))))))
(DData Public "CDeclaredPrefix" () ((variant "CDPUnknown" (ConPos)) (variant "CDPLen" (ConPos (TyCon "Int")))) ())
(DData Public "CDeclared" () ((variant "CDeclared" (ConNamed (field "cdSlots" (TyApp (TyCon "List") (TyCon "CSlot"))) (field "cdPrefix" (TyCon "CDeclaredPrefix")) (field "cdArgs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "ShadowDicts" () ((variant "ShadowDicts" (ConNamed (field "sdMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "sdIfaces" (TyApp (TyCon "List") (TyCon "IfaceRef"))) (field "sdArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "Predicate" () ((variant "Predicate" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "args" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "Provenance" () ((variant "POperator" (ConPos)) (variant "PNumLit" (ConPos)) (variant "PMethodOcc" (ConPos)) (variant "PCallSlot" (ConPos)) (variant "PSchemeReinst" (ConPos)) (variant "PMethodLevel" (ConPos))) ())
(DData Public "OblProjection" () ((variant "OpProjected" (ConPos)) (variant "OpMethodOcc" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "OpExactReturn" (ConPos (TyCon "MethodReturnRequest"))) (variant "OpNumLit" (ConPos (TyCon "Mono")))) ())
(DData Public "UObligation" () ((variant "UObligation" (ConNamed (field "pred" (TyCon "Predicate")) (field "originId" (TyCon "Int")) (field "prov" (TyCon "Provenance")) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "uoScope" (TyCon "ScopeId")) (field "oblProj" (TyCon "OblProjection"))))) ())
(DData Public "AbsorptionEvent" () ((variant "AbsorptionEvent" (ConNamed (field "atom" (TyCon "Atom")) (field "cell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "PendingDictApp" () ((variant "PendingDictApp" (ConNamed (field "pdaRoutesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "pdaEv" (TyCon "EvId")) (field "pdaMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "pdaIfaces" (TyApp (TyCon "List") (TyCon "IfaceRef"))) (field "pdaArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))) (field "pdaEncl" (TyCon "String")) (field "pdaLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "pdaAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "pdaScope" (TyCon "ScopeId")) (field "pdaCallee" (TyCon "String")) (field "pdaOccurrence" (TyCon "Mono"))))) ())
(DData Public "PendingMethodDict" () ((variant "PendingMethodDict" (ConNamed (field "pmdRoutesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "pmdEv" (TyCon "EvId")) (field "pmdSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "pmdEncl" (TyCon "String")) (field "pmdScope" (TyCon "ScopeId")) (field "pmdInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "ForeignSymbol" () ((variant "ForeignSymbol" (ConNamed (field "fsExtern" (TyCon "String")) (field "fsModule" (TyCon "String")) (field "fsHeads" (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))) ())
(DData Public "MethodRowUniverse" () ((variant "MethodRowUniverse" (ConNamed (field "mruRows" (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow"))) (field "mruIfaces" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mruSlots" (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "mruNumLit" (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))) (field "mruReturnPos" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "emptyMethodRowUniverse" (TyCon "MethodRowUniverse"))
(DFunDef false "emptyMethodRowUniverse" () (ERecordCreate "MethodRowUniverse" ((fa "mruRows" (EVar "regEmpty")) (fa "mruIfaces" (EVar "omEmpty")) (fa "mruSlots" (EVar "omEmpty")) (fa "mruNumLit" (EVar "None")) (fa "mruReturnPos" (EVar "omEmpty")))))
(DData Public "CrossRun" () ((variant "CrossRun" (ConNamed (field "universeMethodRowsRef" (TyApp (TyCon "Ref") (TyCon "MethodRowUniverse"))) (field "universeMethodDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "universeDataCtors" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant"))))))) (field "universeCtorPop" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))) (field "universeRecordPop" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))) (field "builtinClassesRef" (TyApp (TyCon "Ref") (TyCon "BuiltinClasses"))) (field "crossModuleFunPredicateSlotsRef" (TyApp (TyCon "Ref") (TyCon "FunSlotTable"))) (field "crossModuleFunPredicateSlotsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "crossModuleFunConstraintDeclaredRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))))) (field "crossModuleFunConstraintDeclaredQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyCon "CDeclaredPrefix")))) (field "crossModuleMethodPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "crossModuleMethodPredicateSlotsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "coreSchemeObligationsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "crossModuleSchemeOblsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "initOrdersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "storedReadsRef" (TyApp (TyCon "Ref") (TyCon "StoredTable"))) (field "foreignSymbolsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ForeignSymbol"))))))) ())
(DData Public "RecDictApp" () ((variant "RecDictApp" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "String") (TyCon "String") (TyCon "Mono") (TyCon "ScopeId") (TyCon "EvId")))) ())
(DData Public "JoinContext" () ((variant "JoinIf" (ConPos)) (variant "JoinElselessIf" (ConPos)) (variant "JoinList" (ConPos)) (variant "JoinCons" (ConPos)) (variant "JoinArray" (ConPos)) (variant "JoinMatch" (ConPos)) (variant "JoinArgument" (ConPos)) (variant "JoinClause" (ConPos)) (variant "JoinAppend" (ConPos))) ())
(DData Public "GraphMarks" () ((variant "GraphMarks" (ConNamed (field "mGoals" (TyCon "Int")) (field "mNumlit" (TyCon "Int"))))) ())
(DData Public "AssumptionTraceKind" () ((variant "ATDirectPredicate" (ConPos)) (variant "ATSuperclassProjection" (ConPos))) ())
(DImpl true "Eq" ((TyCon "AssumptionTraceKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ATDirectPredicate") (PCon "ATDirectPredicate")) () (EVar "True")) (arm (PTuple (PCon "ATSuperclassProjection") (PCon "ATSuperclassProjection")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AssumptionTraceKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ATDirectPredicate") () (ELit (LString "ATDirectPredicate"))) (arm (PCon "ATSuperclassProjection") () (ELit (LString "ATSuperclassProjection")))))))
(DData Public "AssumptionTraceEntry" () ((variant "AssumptionTraceEntry" (ConNamed (field "atGoalScope" (TyCon "ScopeId")) (field "atBinder" (TyCon "EvidenceBinderId")) (field "atKind" (TyCon "AssumptionTraceKind"))))) ())
(DData Public "NumericPredicateTraceStage" () ((variant "NPTProduced" (ConPos)) (variant "NPTChecked" (ConPos)) (variant "NPTReturn" (ConPos)) (variant "NPTArithmetic" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NumericPredicateTraceStage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NPTProduced") (PCon "NPTProduced")) () (EVar "True")) (arm (PTuple (PCon "NPTChecked") (PCon "NPTChecked")) () (EVar "True")) (arm (PTuple (PCon "NPTReturn") (PCon "NPTReturn")) () (EVar "True")) (arm (PTuple (PCon "NPTArithmetic") (PCon "NPTArithmetic")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NumericPredicateTraceStage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NPTProduced") () (ELit (LString "NPTProduced"))) (arm (PCon "NPTChecked") () (ELit (LString "NPTChecked"))) (arm (PCon "NPTReturn") () (ELit (LString "NPTReturn"))) (arm (PCon "NPTArithmetic") () (ELit (LString "NPTArithmetic")))))))
(DData Public "NumericPredicateTraceEntry" () ((variant "NumericPredicateTraceEntry" (ConNamed (field "nptStage" (TyCon "NumericPredicateTraceStage")) (field "nptPredicate" (TyCon "ClassPredicate")) (field "nptScope" (TyCon "ScopeId")) (field "nptOrigin" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "nptSelectedInterface" (TyApp (TyCon "Option") (TyCon "IfaceRef"))) (field "nptRoute" (TyApp (TyCon "Option") (TyCon "Route"))) (field "nptPrerequisites" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "MethodReturnTraceStage" () ((variant "MRTProduced" (ConPos)) (variant "MRTChecked" (ConPos)) (variant "MRTStamped" (ConPos))) ())
(DImpl true "Eq" ((TyCon "MethodReturnTraceStage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MRTProduced") (PCon "MRTProduced")) () (EVar "True")) (arm (PTuple (PCon "MRTChecked") (PCon "MRTChecked")) () (EVar "True")) (arm (PTuple (PCon "MRTStamped") (PCon "MRTStamped")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "MethodReturnTraceStage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MRTProduced") () (ELit (LString "MRTProduced"))) (arm (PCon "MRTChecked") () (ELit (LString "MRTChecked"))) (arm (PCon "MRTStamped") () (ELit (LString "MRTStamped")))))))
(DData Public "MethodReturnTraceEntry" () ((variant "MethodReturnTraceEntry" (ConNamed (field "mrtStage" (TyCon "MethodReturnTraceStage")) (field "mrtInterface" (TyCon "IfaceRef")) (field "mrtMethod" (TyCon "String")) (field "mrtArguments" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))) (field "mrtScope" (TyCon "ScopeId")) (field "mrtOrigin" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mrtGoal" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mrtPublished" (TyApp (TyCon "Option") (TyCon "EvVal"))) (field "mrtQualifiedBody" (TyApp (TyCon "Option") (TyCon "Mono"))) (field "mrtWanted" (TyApp (TyCon "Option") (TyCon "Wanted"))) (field "mrtOutcome" (TyApp (TyCon "Option") (TyCon "SolverOutcome"))) (field "mrtRoute" (TyApp (TyCon "Option") (TyCon "Route"))) (field "mrtPrerequisites" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "MethodReturnMemoView" () ((variant "MethodReturnMemoView" (ConNamed (field "mrmvInterface" (TyCon "String")) (field "mrmvMethod" (TyCon "String")) (field "mrmvArguments" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "mrmvOutcome" (TyCon "String")) (field "mrmvPrerequisites" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "mrmvEvidence" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "MethodReturnMemoView")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$a0")) (rf "mrmvMethod" (PVar "$der$a1")) (rf "mrmvArguments" (PVar "$der$a2")) (rf "mrmvOutcome" (PVar "$der$a3")) (rf "mrmvPrerequisites" (PVar "$der$a4")) (rf "mrmvEvidence" (PVar "$der$a5"))) false) (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$b0")) (rf "mrmvMethod" (PVar "$der$b1")) (rf "mrmvArguments" (PVar "$der$b2")) (rf "mrmvOutcome" (PVar "$der$b3")) (rf "mrmvPrerequisites" (PVar "$der$b4")) (rf "mrmvEvidence" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "MethodReturnMemoView")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$a0")) (rf "mrmvMethod" (PVar "$der$a1")) (rf "mrmvArguments" (PVar "$der$a2")) (rf "mrmvOutcome" (PVar "$der$a3")) (rf "mrmvPrerequisites" (PVar "$der$a4")) (rf "mrmvEvidence" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodReturnMemoView {")) (ELit (LString " mrmvInterface = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", mrmvMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", mrmvArguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mrmvOutcome = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", mrmvPrerequisites = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", mrmvEvidence = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "GivenEntry" () ((variant "GivenEntry" (ConNamed (field "geSlot" (TyCon "PredicateSlot")) (field "geBinder" (TyCon "EvidenceBinderId")) (field "geProvenance" (TyCon "GivenProvenance"))))) ())
(DData Public "ScopeGivens" () ((variant "ScopeGivens" (ConNamed (field "sgAll" (TyApp (TyCon "List") (TyCon "GivenEntry"))) (field "sgByIface" (TyApp (TyApp (TyCon "Map") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "GivenEntry"))))))) ())
(DData Public "GivenProvenance" () ((variant "DirectGiven" (ConPos)) (variant "ProjectedGiven" (ConPos (TyCon "EvidenceBinderId") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "GivenProvenance")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DirectGiven") (PCon "DirectGiven")) () (EVar "True")) (arm (PTuple (PCon "ProjectedGiven" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ProjectedGiven" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "EvCell" () ((variant "EvCell" (ConNamed (field "ecId" (TyCon "EvId")) (field "ecIface" (TyApp (TyCon "Ref") (TyCon "String"))) (field "ecArity" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (field "ecTag" (TyApp (TyCon "Ref") (TyCon "Route"))) (field "ecImpl" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "ecMeth" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "ecLoc" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Loc")))) (field "ecName" (TyApp (TyCon "Ref") (TyCon "String"))) (field "ecInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "SiteCell" () ((variant "OpSite" (ConPos (TyApp (TyCon "Ref") (TyCon "Route")) (TyCon "Loc"))) (variant "LitSite" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyApp (TyCon "Ref") (TyCon "Route")))) (variant "HeadSite" (ConPos (TyApp (TyCon "Ref") (TyCon "String"))))) ())
(DData Public "GraphRun" () ((variant "GraphRun" (ConNamed (field "tyvarCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "effvarCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "ctorExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "patternAuthIdsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "anyExistentialsRef" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "goals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Obligation")))) (field "numlitRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Route")))))) (field "numlitN" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "gGiven" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "ScopeGivens")))) (field "moduleRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "GraphMarks"))))) (field "stampCtxs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "StampCtx")))) (field "goalsN" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evBase" (TyCon "Int")) (field "evJudged" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evScopedJudged" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "evTable" (TyApp (TyCon "Ref") (TyCon "EvTable"))) (field "evCells" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "EvCell"))))) (field "siteCells" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyTuple (TyCon "EvId") (TyCon "SiteCell")))))) (field "scopeStore" (TyCon "ScopeStore")) (field "localAbs" (TyCon "LocalAbsState")) (field "grants" (TyCon "GrantState")) (field "binderPending" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingBinder")))) (field "binderRows" (TyApp (TyCon "Ref") (TyCon "BinderTypeTable"))) (field "binderLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "liveRoots" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono")))) (field "liveGoals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LiveGoal"))))))) ())
(DData Public "Lineage" () ((variant "Lineage" (ConNamed (field "lnEvCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "lnLocalAbs" (TyCon "LocalAbsState")) (field "lnGrants" (TyCon "GrantState")) (field "lnTyvarHigh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "lnEffvarHigh" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DData Public "Interners" () ((variant "Interners" (ConNamed (field "lineage" (TyCon "Lineage")) (field "externCatalog" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DData Public "PendingBinder" () ((variant "PendingBinder" (ConPos (TyCon "BinderId") (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool")))) ())
(DData Public "LitLocs" () ((variant "LitAt" (ConPos (TyCon "Loc"))) (variant "LitJoin" (ConPos (TyCon "LitLocs") (TyCon "LitLocs")))) ())
(DData Public "PendingJoin" () ((variant "PendingJoin" (ConNamed (field "pjResult" (TyCon "Mono")) (field "pjValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))) (field "pjLevel" (TyCon "Int")) (field "pjContext" (TyCon "JoinContext")) (field "pjCollector" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))))) ())
(DData Public "CheckRunSeed" () ((variant "CheckRunSeed" (ConNamed (field "crsOracle" (TyCon "Oracle")) (field "crsWarnings" (TyApp (TyCon "List") (TyCon "TcDiag")))))) ())
(DData Public "ModuleCtx" () ((variant "ModuleCtx" (ConNamed (field "mcCells" (TyCon "ModuleCells")) (field "mcGraph" (TyCon "GraphCtx")) (field "mcLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mcJudged" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "HeldFieldRead" () ((variant "HeldFieldRead" (ConPos (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool") (TyFun (TyCon "Unit") (TyCon "Unit"))))) ())
(DData Public "LiveMembers" () ((variant "LiveMembers" (ConNamed (field "lmMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "lmCells" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (field "lmIds" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "noLiveMembers" (TyCon "LiveMembers"))
(DFunDef false "noLiveMembers" () (ERecordCreate "LiveMembers" ((fa "lmMonos" (EListLit)) (fa "lmCells" (EListLit)) (fa "lmIds" (EVar "omEmpty")))))
(DData Public "ModuleCells" () ((variant "ModuleCells" (ConNamed (field "currentScope" (TyApp (TyCon "Ref") (TyCon "ScopeCursor"))) (field "admittedOccObls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "curEffect" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow")))) (field "effectSummaries" (TyApp (TyCon "SummarySolver") (TyCon "ObligationSite"))) (field "pendingJoinsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingJoin")))) (field "pendingJoinRoots" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "fileValueFlows" (TyApp (TyCon "Windowed") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) (field "openEffectScopes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "OpenEffectScope")))) (field "fileBoundCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileBoundCandidate")))) (field "moduleBoundCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileBoundCandidate")))) (field "ownCalls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "OwnCall")))) (field "rigidEffvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rigidAuthvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "effectSitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "openRowSites" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow") (TyCon "Loc"))))) (field "rowFailureReportedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrorKeySetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "escapedExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "openedAuthvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "indexSubstitutedRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "extendedBindersRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "displayHiddenBindersRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "openedExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (field "openedExistentialsStackRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))) (field "recordPopRef" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))) (field "fieldOwnersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "dataParamKindsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dataParamNameIndexRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) (field "dataParamPolarityIdxRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))))) (field "dataParamPolarityRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))) (field "dataParamRowAtomsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (field "aliasTableRef" (TyApp (TyCon "Ref") (TyCon "AliasTable"))) (field "numLitFromIntAnchorRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))) (field "bodyImplEnvRef" (TyApp (TyCon "Ref") (TyCon "ImplEnv"))) (field "malformedHeadsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))) (field "methodAliasEntriesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "NameIndex") (TyCon "MethodEntry")))) (field "methodScopeCtxRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath")) (TyCon "Int"))))) (field "methodScopeMemoRef" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "MethodScope"))) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "MethodScope"))))) (field "aliasMethodOriginsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "NameIndex") (TyCon "String")))) (field "implObls" (TyApp (TyCon "Windowed") (TyCon "UObligation"))) (field "poisonedVars" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "deferrableVarIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "liveMembersRef" (TyApp (TyCon "Ref") (TyCon "LiveMembers"))) (field "quiescentGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "GoalWindow") (TyCon "UObligation"))))) (field "heldLiveGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "GoalWindow") (TyCon "UObligation"))))) (field "heldWrittenGoals" (TyApp (TyCon "Windowed") (TyCon "HeldWrittenGoal"))) (field "annotatedGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AnnotatedGoal")))) (field "determinedRowsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "declaredSigVarIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "tupleCallCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))) (field "numlitVarLocs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit")))) (field "patLitPending" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "patLitOpen" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono")))) (field "patLitDeferred" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "matchChecksDeferred" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "wholeLabelReads" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "WholeLabelRead"))))) (field "bindersWarned" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "indexDiscardsHeld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "ModuleCtx") (TyCon "Expr"))))) (field "fieldReadsHeld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "HeldFieldRead")))) (field "numlitRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "wideLitRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "numlitOpen" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "LitLocs")))) (field "numlitOpLocs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit")))) (field "numlitCtxTags" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "JoinContext")))) (field "localBindRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LocalBinder")))) (field "localSchemesOut" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "ctorsOut" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))) (field "seedOut" (TyApp (TyCon "Ref") (TyCon "ModuleSeed"))) (field "funPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))) (field "funPredicateSlotsIdxRef" (TyApp (TyCon "Ref") (TyCon "PredicateSlotIndex"))) (field "statedContextRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "StatedContext")))) (field "funConstraintDeclaredRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))))) (field "funConstraintDeclaredMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix"))))) (field "currentImportDefinersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "currentImportOriginsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "importedSchemeOblsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "obls" (TyApp (TyCon "Windowed") (TyCon "UObligation"))) (field "absorptions" (TyApp (TyCon "Windowed") (TyCon "AbsorptionEvent"))) (field "schemeObligationsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))))) (field "schemeDefIdsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "methodPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "methodPredicateSlotsMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "currentFn" (TyApp (TyCon "Ref") (TyCon "String"))) (field "residualUnivRef" (TyApp (TyCon "Ref") (TyCon "ImplUniverse"))) (field "promotedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "fieldOwnerModulesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "fieldOwnerReachRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrors" (TyApp (TyCon "Windowed") (TyCon "TcDiag"))) (field "typeErrorMsgSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrorSitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ReportSites")))) (field "exprPartsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Loc")))))) (field "ambiguitySitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Bool")))) (field "ambiguityVarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "errorsDetected" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "explainedSpans" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "performingLocals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "BinderId") (TyCon "String"))))) (field "occursCheckFailed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "currentLevel" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "markingRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "ModuleMarking")))) (field "standaloneValuesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "methodDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "matchOracle" (TyApp (TyCon "Ref") (TyCon "Oracle"))) (field "matchWarnings" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "sigNameSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "sigTyMapRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Ty")))) (field "currentModuleRef" (TyApp (TyCon "Ref") (TyCon "String"))) (field "invocationBasisRef" (TyApp (TyCon "Ref") (TyCon "InvocationBasis"))) (field "ownPopsRef" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))))))) ())
(DData Public "ReqWalk" () ((variant "ReqWalk" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Int"))) (TyCon "Int") (TyCon "WalkMemo")))) ())
(DData Public "MintMarks" () ((variant "MintMarks" (ConNamed (field "mmTyvars" (TyCon "Int")) (field "mmEffvars" (TyCon "Int"))))) ())
(DData Public "WalkMemo" () ((variant "WalkMemo" (ConNamed (field "wmMarks" (TyCon "MintMarks")) (field "wmRoutes" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RouteWalkEntry"))))) (field "wmJudged" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "wmSolved" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SolvedGoalEntry"))))) (field "wmFollowed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "wmStopped" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Public "SolvedGoalEntry" () ((variant "SolvedGoalEntry" (ConNamed (field "sgeIface" (TyCon "IfaceRef")) (field "sgeGoals" (TyApp (TyCon "List") (TyCon "Mono"))) (field "sgeResiduals" (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))) ())
(DData Public "RouteWalkEntry" () ((variant "RouteWalkEntry" (ConNamed (field "rweIface" (TyCon "IfaceRef")) (field "rweGoals" (TyApp (TyCon "List") (TyCon "Mono"))) (field "rweRow" (TyApp (TyCon "Option") (TyCon "ImplRow"))) (field "rweEncl" (TyCon "String")) (field "rweScope" (TyCon "ScopeId")) (field "rweRoutes" (TyApp (TyCon "List") (TyCon "Route"))) (field "rweInner" (TyCon "Inner"))))) ())
(DData Public "ReqStep" () ((variant "ReqOn" (ConPos (TyCon "ReqWalk"))) (variant "ReqCycle" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "ReqDeep" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "ReqStopped" (ConPos))) ())
(DData Public "PublishedInvocationView" () ((variant "PublishedInvocationView" (ConPos (TyApp (TyCon "List") (TyCon "PubScheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) ())
(DData Public "InvocationView" () ((variant "InvocationView" (ConPos (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) ())
(DData Public "InvocationBasis" () ((variant "CheckedBasis" (ConPos (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (variant "RecordedBasis" (ConPos (TyCon "InvocationView")))) ())
(DData Public "SigVars" () ((variant "SigVars" (ConNamed (field "svRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "svAuths" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (field "svKinds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "svAlias" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DData Public "AliasUse" () ((variant "AliasUse" (ConNamed (field "auName" (TyCon "String")) (field "auLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "auLabels" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))) (field "auGiven" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))) (field "auWithin" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DData Public "ValueScheme" () ((variant "ValueScheme" (ConNamed (field "vsScheme" (TyCon "Scheme")) (field "vsDeclared" (TyApp (TyCon "Option") (TyCon "CDeclared")))))) ())
(DData Public "EnvBinding" () ((variant "EnvBinding" (ConNamed (field "ebValue" (TyCon "ValueScheme")) (field "ebMethodRow" (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))) (field "ebStandalone" (TyApp (TyCon "Option") (TyCon "ValueScheme"))) (field "ebBuiltBy" (TyApp (TyCon "Option") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))))) ())
(DData Public "TcEnv" () ((variant "TcEnv" (ConNamed (field "teVars" (TyApp (TyCon "OrdMap") (TyCon "EnvBinding"))) (field "teCtors" (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))) (field "teAlphaLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "teIsLocal" (TyApp (TyCon "OrdMap") (TyCon "Bool"))) (field "teDyn" (TyCon "DynCtx"))))) ())
(DData Public "DoCtx" () ((variant "DoCtx" (ConNamed (field "doLoc" (TyCon "Loc")) (field "doDeferred" (TyCon "Bool")) (field "doReported" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "doUnitReported" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Public "GroupCtx" () ((variant "GroupCtx" (ConNamed (field "gcPendingEscapes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingEscape")))) (field "gcDeferredEscapes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))) (field "gcBodyRows" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Ty") (TyCon "EffRow")))))) (field "gcDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))) ())
(DData Public "WholeLabelRead" () ((variant "WholeLabelRead" (ConNamed (field "wrFn" (TyCon "String")) (field "wrOrder" (TyCon "String")) (field "wrLabel" (TyCon "String")) (field "wrWhy" (TyApp (TyCon "Option") (TyCon "PathRefusal"))) (field "wrLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "wrDeclared" (TyApp (TyCon "Option") (TyCon "Bool"))) (field "wrAwaited" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))) ())
(DData Public "PendingEscape" () ((variant "PendingEscape" (ConNamed (field "peMember" (TyCon "String")) (field "peLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "peMessage" (TyCon "String")) (field "peExtras" (TyApp (TyCon "List") (TyCon "Atom")))))) ())
(DData Public "PinWatch" () ((variant "PinWatch" (ConNamed (field "pwVars" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))) (field "pwRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "pwPins" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))) ())
(DData Public "ArgumentRead" () ((variant "WholeArgument" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono"))) (variant "PartOfArgument" (ConPos (TyCon "Mono")))) ())
(DData Public "DynCtx" () ((variant "DynCtx" (ConNamed (field "dcJoin" (TyApp (TyCon "Option") (TyCon "JoinContext"))) (field "dcNonCovariant" (TyCon "Bool")) (field "dcDo" (TyApp (TyCon "Option") (TyCon "DoCtx"))) (field "dcMethodMismatch" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcCallee" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcArgument" (TyApp (TyCon "Option") (TyCon "ArgumentRead"))) (field "dcBuilding" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Mono")))) (field "dcTupleCall" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "dcBlame" (TyApp (TyCon "Option") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "dcPins" (TyApp (TyCon "Option") (TyCon "PinWatch"))) (field "dcGroup" (TyApp (TyCon "Option") (TyCon "GroupCtx"))) (field "dcPerformSites" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "dcForcing" (TyCon "Bool")) (field "dcBody" (TyApp (TyCon "Option") (TyCon "Expr"))) (field "dcModule" (TyCon "ModuleCtx"))))) ())
(DTypeSig true "dynFor" (TyFun (TyCon "ModuleCtx") (TyCon "DynCtx")))
(DFunDef false "dynFor" ((PVar "mctx")) (ERecordCreate "DynCtx" ((fa "dcJoin" (EVar "None")) (fa "dcNonCovariant" (EVar "False")) (fa "dcDo" (EVar "None")) (fa "dcMethodMismatch" (EVar "None")) (fa "dcCallee" (EVar "None")) (fa "dcArgument" (EVar "None")) (fa "dcBuilding" (EVar "None")) (fa "dcTupleCall" (EVar "None")) (fa "dcBlame" (EVar "None")) (fa "dcPins" (EVar "None")) (fa "dcGroup" (EVar "None")) (fa "dcPerformSites" (EVar "None")) (fa "dcForcing" (EVar "False")) (fa "dcBody" (EVar "None")) (fa "dcModule" (EVar "mctx")))))
(DData Public "SiteCtx" () ((variant "SiteCtx" (ConNamed (field "sxSite" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "sxInner" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Inner")))) (field "sxModule" (TyCon "ModuleCtx"))))) ())
(DTypeSig true "siteFor" (TyFun (TyCon "ModuleCtx") (TyCon "SiteCtx")))
(DFunDef false "siteFor" ((PVar "mctx")) (ERecordCreate "SiteCtx" ((fa "sxSite" (EVar "None")) (fa "sxInner" (EVar "None")) (fa "sxModule" (EVar "mctx")))))
(DData Public "LocalAbs" () ((variant "LocalAbs" (ConNamed (field "laScope" (TyCon "ScopeId")) (field "laSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "laParams" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "LocalAbsState" () ((variant "LocalAbsState" (ConNamed (field "lasBinders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "LocalAbs"))))) (field "lasRecOccs" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EvId") (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "lasNext" (TyApp (TyCon "Ref") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Int"))))) (field "lasMinted" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "lasQuantified" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DData Public "GrantBinder" () ((variant "TopGrantBinder" (ConPos (TyCon "String") (TyCon "String"))) (variant "LocalGrantBinder" (ConPos (TyCon "String"))) (variant "BodyGrantBinder" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DData Public "GrantOcc" () ((variant "GrantOcc" (ConNamed (field "goCallee" (TyCon "String")) (field "goCells" (TyApp (TyCon "List") (TyCon "Authority"))) (field "goRecIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "goTrailing" (TyApp (TyCon "Option") (TyCon "Int"))) (field "goChain" (TyApp (TyCon "List") (TyCon "GrantBinder"))) (field "goTails" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow"))))))) ())
(DData Public "MethodGrant" () ((variant "MethodGrant" (ConNamed (field "mgArity" (TyCon "Int")) (field "mgNames" (TyApp (TyCon "List") (TyCon "String"))) (field "mgTails" (TyCon "Int"))))) ())
(DData Public "GrantCallee" () ((variant "SourceCallee" (ConPos)) (variant "FileExternCallee" (ConPos)) (variant "NoGrantCallee" (ConPos))) ())
(DData Public "GrantState" () ((variant "GrantState" (ConNamed (field "gsOccs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "GrantOcc")))) (field "gsGrantOnly" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "gsTopIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "gsLocalIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "gsMethods" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "MethodGrant")))) (field "gsBodies" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "GrantBinder")))) (field "gsLastInst" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) (field "gsLastMethodInst" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) (field "gsSourceless" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "gsFresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "gsBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsValueBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsPassingModule" (TyApp (TyCon "Ref") (TyCon "String"))) (field "gsPassingValueBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsPlacedValues" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "gsPlacedBodies" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig true "grantTopKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "grantTopKey" ((PVar "mid") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig true "setGrantIds" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit"))))
(DFunDef false "setGrantIds" ((PVar "table") (PTuple (PVar "key") (PList))) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EVar "table") "value"))))
(DFunDef false "setGrantIds" ((PVar "table") (PTuple (PVar "key") (PVar "ids"))) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "ids")) (EFieldAccess (EVar "table") "value"))))
(DTypeSig true "methodGrantKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodGrantKey" ((PVar "ifaceWord") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ifaceWord"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DData Public "CtorFieldConflict" () ((variant "CtorWithholds" (ConPos (TyCon "String"))) (variant "CtorSlotsDiffer" (ConPos (TyCon "String") (TyCon "Int") (TyCon "String") (TyCon "Int"))) (variant "CtorTypesDiffer" (ConPos (TyCon "String") (TyCon "Mono") (TyCon "String") (TyCon "Mono")))) ())
(DData Public "BuiltinClass" () ((variant "BNum" (ConPos)) (variant "BEq" (ConPos)) (variant "BOrd" (ConPos)) (variant "BSemigroup" (ConPos))) ())
(DData Public "BuiltinClasses" () ((variant "BuiltinClasses" (ConNamed (field "bcNum" (TyCon "TyConOrigin")) (field "bcEq" (TyCon "TyConOrigin")) (field "bcOrd" (TyCon "TyConOrigin")) (field "bcSemigroup" (TyCon "TyConOrigin")) (field "bcNumPresent" (TyCon "Bool")) (field "bcEqPresent" (TyCon "Bool")) (field "bcOrdPresent" (TyCon "Bool")) (field "bcSemigroupPresent" (TyCon "Bool")) (field "bcPreludeSeeded" (TyCon "Bool"))))) ())
(DData Public "AdmittedAnswer" () ((variant "Selects" (ConPos (TyCon "IfaceRef") (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "SelectsNothing" (ConPos)) (variant "Undecided" (ConPos)) (variant "Unroutable" (ConPos (TyCon "IfaceRef")))) ())
(DData Public "SelectedValueOccurrence" () ((variant "SelectedValueOccurrence" (ConNamed (field "svoScheme" (TyCon "Scheme")) (field "svoInstance" (TyCon "MethodTrackedInstantiation")) (field "svoDicts" (TyCon "ShadowDicts"))))) ())
(DData Public "ExistentialScope" () ((variant "ExistentialScope" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Int")))) ())
(DData Public "RecordSubst" () ((variant "RecordSubst" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority")))))) ())
(DData Public "NumBoundaryDisposition" () ((variant "NumBoundaryOwnedMember" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedGroup" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedScc" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedMethodBody" (ConPos (TyCon "Int")))) ())
(DData Public "NumBoundary" () ((variant "NumBoundary" (ConNamed (field "nbDisposition" (TyCon "NumBoundaryDisposition")) (field "nbMembers" (TyApp (TyCon "List") (TyCon "Mono"))) (field "nbSurvivingIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "nbDefaultObls" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "nbAmbiguityObls" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "nbGuard" (TyCon "NumGuard"))))) ())
(DData Public "NumGuard" () ((variant "NumGuard" (ConNamed (field "ngGoals" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "ngRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ngOuterBelow" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Public "ArmedGuard" () ((variant "ArmedGuard" (ConNamed (field "agWindow" (TyCon "GoalWindow")) (field "agRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "agOuterBelow" (TyApp (TyCon "Option") (TyCon "Int"))) (field "agWithheld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "ArgRw" () ((variant "ArgRw" (ConPos (TyFun (TyCon "String") (TyCon "Bool")) (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))) (TyFun (TyCon "String") (TyCon "Bool"))))) ())
(DData Public "MethodTemplateGivenResult" () ((variant "MethodTemplateGivenNone" (ConPos)) (variant "MethodTemplateGivenOne" (ConPos (TyCon "GivenEntry"))) (variant "MethodTemplateGivenMany" (ConPos))) ())
(DData Public "CohImpl" () ((variant "CohImpl" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "MStep" ("k" "g" "s") ((variant "MVar" (ConPos (TyVar "k"))) (variant "MKids" (ConPos (TyApp (TyCon "List") (TyTuple (TyVar "g") (TyVar "s"))))) (variant "MOk" (ConPos)) (variant "MFail" (ConPos))) ())
(DData Public "CohScan" () ((variant "CohScan" (ConPos (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))) ())
(DData Public "CohSweep" () ((variant "CohSweepOwn" (ConPos)) (variant "CohSweepGlobal" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DData Public "KeyEntry" () ((variant "KeyEntry" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyCon "Ty") (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Int")))) ())
(DData Public "Undetermined" () ((variant "KeepNone" (ConPos)) (variant "CountImpls" (ConPos (TyCon "IfaceRef"))) (variant "CommitSuper" (ConPos))) ())
(DData Public "EntailKind" () ((variant "EKReturn" (ConPos (TyCon "Mono") (TyCon "Bool"))) (variant "EKNumReturn" (ConPos (TyCon "ClassPredicate") (TyCon "Mono") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "EKNestedTop" (ConPos (TyCon "IfaceRef") (TyCon "Undetermined") (TyCon "ReqWalk") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "EKArg" (ConPos (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "EKOp" (ConPos (TyCon "Bool"))) (variant "EKPredicateOp" (ConPos (TyCon "Bool") (TyCon "ClassPredicate")))) ())
(DData Public "ImplUniverse" () ((variant "ImplUniverse" (ConPos (TyCon "ImplScope") (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow")) (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))))) ())
(DData Public "GoalReach" () ((variant "ReachNone" (ConPos)) (variant "ReachOne" (ConPos (TyCon "ImplRow"))) (variant "ReachMany" (ConPos))) ())
(DData Public "LiveGoal" () ((variant "LiveGoal" (ConNamed (field "lgModule" (TyCon "String")) (field "lgBinding" (TyCon "Int")) (field "lgVerdict" (TyCon "HeldVerdict")) (field "lgGoal" (TyCon "UObligation"))))) ())
(DData Public "HeldVerdict" () ((variant "HeldUndetermined" (ConPos (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "GoalWindow"))) (variant "HeldWritten" (ConPos (TyCon "WrittenContext")))) ())
(DData Public "GoalWindow" () ((variant "GoalWindow" (ConNamed (field "gwGoals" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "UObligation")))) (field "gwByIndex" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "UObligation"))) (field "gwByVar" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) (field "gwPredsByVar" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))) ())
(DData Public "DeclaringBinder" () ((variant "DeclaredBySignature" (ConPos)) (variant "DeclaredByMethod" (ConPos (TyCon "String") (TyCon "Ty"))) (variant "DeclaredByAnnotation" (ConPos (TyCon "ScopeId")))) ())
(DData Public "WrittenContext" () ((variant "WrittenContext" (ConNamed (field "wcBinder" (TyCon "DeclaringBinder")) (field "wcVarMaps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))) (field "wcVars" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wcRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wcGivens" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "wcReported" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))) ())
(DData Public "HeldWrittenGoal" () ((variant "HeldWrittenGoal" (ConNamed (field "hwContext" (TyCon "WrittenContext")) (field "hwGoal" (TyCon "UObligation")) (field "hwFrozen" (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))))))) ())
(DData Public "AnnotatedGoal" () ((variant "AnnotatedGoal" (ConNamed (field "agContext" (TyCon "WrittenContext")) (field "agGoal" (TyCon "UObligation"))))) ())
(DData Public "SuperGoalEntry" () ((variant "SuperGoalEntry" (ConNamed (field "sgWalk" (TyCon "ReqWalk")) (field "sgIface" (TyCon "IfaceRef")) (field "sgArgs" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "ScopedImplMethod" () ((variant "ScopedImplMethod" (ConNamed (field "simMethod" (TyCon "ImplMethod")) (field "simScope" (TyCon "ScopeId"))))) ())
(DData Public "MethodBodyKind" () ((variant "ImplBody" (ConPos (TyCon "ImplBodySite"))) (variant "DefaultBody" (ConPos))) ())
(DData Public "FileBoundCandidate" () ((variant "FunctionInSlot" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono") (TyCon "ScopeId"))) (variant "InstanceOf" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono") (TyCon "ScopeId"))) (variant "ComposedOf" (ConPos (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Mono") (TyCon "ScopeId"))) (variant "CalledAtRow" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId") (TyCon "Bool"))) (variant "FunctionBody" (ConPos (TyCon "Expr") (TyCon "Int") (TyCon "Mono") (TyCon "ScopeId"))) (variant "ForcedBody" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId"))) (variant "PackedFlow" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) ())
(DData Public "OwnCall" () ((variant "OwnCall" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId") (TyCon "Expr")))) ())
(DData Public "HeadScope" () ((variant "HeadHolds" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "HeadShapeDiffers" (ConPos)) (variant "HeadRowsDiffer" (ConPos))) ())
(DData Public "HeadUse" () ((variant "JudgesHead" (ConPos)) (variant "ReadsHead" (ConPos))) ())
(DData Public "QualifierDebt" () ((variant "QualifierTop" (ConPos (TyCon "Authority"))) (variant "QualifierSame" (ConPos (TyCon "Authority") (TyCon "Authority")))) ())
(DData Public "OpenEffectScope" () ((variant "OpenEffectScope" (ConNamed (field "oesFlows" (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono"))) (TyCon "Int"))) (field "oesImplObls" (TyCon "Int")) (field "oesObls" (TyCon "Int")) (field "oesHeld" (TyCon "Int"))))) ())
(DData Public "ImplBodySite" () ((variant "ImplBodySite" (ConNamed (field "ibImplTvMap" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "ibHeadSig" (TyCon "SigVars")) (field "ibHeadMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "ibRequires" (TyApp (TyCon "List") (TyCon "Require"))) (field "ibScope" (TyCon "ScopeId"))))) ())
(DData Public "MethodBodyInstance" () ((variant "MethodBodyInstance" (ConNamed (field "mbiExpected" (TyCon "Mono")) (field "mbiContractForce" (TyCon "EffRow")) (field "mbiCheckedForce" (TyFun (TyCon "Unit") (TyCon "EffRow"))) (field "mbiSigVars" (TyCon "SigVars")) (field "mbiSurvivors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mbiDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mbiNamedVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))) ())
(DData Public "MethodBodyCheck" () ((variant "MethodBodyCheck" (ConNamed (field "mbcLaundered" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "Atom")))) (field "mbcEagerIndexed" (TyApp (TyCon "List") (TyCon "String"))) (field "mbcPerformedAt" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "HeadVarRoot" () ((variant "TypeVarRoot" (ConPos (TyCon "Int"))) (variant "RowVarRoot" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "HeadVarRoot")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TypeVarRoot" (PVar "$der$a0")) (PCon "TypeVarRoot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "RowVarRoot" (PVar "$der$a0")) (PCon "RowVarRoot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "DeclaredIndices" () ((variant "DeclaredIndices" (ConNamed (field "dxRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "dxAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DData Public "ScopedMember" () ((variant "ScopedMember" (ConNamed (field "smName" (TyCon "String")) (field "smMono" (TyCon "Mono")) (field "smOwned" (TyCon "BindingSummary")) (field "smDeclared" (TyApp (TyCon "Ref") (TyCon "DeclaredIndices"))) (field "smDeclaredVars" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (field "smSigned" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "smRecursive" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "EnvBinding")))) (field "smForce" (TyApp (TyCon "Option") (TyCon "EffRow"))) (field "smForceBound" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "EffRow")))) (field "smScope" (TyCon "ScopeId"))))) ())
(DData Public "ConstraintReg" () ((variant "ConstraintReg" (ConNamed (field "crName" (TyCon "String")) (field "crScope" (TyCon "ScopeId")) (field "crSigVars" (TyCon "SigVars")) (field "crIfaceMonos" (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) (field "crArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "ScopedScheme" () ((variant "ScopedScheme" (ConNamed (field "ssName" (TyCon "String")) (field "ssScheme" (TyCon "Scheme")) (field "ssScope" (TyCon "ScopeId"))))) ())
(DData Public "BindingRole" () ((variant "RoleQuantifies" (ConPos)) (variant "RoleMonomorphic" (ConPos)) (variant "RoleDeclared" (ConPos))) ())
(DData Public "ModuleBindings" () ((variant "ModuleBindings" (ConNamed (field "mbSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "mbStandaloneSchemes" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "mbMethodContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))))) ())
(DData Public "ExportBinding" () ((variant "ExportBinding" (ConNamed (field "xbScheme" (TyCon "Scheme")) (field "xbStandalone" (TyApp (TyCon "Option") (TyCon "Scheme"))) (field "xbExtern" (TyCon "Bool")) (field "xbDictionary" (TyCon "Bool"))))) ())
(DData Public "LocalBinder" () ((variant "LocalBinder" (ConNamed (field "lbName" (TyCon "String")) (field "lbLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "lbMono" (TyCon "Mono")) (field "lbContext" (TyApp (TyCon "List") (TyCon "VecObl")))))) ())
(DData Public "ModuleSeed" () ((variant "ModuleSeed" (ConNamed (field "msSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "msImportedValues" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "msImportedNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msImportedExterns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msImportedDictNames" (TyApp (TyCon "List") (TyCon "String"))) (field "msSuppliers" (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String")))))))) ())
(DData Public "PreludePreamble" () ((variant "PreludePreamble" (ConNamed (field "ppEnvAcc" (TyCon "DeclEnvAcc")) (field "ppMarkFacts" (TyCon "PreludeMarkFacts"))))) ())
(DData Public "GraphOut" () ((variant "GOutDiags" (ConPos)) (variant "GOutTrees" (ConPos))) ())
(DData Public "ModuleServe" ("e") ((variant "ModuleServe" (ConNamed (field "msServed" (TyApp (TyCon "List") (TyCon "String"))) (field "msFrozen" (TyCon "Int")) (field "msStep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "ServeStep") (TyVar "e"))))))))) ())
(DData Public "ServeStep" ("e") ((variant "ServeHit" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyVar "e") (TyApp (TyCon "ModuleServe") (TyVar "e")))) (variant "ServeCheck" (ConPos (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "e"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "e"))) (TyApp (TyCon "ModuleServe") (TyVar "e")))))))))) ())
(DData Public "GraphDrive" () ((variant "GraphDrive" (ConNamed (field "gdPerMod" (TyApp (TyCon "List") (TyCon "ModDiags"))) (field "gdCoreSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "gdCoreContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))) (field "gdCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "gdModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "gdResidual" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "gdEvTable" (TyCon "EvTable")) (field "gdDispositions" (TyCon "DispositionTable")) (field "gdBinders" (TyCon "BinderTypeTable")) (field "gdReport" (TyCon "TcReport")) (field "gdGraph" (TyCon "GraphCtx")) (field "gdOutputs" (TyCon "DriveOutputs"))))) ())
(DData Public "ElabFacts" () ((variant "ElabFacts" (ConNamed (field "efManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "efBinders" (TyCon "BinderTypeTable")) (field "efEntryOutcome" (TyCon "EntryOutcome")) (field "efInitOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig true "elabFactsOf" (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "BinderTypeTable") (TyCon "ElabFacts"))))
(DFunDef false "elabFactsOf" ((PVar "outputs") (PVar "binders")) (ERecordCreate "ElabFacts" ((fa "efManifests" (EFieldAccess (EVar "outputs") "doManifests")) (fa "efBinders" (EVar "binders")) (fa "efEntryOutcome" (EFieldAccess (EVar "outputs") "doEntryOutcome")) (fa "efInitOrders" (EFieldAccess (EVar "outputs") "doInitOrders")))))
(DData Public "ElabResult" () ((variant "ElabResult" (ConNamed (field "erCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "erModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "erPerModule" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))) (field "erResidual" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "erEvidence" (TyCon "EvTable")) (field "erDispositions" (TyCon "DispositionTable")) (field "erFacts" (TyCon "ElabFacts"))))) ())
(DData Public "MarkCtx" () ((variant "MarkCtx" (ConNamed (field "mcRp" (TyFun (TyCon "String") (TyCon "Bool"))) (field "mcAn" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DData Public "StampStep" () ((variant "SSNumlitFloats" (ConPos)) (variant "SSReturnSites" (ConPos)) (variant "SSBinopSites" (ConPos)) (variant "SSUnopSites" (ConPos)) (variant "SSArithSites" (ConPos)) (variant "SSArgStamps" (ConPos)) (variant "SSRecDictApps" (ConPos)) (variant "SSDictApps" (ConPos)) (variant "SSMethodDicts" (ConPos))) ())
(DData Public "StampCtx" () ((variant "StampCtx" (ConNamed (field "scModule" (TyCon "String")) (field "scModuleCtx" (TyCon "ModuleCtx")) (field "scRpNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scGoals" (TyApp (TyCon "List") (TyCon "Obligation"))) (field "scNumlits" (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Route"))))) (field "scLiveLocs" (TyApp (TyCon "List") (TyCon "String"))) (field "scInit" (TyApp (TyCon "Option") (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))))) ())
(DData Public "DrainFinding" () ((variant "DrainFinding" (ConNamed (field "dfModule" (TyCon "String")) (field "dfDiag" (TyCon "TcDiag")) (field "dfVerdict" (TyCon "Bool")) (field "dfLive" (TyCon "Bool"))))) ())
(DData Public "MarkSets" () ((variant "MarkSets" (ConNamed (field "msReturnMarks" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msArgMarks" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msPreludeDictNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msScopeClass" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))) (field "msAliasKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))) (field "msReference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))) (field "msNamespace" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))) (field "msSpellings" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String"))))) (field "msDeclared" (TyFun (TyCon "Ident") (TyCon "Bool")))))) ())
(DData Public "AliasKeyBinding" () ((variant "AliasKeyValue" (ConPos)) (variant "AliasKeyMethod" (ConPos (TyCon "Ident"))) (variant "AliasKeyAmbiguous" (ConPos (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "String")))) (variant "AliasKeyUnknown" (ConPos))) ())
(DImpl true "Eq" ((TyCon "AliasKeyBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AliasKeyValue") (PCon "AliasKeyValue")) () (EVar "True")) (arm (PTuple (PCon "AliasKeyMethod" (PVar "$der$a0")) (PCon "AliasKeyMethod" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "AliasKeyAmbiguous" (PVar "$der$a0") (PVar "$der$a1")) (PCon "AliasKeyAmbiguous" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AliasKeyUnknown") (PCon "AliasKeyUnknown")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AliasKeyBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "AliasKeyValue") () (ELit (LString "AliasKeyValue"))) (arm (PCon "AliasKeyMethod" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AliasKeyMethod ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "AliasKeyAmbiguous" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AliasKeyAmbiguous ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AliasKeyUnknown") () (ELit (LString "AliasKeyUnknown")))))))
(DData Public "ScopeClass" () ((variant "ScopeValue" (ConPos)) (variant "ScopeMethod" (ConPos)) (variant "ScopeOther" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ScopeClass")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ScopeValue") (PCon "ScopeValue")) () (EVar "True")) (arm (PTuple (PCon "ScopeMethod") (PCon "ScopeMethod")) () (EVar "True")) (arm (PTuple (PCon "ScopeOther") (PCon "ScopeOther")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScopeClass")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ScopeValue") () (ELit (LString "ScopeValue"))) (arm (PCon "ScopeMethod") () (ELit (LString "ScopeMethod"))) (arm (PCon "ScopeOther") () (ELit (LString "ScopeOther")))))))
(DData Public "GraphPreamble" () ((variant "GraphPreamble" (ConNamed (field "gpRuntimeSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "gpCoreSchemes" (TyCon "ModuleBindings")) (field "gpCorePub" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))) (field "gpCoreContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))) (field "gpCoreTree" (TyApp (TyCon "List") (TyCon "Decl"))) (field "gpMarkSets" (TyCon "MarkSets")) (field "gpCoreCtx" (TyCon "ModuleCtx"))))) ())
(DData Public "PreludeMarkFacts" () ((variant "PreludeMarkFacts" (ConNamed (field "pmfReturnPos" (TyApp (TyCon "List") (TyCon "String"))) (field "pmfMethodConstraints" (TyApp (TyCon "List") (TyCon "String"))) (field "pmfArgDispatch" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "pmfArgDispatchById" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "pmfConstrainedNames" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "ModuleMarking" () ((variant "ModuleMarking" (ConNamed (field "mmCtx" (TyCon "MarkCtx")) (field "mmTop" (TyApp (TyCon "OrdMap") (TyCon "NameRef"))) (field "mmDictSet" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "mmUserNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mmExterns" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "refBindingId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Int")))))
(DFunDef false "refBindingId" ((PVar "mctx") (PVar "x") (PCon "Global" PWild)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value"))))
(DFunDef false "refBindingId" (PWild PWild (PCon "Local" PWild)) (ELit (LInt 0)))
(DData Public "PassEvidence" () ((variant "PassEvidence" (ConPos (TyCon "EvIndex") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "EvVal")))))) ())
(DData Public "PassMethod" () ((variant "PassMethod" (ConPos (TyCon "String") (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))) ())
(DData Public "Accumulate" () ((variant "AccumulateNone" (ConPos)) (variant "AccumulateBoth" (ConPos))) ())
(DData Public "ModulePlace" () ((variant "LastModule" (ConPos)) (variant "NotLastModule" (ConPos))) ())
(DData Public "FoldPlan" ("e" "acc") ((variant "FoldPlan" (ConNamed (field "fpAccumulate" (TyCon "Accumulate")) (field "fpWorker" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyVar "e") (TyCon "ModuleCtx"))))))))) (field "fpCollect" (TyFun (TyCon "ModulePlace") (TyFun (TyCon "String") (TyFun (TyVar "e") (TyFun (TyVar "acc") (TyVar "acc")))))) (field "fpBaseSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "fpCoreV" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))) ())
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "BinderId" true) (mem "NameRef" true) (mem "Ns" false) (mem "SiblingPair" true) (mem "Ty" true) (mem "UsePath" false) (mem "TyConOrigin" true) (mem "Ident" true) (mem "Route" true) (mem "EvId" true) (mem "EvVal" true) (mem "EvTable" false) (mem "Arm" true) (mem "Expr" true) (mem "Loc" true) (mem "Field" true) (mem "Variant" true) (mem "Require" true) (mem "Super" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Decl" true) (mem "TabKey" true) (mem "EffParamTy" true))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "Tyvar" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "PathRefusal" true))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "SummarySolver" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true) (mem "SolverEvidence" true))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true) (mem "SolverOutcome" true) (mem "Wanted" true))))
(DUse false (UseGroup ("types" "registry") ((mem "regEmpty" false) (mem "RegKey" false) (mem "Registry" false) (mem "HeadKey" true) (mem "MultiRegistry" false) (mem "SpellingPop" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeCursor" true) (mem "ScopeStore" false))))
(DUse false (UseGroup ("types" "report_sites") ((mem "ReportSites" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "ModDiags" false) (mem "PubScheme" true) (mem "CompletedMains" false) (mem "TcReport" false) (mem "EntryOutcome" false) (mem "noEntryOutcome" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderTypeTable" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false) (mem "OracleAcc" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestSelector" false) (mem "ManifestRequest" false) (mem "CapabilityManifest" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "EvIndex" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredTable" false))))
(DData Public "ObligationSite" () ((variant "ObligationSite" (ConNamed (field "osLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "osBody" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "osFn" (TyCon "String")) (field "osCovering" (TyCon "Bool"))))) ())
(DData Public "RecordInfo" () ((variant "RecordInfo" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "OrdMap") (TyCon "Mono"))))) ())
(DData Public "Kind" () ((variant "KType" (ConPos)) (variant "KRow" (ConPos)) (variant "KAuth" (ConPos (TyCon "EffLabel") (TyCon "Bool"))) (variant "KArrow" (ConPos (TyCon "Kind") (TyCon "Kind")))) ())
(DData Public "Polarity" () ((variant "PCo" (ConPos)) (variant "PContra" (ConPos)) (variant "PInv" (ConPos)) (variant "PPhantom" (ConPos))) ())
(DData Public "SiteKind" () ((variant "SKReturn" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono"))) (variant "SKAdmittedReturn" (ConPos (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono"))) (variant "SKExactReturn" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "MethodReturnRequest"))) (variant "SKNumReturn" (ConPos (TyCon "ClassPredicate") (TyCon "Mono"))) (variant "SKArg" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "SKOp" (ConPos)) (variant "SKPredicateOp" (ConPos (TyCon "ClassPredicate")))) ())
(DData Public "PendingEntry" () ((variant "PendingEntry" (ConPos (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Route")) (TyCon "Mono") (TyCon "String") (TyCon "SiteKind") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ScopeId") (TyCon "EvId")))) ())
(DData Public "GoalKind" () ((variant "GKReturnSite" (ConPos)) (variant "GKArgStamp" (ConPos)) (variant "GKBinopSite" (ConPos)) (variant "GKUnopSite" (ConPos)) (variant "GKArithSite" (ConPos)) (variant "GKDictApp" (ConPos)) (variant "GKMethodDict" (ConPos)) (variant "GKRecDictApp" (ConPos))) ())
(DData Public "EvDest" () ((variant "EvRoute" (ConPos (TyApp (TyCon "Ref") (TyCon "Route")))) (variant "EvRoutes" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "GoalPayload" () ((variant "GPSite" (ConPos (TyCon "String") (TyCon "Mono") (TyCon "SiteKind"))) (variant "GPArith" (ConPos (TyCon "Mono"))) (variant "GPDictApp" (ConPos (TyCon "PendingDictApp"))) (variant "GPMethodDict" (ConPos (TyCon "PendingMethodDict"))) (variant "GPRecDictApp" (ConPos (TyCon "RecDictApp")))) ())
(DData Public "Obligation" () ((variant "Obligation" (ConNamed (field "oKind" (TyCon "GoalKind")) (field "oDest" (TyCon "EvDest")) (field "oEv" (TyCon "EvId")) (field "oNode" (TyCon "EvId")) (field "oEncl" (TyCon "String")) (field "oLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "oScope" (TyCon "ScopeId")) (field "oPayload" (TyCon "GoalPayload")) (field "oInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "DeclEnvModule" () ((variant "DeclEnvModule" (ConNamed (field "demOrd" (TyCon "Int")) (field "demId" (TyCon "String")) (field "demDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "demPubDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "demKindEntries" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "demSiblingOrd" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Public "DeclEnvs" () ((variant "DeclEnvs" (ConNamed (field "deModules" (TyApp (TyCon "List") (TyCon "DeclEnvModule"))) (field "deOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "deDefiners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (field "deAmbigValues" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "deAllDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "deData" (TyCon "DataEnv")) (field "deImpls" (TyCon "ImplEnv")) (field "deIfaces" (TyCon "ClassEnv")) (field "deMethods" (TyCon "MethodEnv")) (field "deKindsBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "deNameIndexBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) (field "dePolaritiesBefore" (TyApp (TyCon "OrdMap") (TyCon "PolarityTable"))) (field "deAtomsBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (field "deOwnersBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "deOwnerModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "deReach" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "deScopes" (TyApp (TyCon "OrdMap") (TyCon "ImplScope"))) (field "deAliasesBefore" (TyApp (TyCon "OrdMap") (TyCon "AliasTable"))) (field "deAliasesByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))))) (field "deAliasesAcyclic" (TyCon "Bool")) (field "deOverlayIdx" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))))))) ())
(DData Public "OverlayHit" () ((variant "OverlayHit" (ConNamed (field "ohRow" (TyCon "DeclEnvModule")) (field "ohPublic" (TyCon "Bool")) (field "ohDecl" (TyCon "Decl"))))) ())
(DData Public "DeclEnvAcc" () ((variant "DeclEnvAcc" (ConNamed (field "daOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "daDefiners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (field "daAmbig" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "daData" (TyCon "DataEnv")) (field "daImpls" (TyCon "ImplAcc")) (field "daIfaces" (TyCon "ClassEnv")) (field "daMethods" (TyCon "MethodEnv")) (field "daSeeds" (TyCon "DeclEnvSeedAcc")) (field "daPolarity" (TyTuple (TyCon "PolarityTable") (TyApp (TyCon "OrdMap") (TyCon "PolarityTable")))) (field "daOwnerModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "DeclEnvSeedAcc" () ((variant "DeclEnvSeedAcc" (ConNamed (field "dsKAcc" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "dsOAcc" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "dsNAcc" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dsKinds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dsOwners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "dsNames" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))) ())
(DData Public "DataTypeDecl" () ((variant "DataTypeDecl" (ConNamed (field "dtKey" (TyCon "TabKey")) (field "dtName" (TyCon "String")) (field "dtOrigin" (TyCon "TyConOrigin")) (field "dtParams" (TyApp (TyCon "List") (TyCon "String"))) (field "dtVariants" (TyApp (TyCon "List") (TyCon "Variant")))))) ())
(DData Public "AliasDecl" () ((variant "AliasDecl" (ConNamed (field "adKey" (TyCon "TabKey")) (field "adName" (TyCon "String")) (field "adParams" (TyApp (TyCon "List") (TyCon "String"))) (field "adRhs" (TyCon "Ty")) (field "adOrd" (TyCon "Int"))))) ())
(DData Public "DataEnv" () ((variant "DataEnv" (ConNamed (field "deTypes" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "DataTypeDecl")))) (field "deCtorIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Variant"))))) (field "deRecordIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyApp (TyCon "List") (TyCon "Field")))))) (field "deFieldOwnerIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String"))))) (field "deAliases" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))))))) ())
(DData Public "AliasTable" () ((variant "AliasTable" (ConNamed (field "atRows" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))) (field "atByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))) (field "atRowLed" (TyCon "Bool"))))) ())
(DData Public "InstRef" () ((variant "InstRef" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "ImplRow" () ((variant "ImplRow" (ConPos (TyCon "Int") (TyCon "InstRef") (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource")))) ())
(DData Public "ImplEnv" () ((variant "ImplEnv" (ConNamed (field "ieRows" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "ieRequiring" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "ieOwned" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow")))) (field "ieConcrete" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieHeadless" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieByHead" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieRequiringByHead" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieScope" (TyCon "ImplScope")) (field "ieMalformedHeads" (TyCon "Bool")) (field "ieWrongCount" (TyApp (TyCon "List") (TyCon "ImplRow")))))) ())
(DData Public "ImplScope" () ((variant "ScopeAll" (ConPos)) (variant "ScopeReach" (ConPos (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) ())
(DData Public "ImplAcc" () ((variant "ImplAcc" (ConNamed (field "iaEnv" (TyCon "ImplEnv")) (field "iaSeq" (TyCon "Int"))))) ())
(DData Public "CeRow" () ((variant "CeRow" (ConPos (TyCon "RegKey") (TyCon "Int") (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "List") (TyCon "Super")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "ClassEnv" () ((variant "ClassEnv" (ConNamed (field "ceRows" (TyApp (TyCon "List") (TyCon "CeRow"))) (field "ceByKey" (TyApp (TyCon "Registry") (TyCon "CeRow"))) (field "ceAcyclic" (TyCon "Bool"))))) ())
(DTypeAlias true "MethodEntry" () (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DTypeAlias true "PolarityTable" () (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DData Public "MethodRow" () ((variant "MethodRow" (ConNamed (field "mrIdent" (TyCon "Ident")) (field "mrOrd" (TyCon "Int")) (field "mrIface" (TyCon "RegKey")) (field "mrEntry" (TyCon "MethodEntry"))))) ())
(DData Public "MethodEnv" () ((variant "MethodEnv" (ConNamed (field "meByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow")))) (field "meExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))) (field "meIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "meIfaceKeys" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))) (field "meCoreIfaceSet" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "meSubjectExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))) (field "meSubjectIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))) ())
(DData Public "MethodScope" () ((variant "MsAbsent" (ConPos)) (variant "MsOne" (ConPos (TyCon "MethodRow"))) (variant "MsMany" (ConPos (TyApp (TyCon "List") (TyCon "IfaceRef"))))) ())
(DData Public "GraphCtx" () ((variant "GraphCtx" (ConNamed (field "crossRun" (TyCon "CrossRun")) (field "graphRun" (TyCon "GraphRun")) (field "effectDomains" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))) (field "effectDomainIndex" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Param")))) (field "config" (TyApp (TyCon "Ref") (TyCon "TcConfig"))) (field "trace" (TyApp (TyCon "Option") (TyCon "TraceSink"))) (field "graphRejected" (TyApp (TyCon "List") (TyCon "String"))) (field "declEnvsRef" (TyApp (TyCon "Ref") (TyCon "DeclEnvs"))) (field "abstractRecordTypesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "argDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "dictEligibleRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "dictEligibleSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "builtinExternNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "promotionHarvestRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "mainSchemeRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Scheme")))) (field "markSetsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MarkSets")))) (field "typeErrorsSticky" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "typeErrorsStickyDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))) ())
(DData Public "TcConfig" () ((variant "TcConfig" (ConNamed (field "tcIoJoin" (TyApp (TyCon "List") (TyCon "Atom"))) (field "tcIoJoinProfile" (TyCon "String")) (field "tcStdlibOwned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tcFlatEntryIsStdlib" (TyCon "Bool")) (field "tcIncrements" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tcKey" (TyCon "String")) (field "tcSibling" (TyApp (TyCon "List") (TyCon "SiblingPair")))))) ())
(DData Public "SelectionNote" () ((variant "SelectionNote" (ConNamed (field "snIface" (TyCon "IfaceRef")) (field "snArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "snCandidates" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "snChosen" (TyApp (TyCon "Option") (TyCon "ImplRow")))))) ())
(DTypeAlias true "DispatchRecorder" () (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "SelectionNote")) (TyFun (TyApp (TyCon "List") (TyCon "Obligation")) (TyCon "Unit")))))
(DData Public "DeclarationNote" () ((variant "DeclarationNote" (ConNamed (field "dnVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "dnImpl" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplSource"))))))) ())
(DData Public "DispatchTrace" () ((variant "DispatchTrace" (ConNamed (field "dtRecorder" (TyCon "DispatchRecorder")) (field "dtSelections" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SelectionNote"))))) (field "dtDeclarations" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "DeclarationNote"))))))) ())
(DData Public "TraceSink" () ((variant "TraceSink" (ConNamed (field "tsAssumptionEnabled" (TyCon "Bool")) (field "tsAssumptionEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AssumptionTraceEntry")))) (field "tsNumericPredicateEnabled" (TyCon "Bool")) (field "tsNumericPredicateEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "NumericPredicateTraceEntry")))) (field "tsMethodReturnEnabled" (TyCon "Bool")) (field "tsMethodReturnEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "MethodReturnTraceEntry")))) (field "tsDispatch" (TyApp (TyCon "Option") (TyCon "DispatchTrace")))))) ())
(DData Public "DriveInputs" () ((variant "DriveInputs" (ConNamed (field "diExecutedMainDriver" (TyApp (TyCon "Option") (TyCon "EntryKey"))) (field "diManifestRequests" (TyApp (TyCon "List") (TyCon "ManifestSelector"))) (field "diStdlibOwned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "diIncrements" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "diFlatEntryIsStdlib" (TyCon "Bool")) (field "diTrace" (TyApp (TyCon "Option") (TyCon "TraceSink"))) (field "diIoJoinGrants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy")))) (field "diProfileName" (TyCon "String")) (field "diPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "diSibling" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "diRejected" (TyApp (TyCon "List") (TyCon "String"))) (field "diScopeAnswers" (TyApp (TyCon "Option") (TyCon "ScopeAnswers")))))) ())
(DData Public "ScopeAnswers" () ((variant "ScopeAnswers" (ConNamed (field "saScopeClass" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))) (field "saAliasKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))) (field "saReference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))) (field "saNamespace" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))) (field "saSpellings" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String"))))) (field "saPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeAnswer"))) (field "saRuntime" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeAlias true "PreludeAnswer" () (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DTypeSig true "scopeAnswersIn" (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScopeAnswers"))))
(DFunDef false "scopeAnswersIn" () (EApp (EVar "okOr") (ELit (LString "drive entered with no scope answers (no `withRejected` filled its inputs)"))))
(DTypeSig true "driveScopeAnswers" (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyCon "ScopeAnswers")))
(DFunDef false "driveScopeAnswers" ((PVar "answers")) (EMatch (EApp (EVar "scopeAnswersIn") (EVar "answers")) (arm (PCon "Ok" (PVar "found")) () (EVar "found")) (arm (PCon "Err" (PVar "gap")) () (EApp (EVar "panic") (EVar "gap")))))
(DTypeSig true "drivePrelude" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeAnswer"))))
(DFunDef false "drivePrelude" ((PVar "inputs") (PVar "core")) (EApp (EFieldAccess (EApp (EVar "driveScopeAnswers") (EFieldAccess (EVar "inputs") "diScopeAnswers")) "saPrelude") (EVar "core")))
(DData Public "StepKeys" () ((variant "Recording" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))) (variant "ServingWithin" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (variant "RecordingWithFiles" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingWithTrees" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingForFiles" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingWithValues" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "CompletedMains"))) (variant "ReadOnly" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))) (variant "ReadOnlyTrees" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "DriveArgs" () ((variant "DriveArgs" (ConNamed (field "daInputs" (TyCon "DriveInputs")) (field "daValueMain" (TyCon "Bool")) (field "daExecutes" (TyApp (TyCon "Option") (TyCon "String"))) (field "daPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "daKeyed" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "StepKeys")))) (field "daRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "daCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "daModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DData Public "DriveOutputs" () ((variant "DriveOutputs" (ConNamed (field "doManifestRequests" (TyApp (TyCon "List") (TyCon "ManifestRequest"))) (field "doManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "doEntryOutcome" (TyCon "EntryOutcome")) (field "doHadTypeErrors" (TyCon "Bool")) (field "doHadMatchWarnings" (TyCon "Bool")) (field "doInvocationView" (TyCon "InvocationView")) (field "doGrantsEnabled" (TyCon "Bool")) (field "doEffectDomains" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))) (field "doStickyDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "doIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "doFfiAliases" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (field "doOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "doEffvarNext" (TyCon "Int")) (field "doServed" (TyApp (TyCon "List") (TyCon "String"))) (field "doInitOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "doCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))))))) ())
(DTypeSig true "emptyDriveOutputs" (TyFun (TyCon "Unit") (TyCon "DriveOutputs")))
(DFunDef false "emptyDriveOutputs" (PWild) (ERecordCreate "DriveOutputs" ((fa "doManifestRequests" (EListLit)) (fa "doManifests" (EListLit)) (fa "doEntryOutcome" (EVar "noEntryOutcome")) (fa "doHadTypeErrors" (EVar "False")) (fa "doHadMatchWarnings" (EVar "False")) (fa "doInvocationView" (EApp (EApp (EApp (EVar "InvocationView") (EListLit)) (EListLit)) (EListLit))) (fa "doGrantsEnabled" (EVar "False")) (fa "doEffectDomains" (EListLit)) (fa "doStickyDiags" (EListLit)) (fa "doIfaceExports" (EVar "omEmpty")) (fa "doFfiAliases" (EListLit)) (fa "doOrdIndex" (EVar "omEmpty")) (fa "doEffvarNext" (ELit (LInt 0))) (fa "doServed" (EListLit)) (fa "doInitOrders" (EListLit)) (fa "doCarried" (EVar "omEmpty")))))
(DTypeSig true "withPublishedManifests" (TyFun (TyApp (TyCon "List") (TyCon "ManifestRequest")) (TyFun (TyApp (TyCon "List") (TyCon "CapabilityManifest")) (TyFun (TyCon "DriveOutputs") (TyCon "DriveOutputs")))))
(DFunDef false "withPublishedManifests" ((PVar "requests") (PVar "manifests") (PVar "outputs")) (ERecordUpdate (EVar "outputs") ((fa "doManifestRequests" (EVar "requests")) (fa "doManifests" (EVar "manifests")))))
(DTypeSig true "manifestDriverFor" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "EntryKey")))))
(DFunDef false "manifestDriverFor" (PWild (PCon "Some" (PVar "name"))) (EApp (EVar "Some") (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (EVar "name"))))))
(DFunDef false "manifestDriverFor" ((PVar "inputs") (PCon "None")) (EFieldAccess (EVar "inputs") "diExecutedMainDriver"))
(DData Public "Windowed" ("a") ((variant "Windowed" (ConNamed (field "items" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (field "n" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "resting" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Resting") (TyVar "a")))))))) ())
(DData Public "Resting" ("a") ((variant "Resting" (ConNamed (field "rsFrom" (TyCon "Int")) (field "rsTo" (TyCon "Int")) (field "rsLive" (TyApp (TyCon "List") (TyVar "a"))) (field "rsOlder" (TyApp (TyCon "List") (TyVar "a"))) (field "rsOn" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))))))) ())
(DData Public "CSlot" () ((variant "CSlot" (ConNamed (field "csIface" (TyCon "IfaceRef")) (field "csId" (TyCon "Int"))))) ())
(DData Public "PredicateSlotArgs" () ((variant "PSArgsUnknown" (ConPos)) (variant "PSArgsKnown" (ConPos (TyApp (TyCon "List") (TyCon "Mono"))))) ())
(DData Public "PredicateSlot" () ((variant "PredicateSlot" (ConNamed (field "psIface" (TyCon "IfaceRef")) (field "psArgs" (TyCon "PredicateSlotArgs")) (field "psBoundIds" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Public "StatedContext" () ((variant "StatedContext" (ConNamed (field "scSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "scTypes" (TyApp (TyCon "List") (TyCon "Mono"))) (field "scGives" (TyCon "Bool"))))) ())
(DTypeSig true "predicateSlotsWithoutArgs" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))
(DFunDef false "predicateSlotsWithoutArgs" ((PVar "slots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ERecordCreate "PredicateSlot" ((fa "psIface" (EFieldAccess (EVar "s") "psIface")) (fa "psArgs" (EVar "PSArgsUnknown")) (fa "psBoundIds" (EFieldAccess (EVar "s") "psBoundIds")))))) (EVar "slots")))
(DTypeSig true "predicateSlotRowWithoutArgs" (TyFun (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "predicateSlotRowWithoutArgs" ((PVar "entry")) (EIf (EApp (EApp (EDictApp "any") (EVar "slotCarriesArgs")) (EApp (EVar "snd") (EVar "entry"))) (ETuple (EApp (EVar "fst") (EVar "entry")) (EApp (EVar "predicateSlotsWithoutArgs") (EApp (EVar "snd") (EVar "entry")))) (EVar "entry")))
(DTypeSig false "slotCarriesArgs" (TyFun (TyCon "PredicateSlot") (TyCon "Bool")))
(DFunDef false "slotCarriesArgs" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "psArgs") (arm (PCon "PSArgsKnown" PWild) () (EVar "True")) (arm (PCon "PSArgsUnknown") () (EVar "False"))))
(DData Abstract "FunSlotTable" () ((variant "FunSlotTable" (ConNamed (field "fstRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "fstFirst" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))) ())
(DTypeSig true "funSlotTableOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "FunSlotTable")))
(DFunDef false "funSlotTableOf" ((PVar "rows")) (EApp (EApp (EVar "funSlotTablePrepend") (EVar "rows")) (EVar "funSlotTableEmpty")))
(DTypeSig false "funSlotTableEmpty" (TyCon "FunSlotTable"))
(DFunDef false "funSlotTableEmpty" () (ERecordCreate "FunSlotTable" ((fa "fstRows" (EListLit)) (fa "fstFirst" (EVar "omEmpty")))))
(DTypeSig true "funSlotTablePrepend" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable"))))
(DFunDef false "funSlotTablePrepend" ((PVar "front") (PVar "t")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EVar "predicateSlotRowWithoutArgs")) (EVar "front"))) (DoExpr (ERecordUpdate (EVar "t") ((fa "fstRows" (EBinOp "++" (EVar "rows") (EFieldAccess (EVar "t") "fstRows"))) (fa "fstFirst" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "rows"))) (EFieldAccess (EVar "t") "fstFirst"))))))))
(DTypeSig true "funSlotTableWithout" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable"))))
(DFunDef false "funSlotTableWithout" ((PVar "dropped") (PVar "t")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "dropped") (EApp (EVar "fst") (EVar "row"))))) (EFieldAccess (EVar "t") "fstRows")) (arm (PList) () (EVar "t")) (arm (PVar "gone") () (ERecordUpdate (EVar "t") ((fa "fstRows" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "dropped") (EApp (EVar "fst") (EVar "row")))))) (EFieldAccess (EVar "t") "fstRows"))) (fa "fstFirst" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "index") (PVar "row")) (EApp (EApp (EVar "omDelete") (EApp (EVar "fst") (EVar "row"))) (EMethodRef "index")))) (EFieldAccess (EVar "t") "fstFirst")) (EVar "gone"))))))))
(DTypeSig true "funSlotTableAfterModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "FunSlotTable") (TyCon "FunSlotTable")))))
(DFunDef false "funSlotTableAfterModule" ((PVar "rows") (PVar "own") (PVar "t")) (ERecordCreate "FunSlotTable" ((fa "fstRows" (EVar "rows")) (fa "fstFirst" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "entries") (EApp (EApp (EVar "omMapValues") (EVar "predicateSlotsWithoutArgs")) (EVar "own")))) (EFieldAccess (EVar "t") "fstFirst"))))))
(DTypeSig true "funSlotRows" (TyFun (TyCon "FunSlotTable") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "funSlotRows" ((PVar "t")) (EFieldAccess (EVar "t") "fstRows"))
(DTypeSig true "funSlotRowsNamed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "funSlotRowsNamed" ((PVar "names") (PVar "t")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "t") "fstFirst")))) (EApp (EVar "omKeys") (EVar "names"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "names")))) (EFieldAccess (EVar "t") "fstRows")) (EListLit)))
(DData Abstract "QualTable" ("a") ((variant "QualTable" (ConNamed (field "qtRows" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))) (field "qtModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))))))) ())
(DData Private "QualModule" ("a") ((variant "QualModule" (ConNamed (field "qmRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))) (field "qmNamed" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a"))))))) ())
(DTypeSig true "qualEmpty" (TyApp (TyCon "QualTable") (TyVar "a")))
(DFunDef false "qualEmpty" () (ERecordCreate "QualTable" ((fa "qtRows" (EListLit)) (fa "qtModules" (EVar "omEmpty")))))
(DTypeSig true "qualTableOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyApp (TyCon "QualTable") (TyVar "a"))))
(DFunDef false "qualTableOf" ((PVar "rows")) (EApp (EApp (EVar "qualPrepend") (EVar "rows")) (EVar "qualEmpty")))
(DTypeSig true "qualPrepend" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "QualTable") (TyVar "a")))))
(DFunDef false "qualPrepend" ((PList) (PVar "t")) (EVar "t"))
(DFunDef false "qualPrepend" ((PVar "front") (PVar "t")) (ERecordCreate "QualTable" ((fa "qtRows" (EBinOp "++" (EVar "front") (EFieldAccess (EVar "t") "qtRows"))) (fa "qtModules" (EApp (EApp (EApp (EMethodRef "fold") (EVar "fileQualRow")) (EFieldAccess (EVar "t") "qtModules")) (EApp (EVar "reverseL") (EVar "front")))))))
(DTypeSig false "fileQualRow" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))) (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "QualModule") (TyVar "a"))))))
(DFunDef false "fileQualRow" ((PVar "modules") (PTuple (PTuple (PVar "mid") (PVar "name")) (PVar "payload"))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (ERecordCreate "QualModule" ((fa "qmRows" (EListLit)) (fa "qmNamed" (EVar "omEmpty")))))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "modules")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ERecordCreate "QualModule" ((fa "qmRows" (EBinOp "::" (ETuple (EVar "name") (EVar "payload")) (EFieldAccess (EVar "known") "qmRows"))) (fa "qmNamed" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "payload") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "known") "qmNamed"))))) (EFieldAccess (EVar "known") "qmNamed")))))) (EVar "modules")))))
(DTypeSig true "qualRows" (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")))))
(DFunDef false "qualRows" ((PVar "t")) (EFieldAccess (EVar "t") "qtRows"))
(DTypeSig true "qualModuleRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "qualModuleRows" ((PVar "mid") (PVar "t")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "t") "qtModules")) (arm (PCon "Some" (PVar "m")) () (EFieldAccess (EVar "m") "qmRows")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "qualRowsAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "qualRowsAt" ((PVar "mid") (PVar "name") (PVar "t")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "t") "qtModules")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "m") "qmNamed")))) (arm (PCon "None") () (EListLit))))
(DData Abstract "PredicateSlotIndex" () ((variant "PredicateSlotIndex" (ConNamed (field "psxOwn" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (field "psxOwnRows" (TyCon "Int")) (field "psxMasked" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "psxBase" (TyCon "FunSlotTable"))))) ())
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
(DTypeSig true "predicateSlotIndexOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyCon "PredicateSlotIndex")))
(DFunDef false "predicateSlotIndexOf" ((PVar "rows")) (EFieldAccess (EApp (EApp (EApp (EVar "predicateSlotSeed") (EVar "rows")) (EVar "omEmpty")) (EVar "funSlotTableEmpty")) "pssIndex"))
(DData Public "PredicateSlotSeed" () ((variant "PredicateSlotSeed" (ConNamed (field "pssRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "pssIndex" (TyCon "PredicateSlotIndex"))))) ())
(DTypeSig true "predicateSlotSeed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FunSlotTable") (TyCon "PredicateSlotSeed")))))
(DFunDef false "predicateSlotSeed" ((PVar "own") (PVar "masked") (PVar "base")) (EBlock (DoLet false false (PVar "rows") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "base") "fstFirst")))) (EApp (EVar "omKeys") (EVar "masked"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "masked"))))) (EFieldAccess (EVar "base") "fstRows")) (EFieldAccess (EVar "base") "fstRows"))) (DoLet false false (PVar "index") (ERecordCreate "PredicateSlotIndex" ((fa "psxOwn" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "own"))) (EVar "omEmpty"))) (fa "psxOwnRows" (EApp (EMethodRef "length") (EVar "own"))) (fa "psxMasked" (EVar "masked")) (fa "psxBase" (EVar "base"))))) (DoExpr (ERecordCreate "PredicateSlotSeed" ((fa "pssRows" (EBinOp "++" (EVar "own") (EVar "rows"))) (fa "pssIndex" (EMethodRef "index")))))))
(DTypeSig true "predicateSlotIndexLookup" (TyFun (TyCon "String") (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))))
(DFunDef false "predicateSlotIndexLookup" ((PVar "k") (PVar "x")) (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "x") "psxOwn"))) (ELam (PWild) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EVar "x") "psxMasked")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EFieldAccess (EVar "x") "psxBase") "fstFirst"))))))
(DTypeSig true "predicateSlotIndexInsert" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyFun (TyCon "PredicateSlotIndex") (TyCon "PredicateSlotIndex")))))
(DFunDef false "predicateSlotIndexInsert" ((PVar "k") (PVar "slots") (PVar "x")) (ERecordUpdate (EVar "x") ((fa "psxOwn" (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "slots")) (EFieldAccess (EVar "x") "psxOwn"))) (fa "psxOwnRows" (EBinOp "+" (EFieldAccess (EVar "x") "psxOwnRows") (ELit (LInt 1)))))))
(DTypeSig true "predicateSlotIndexOwnRows" (TyFun (TyCon "PredicateSlotIndex") (TyCon "Int")))
(DFunDef false "predicateSlotIndexOwnRows" ((PVar "x")) (EFieldAccess (EVar "x") "psxOwnRows"))
(DTypeSig true "predicateSlotIndexOwn" (TyFun (TyCon "PredicateSlotIndex") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))
(DFunDef false "predicateSlotIndexOwn" ((PVar "x")) (EFieldAccess (EVar "x") "psxOwn"))
(DData Public "MethodPredicateSlot" () ((variant "MethodPredicateSlot" (ConNamed (field "mpsPredicate" (TyCon "PredicateSlot")) (field "mpsPositions" (TyApp (TyCon "List") (TyCon "Int"))) (field "mpsRowIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mpsAuthIds" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Public "MethodPredicateTemplate" () ((variant "MethodPredicateTemplate" (ConNamed (field "mptInterface" (TyCon "IfaceRef")) (field "mptArguments" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))))))) ())
(DData Public "MethodSchemeRow" () ((variant "MethodSchemeRow" (ConNamed (field "msrIface" (TyCon "IfaceRef")) (field "msrName" (TyCon "String")) (field "msrTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "msrType" (TyCon "Ty")) (field "msrScheme" (TyCon "Scheme")) (field "msrPredicateTemplate" (TyCon "MethodPredicateTemplate")) (field "msrMethodSlots" (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) ())
(DData Public "MethodInstantiationSubst" () ((variant "MethodInstantiationSubst" (ConNamed (field "misTypeSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (field "misEffectSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "misAuthSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))))))) ())
(DData Public "MethodTrackedInstantiation" () ((variant "MethodTrackedInstantiation" (ConNamed (field "mtiBody" (TyCon "Mono")) (field "mtiForce" (TyCon "EffRow")) (field "mtiResidual" (TyApp (TyCon "List") (TyCon "AuthResidual"))) (field "mtiSubstitution" (TyCon "MethodInstantiationSubst"))))) ())
(DData Public "MethodReturnResolution" () ((variant "MethodReturnResolution" (ConNamed (field "mrrWanted" (TyCon "Wanted")) (field "mrrOutcome" (TyCon "SolverOutcome")) (field "mrrSelectedRow" (TyApp (TyCon "Option") (TyCon "ImplRow")))))) ())
(DData Public "MethodReturnRequest" () ((variant "MethodReturnRequest" (ConNamed (field "mrrIface" (TyCon "IfaceRef")) (field "mrrName" (TyCon "String")) (field "mrrTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "mrrType" (TyCon "Ty")) (field "mrrOccurrence" (TyCon "Mono")) (field "mrrEnclosing" (TyCon "String")) (field "mrrLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mrrScope" (TyCon "ScopeId")) (field "mrrGoalEv" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mrrQualifiedBody" (TyCon "Mono")) (field "mrrPredicateTemplate" (TyCon "MethodPredicateTemplate")) (field "mrrOmitted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mrrResolution" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MethodReturnResolution"))))))) ())
(DData Public "NumAnchorTestObservation" () ((variant "NumAnchorTestObservation" (ConNamed (field "natoCase" (TyCon "String")) (field "natoHasRow" (TyCon "Bool")) (field "natoIface" (TyCon "String")) (field "natoSchemeBody" (TyCon "String")) (field "natoDeclaredType" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "NumAnchorTestObservation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NumAnchorTestObservation" ((rf "natoCase" (PVar "$der$a0")) (rf "natoHasRow" (PVar "$der$a1")) (rf "natoIface" (PVar "$der$a2")) (rf "natoSchemeBody" (PVar "$der$a3")) (rf "natoDeclaredType" (PVar "$der$a4"))) false) (PRec "NumAnchorTestObservation" ((rf "natoCase" (PVar "$der$b0")) (rf "natoHasRow" (PVar "$der$b1")) (rf "natoIface" (PVar "$der$b2")) (rf "natoSchemeBody" (PVar "$der$b3")) (rf "natoDeclaredType" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "NumAnchorTestObservation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NumAnchorTestObservation" ((rf "natoCase" (PVar "$der$a0")) (rf "natoHasRow" (PVar "$der$a1")) (rf "natoIface" (PVar "$der$a2")) (rf "natoSchemeBody" (PVar "$der$a3")) (rf "natoDeclaredType" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NumAnchorTestObservation {")) (ELit (LString " natoCase = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", natoHasRow = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", natoIface = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", natoSchemeBody = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", natoDeclaredType = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "MethodRowTestObservation" () ((variant "MethodRowTestObservation" (ConNamed (field "mrtoSchemeIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mrtoSlotBoundIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSlotPositions" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSlotIdsAtPositions" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSlotArgumentIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoCounterBefore" (TyCon "Int")) (field "mrtoCounterAfterFirst" (TyCon "Int")) (field "mrtoCounterAfterSecond" (TyCon "Int")) (field "mrtoFirstSchemeIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mrtoSecondSchemeIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "mrtoFirstRowSlotIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSecondRowSlotIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoRegistryAfterSecondSlotIds" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrtoSameNameForward" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int")))) (field "mrtoSameNameReverse" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int")))) (field "mrtoConstantRowCount" (TyCon "Int")) (field "mrtoConstantSchemeIdCount" (TyCon "Int")) (field "mrtoConstantBodyIsFunction" (TyCon "Bool")) (field "mrtoConstantSlotCount" (TyCon "Int")) (field "mrtoAttributedRowCount" (TyCon "Int")) (field "mrtoAttributedParamIface" (TyCon "String")) (field "mrtoAttributedParamTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "mrtoNumAnchors" (TyApp (TyCon "List") (TyCon "NumAnchorTestObservation")))))) ())
(DImpl true "Eq" ((TyCon "MethodRowTestObservation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "MethodRowTestObservation" ((rf "mrtoSchemeIds" (PVar "$der$a0")) (rf "mrtoSlotBoundIds" (PVar "$der$a1")) (rf "mrtoSlotPositions" (PVar "$der$a2")) (rf "mrtoSlotIdsAtPositions" (PVar "$der$a3")) (rf "mrtoSlotArgumentIds" (PVar "$der$a4")) (rf "mrtoCounterBefore" (PVar "$der$a5")) (rf "mrtoCounterAfterFirst" (PVar "$der$a6")) (rf "mrtoCounterAfterSecond" (PVar "$der$a7")) (rf "mrtoFirstSchemeIds" (PVar "$der$a8")) (rf "mrtoSecondSchemeIds" (PVar "$der$a9")) (rf "mrtoFirstRowSlotIds" (PVar "$der$a10")) (rf "mrtoSecondRowSlotIds" (PVar "$der$a11")) (rf "mrtoRegistryAfterSecondSlotIds" (PVar "$der$a12")) (rf "mrtoSameNameForward" (PVar "$der$a13")) (rf "mrtoSameNameReverse" (PVar "$der$a14")) (rf "mrtoConstantRowCount" (PVar "$der$a15")) (rf "mrtoConstantSchemeIdCount" (PVar "$der$a16")) (rf "mrtoConstantBodyIsFunction" (PVar "$der$a17")) (rf "mrtoConstantSlotCount" (PVar "$der$a18")) (rf "mrtoAttributedRowCount" (PVar "$der$a19")) (rf "mrtoAttributedParamIface" (PVar "$der$a20")) (rf "mrtoAttributedParamTyparams" (PVar "$der$a21")) (rf "mrtoNumAnchors" (PVar "$der$a22"))) false) (PRec "MethodRowTestObservation" ((rf "mrtoSchemeIds" (PVar "$der$b0")) (rf "mrtoSlotBoundIds" (PVar "$der$b1")) (rf "mrtoSlotPositions" (PVar "$der$b2")) (rf "mrtoSlotIdsAtPositions" (PVar "$der$b3")) (rf "mrtoSlotArgumentIds" (PVar "$der$b4")) (rf "mrtoCounterBefore" (PVar "$der$b5")) (rf "mrtoCounterAfterFirst" (PVar "$der$b6")) (rf "mrtoCounterAfterSecond" (PVar "$der$b7")) (rf "mrtoFirstSchemeIds" (PVar "$der$b8")) (rf "mrtoSecondSchemeIds" (PVar "$der$b9")) (rf "mrtoFirstRowSlotIds" (PVar "$der$b10")) (rf "mrtoSecondRowSlotIds" (PVar "$der$b11")) (rf "mrtoRegistryAfterSecondSlotIds" (PVar "$der$b12")) (rf "mrtoSameNameForward" (PVar "$der$b13")) (rf "mrtoSameNameReverse" (PVar "$der$b14")) (rf "mrtoConstantRowCount" (PVar "$der$b15")) (rf "mrtoConstantSchemeIdCount" (PVar "$der$b16")) (rf "mrtoConstantBodyIsFunction" (PVar "$der$b17")) (rf "mrtoConstantSlotCount" (PVar "$der$b18")) (rf "mrtoAttributedRowCount" (PVar "$der$b19")) (rf "mrtoAttributedParamIface" (PVar "$der$b20")) (rf "mrtoAttributedParamTyparams" (PVar "$der$b21")) (rf "mrtoNumAnchors" (PVar "$der$b22"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a11")) (EVar "$der$b11"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a12")) (EVar "$der$b12"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a13")) (EVar "$der$b13"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a14")) (EVar "$der$b14"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a15")) (EVar "$der$b15"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a16")) (EVar "$der$b16"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a17")) (EVar "$der$b17"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a18")) (EVar "$der$b18"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a19")) (EVar "$der$b19"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a20")) (EVar "$der$b20"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a21")) (EVar "$der$b21"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a22")) (EVar "$der$b22"))))))))
(DImpl true "Debug" ((TyCon "MethodRowTestObservation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "MethodRowTestObservation" ((rf "mrtoSchemeIds" (PVar "$der$a0")) (rf "mrtoSlotBoundIds" (PVar "$der$a1")) (rf "mrtoSlotPositions" (PVar "$der$a2")) (rf "mrtoSlotIdsAtPositions" (PVar "$der$a3")) (rf "mrtoSlotArgumentIds" (PVar "$der$a4")) (rf "mrtoCounterBefore" (PVar "$der$a5")) (rf "mrtoCounterAfterFirst" (PVar "$der$a6")) (rf "mrtoCounterAfterSecond" (PVar "$der$a7")) (rf "mrtoFirstSchemeIds" (PVar "$der$a8")) (rf "mrtoSecondSchemeIds" (PVar "$der$a9")) (rf "mrtoFirstRowSlotIds" (PVar "$der$a10")) (rf "mrtoSecondRowSlotIds" (PVar "$der$a11")) (rf "mrtoRegistryAfterSecondSlotIds" (PVar "$der$a12")) (rf "mrtoSameNameForward" (PVar "$der$a13")) (rf "mrtoSameNameReverse" (PVar "$der$a14")) (rf "mrtoConstantRowCount" (PVar "$der$a15")) (rf "mrtoConstantSchemeIdCount" (PVar "$der$a16")) (rf "mrtoConstantBodyIsFunction" (PVar "$der$a17")) (rf "mrtoConstantSlotCount" (PVar "$der$a18")) (rf "mrtoAttributedRowCount" (PVar "$der$a19")) (rf "mrtoAttributedParamIface" (PVar "$der$a20")) (rf "mrtoAttributedParamTyparams" (PVar "$der$a21")) (rf "mrtoNumAnchors" (PVar "$der$a22"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodRowTestObservation {")) (ELit (LString " mrtoSchemeIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", mrtoSlotBoundIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", mrtoSlotPositions = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mrtoSlotIdsAtPositions = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", mrtoSlotArgumentIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", mrtoCounterBefore = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", mrtoCounterAfterFirst = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", mrtoCounterAfterSecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", mrtoFirstSchemeIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", mrtoSecondSchemeIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", mrtoFirstRowSlotIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString ", mrtoSecondRowSlotIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a11"))) (ELit (LString ", mrtoRegistryAfterSecondSlotIds = "))) (EApp (EVar "$core.debug") (EVar "$der$a12"))) (ELit (LString ", mrtoSameNameForward = "))) (EApp (EVar "$core.debug") (EVar "$der$a13"))) (ELit (LString ", mrtoSameNameReverse = "))) (EApp (EVar "$core.debug") (EVar "$der$a14"))) (ELit (LString ", mrtoConstantRowCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a15"))) (ELit (LString ", mrtoConstantSchemeIdCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a16"))) (ELit (LString ", mrtoConstantBodyIsFunction = "))) (EApp (EVar "$core.debug") (EVar "$der$a17"))) (ELit (LString ", mrtoConstantSlotCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a18"))) (ELit (LString ", mrtoAttributedRowCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a19"))) (ELit (LString ", mrtoAttributedParamIface = "))) (EApp (EVar "$core.debug") (EVar "$der$a20"))) (ELit (LString ", mrtoAttributedParamTyparams = "))) (EApp (EVar "$core.debug") (EVar "$der$a21"))) (ELit (LString ", mrtoNumAnchors = "))) (EApp (EVar "$core.debug") (EVar "$der$a22"))) (ELit (LString " }"))))))))
(DData Public "CDeclaredPrefix" () ((variant "CDPUnknown" (ConPos)) (variant "CDPLen" (ConPos (TyCon "Int")))) ())
(DData Public "CDeclared" () ((variant "CDeclared" (ConNamed (field "cdSlots" (TyApp (TyCon "List") (TyCon "CSlot"))) (field "cdPrefix" (TyCon "CDeclaredPrefix")) (field "cdArgs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "ShadowDicts" () ((variant "ShadowDicts" (ConNamed (field "sdMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "sdIfaces" (TyApp (TyCon "List") (TyCon "IfaceRef"))) (field "sdArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "Predicate" () ((variant "Predicate" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "args" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "Provenance" () ((variant "POperator" (ConPos)) (variant "PNumLit" (ConPos)) (variant "PMethodOcc" (ConPos)) (variant "PCallSlot" (ConPos)) (variant "PSchemeReinst" (ConPos)) (variant "PMethodLevel" (ConPos))) ())
(DData Public "OblProjection" () ((variant "OpProjected" (ConPos)) (variant "OpMethodOcc" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "OpExactReturn" (ConPos (TyCon "MethodReturnRequest"))) (variant "OpNumLit" (ConPos (TyCon "Mono")))) ())
(DData Public "UObligation" () ((variant "UObligation" (ConNamed (field "pred" (TyCon "Predicate")) (field "originId" (TyCon "Int")) (field "prov" (TyCon "Provenance")) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "uoScope" (TyCon "ScopeId")) (field "oblProj" (TyCon "OblProjection"))))) ())
(DData Public "AbsorptionEvent" () ((variant "AbsorptionEvent" (ConNamed (field "atom" (TyCon "Atom")) (field "cell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "PendingDictApp" () ((variant "PendingDictApp" (ConNamed (field "pdaRoutesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "pdaEv" (TyCon "EvId")) (field "pdaMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "pdaIfaces" (TyApp (TyCon "List") (TyCon "IfaceRef"))) (field "pdaArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))) (field "pdaEncl" (TyCon "String")) (field "pdaLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "pdaAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "pdaScope" (TyCon "ScopeId")) (field "pdaCallee" (TyCon "String")) (field "pdaOccurrence" (TyCon "Mono"))))) ())
(DData Public "PendingMethodDict" () ((variant "PendingMethodDict" (ConNamed (field "pmdRoutesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "pmdEv" (TyCon "EvId")) (field "pmdSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "pmdEncl" (TyCon "String")) (field "pmdScope" (TyCon "ScopeId")) (field "pmdInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "ForeignSymbol" () ((variant "ForeignSymbol" (ConNamed (field "fsExtern" (TyCon "String")) (field "fsModule" (TyCon "String")) (field "fsHeads" (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))) ())
(DData Public "MethodRowUniverse" () ((variant "MethodRowUniverse" (ConNamed (field "mruRows" (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow"))) (field "mruIfaces" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mruSlots" (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "mruNumLit" (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))) (field "mruReturnPos" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "emptyMethodRowUniverse" (TyCon "MethodRowUniverse"))
(DFunDef false "emptyMethodRowUniverse" () (ERecordCreate "MethodRowUniverse" ((fa "mruRows" (EVar "regEmpty")) (fa "mruIfaces" (EVar "omEmpty")) (fa "mruSlots" (EVar "omEmpty")) (fa "mruNumLit" (EVar "None")) (fa "mruReturnPos" (EVar "omEmpty")))))
(DData Public "CrossRun" () ((variant "CrossRun" (ConNamed (field "universeMethodRowsRef" (TyApp (TyCon "Ref") (TyCon "MethodRowUniverse"))) (field "universeMethodDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "universeDataCtors" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant"))))))) (field "universeCtorPop" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))) (field "universeRecordPop" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))) (field "builtinClassesRef" (TyApp (TyCon "Ref") (TyCon "BuiltinClasses"))) (field "crossModuleFunPredicateSlotsRef" (TyApp (TyCon "Ref") (TyCon "FunSlotTable"))) (field "crossModuleFunPredicateSlotsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "crossModuleFunConstraintDeclaredRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))))) (field "crossModuleFunConstraintDeclaredQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyCon "CDeclaredPrefix")))) (field "crossModuleMethodPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "crossModuleMethodPredicateSlotsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "coreSchemeObligationsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "crossModuleSchemeOblsQualRef" (TyApp (TyCon "Ref") (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "initOrdersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "storedReadsRef" (TyApp (TyCon "Ref") (TyCon "StoredTable"))) (field "foreignSymbolsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ForeignSymbol"))))))) ())
(DData Public "RecDictApp" () ((variant "RecDictApp" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "String") (TyCon "String") (TyCon "Mono") (TyCon "ScopeId") (TyCon "EvId")))) ())
(DData Public "JoinContext" () ((variant "JoinIf" (ConPos)) (variant "JoinElselessIf" (ConPos)) (variant "JoinList" (ConPos)) (variant "JoinCons" (ConPos)) (variant "JoinArray" (ConPos)) (variant "JoinMatch" (ConPos)) (variant "JoinArgument" (ConPos)) (variant "JoinClause" (ConPos)) (variant "JoinAppend" (ConPos))) ())
(DData Public "GraphMarks" () ((variant "GraphMarks" (ConNamed (field "mGoals" (TyCon "Int")) (field "mNumlit" (TyCon "Int"))))) ())
(DData Public "AssumptionTraceKind" () ((variant "ATDirectPredicate" (ConPos)) (variant "ATSuperclassProjection" (ConPos))) ())
(DImpl true "Eq" ((TyCon "AssumptionTraceKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ATDirectPredicate") (PCon "ATDirectPredicate")) () (EVar "True")) (arm (PTuple (PCon "ATSuperclassProjection") (PCon "ATSuperclassProjection")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AssumptionTraceKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ATDirectPredicate") () (ELit (LString "ATDirectPredicate"))) (arm (PCon "ATSuperclassProjection") () (ELit (LString "ATSuperclassProjection")))))))
(DData Public "AssumptionTraceEntry" () ((variant "AssumptionTraceEntry" (ConNamed (field "atGoalScope" (TyCon "ScopeId")) (field "atBinder" (TyCon "EvidenceBinderId")) (field "atKind" (TyCon "AssumptionTraceKind"))))) ())
(DData Public "NumericPredicateTraceStage" () ((variant "NPTProduced" (ConPos)) (variant "NPTChecked" (ConPos)) (variant "NPTReturn" (ConPos)) (variant "NPTArithmetic" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NumericPredicateTraceStage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NPTProduced") (PCon "NPTProduced")) () (EVar "True")) (arm (PTuple (PCon "NPTChecked") (PCon "NPTChecked")) () (EVar "True")) (arm (PTuple (PCon "NPTReturn") (PCon "NPTReturn")) () (EVar "True")) (arm (PTuple (PCon "NPTArithmetic") (PCon "NPTArithmetic")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NumericPredicateTraceStage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NPTProduced") () (ELit (LString "NPTProduced"))) (arm (PCon "NPTChecked") () (ELit (LString "NPTChecked"))) (arm (PCon "NPTReturn") () (ELit (LString "NPTReturn"))) (arm (PCon "NPTArithmetic") () (ELit (LString "NPTArithmetic")))))))
(DData Public "NumericPredicateTraceEntry" () ((variant "NumericPredicateTraceEntry" (ConNamed (field "nptStage" (TyCon "NumericPredicateTraceStage")) (field "nptPredicate" (TyCon "ClassPredicate")) (field "nptScope" (TyCon "ScopeId")) (field "nptOrigin" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "nptSelectedInterface" (TyApp (TyCon "Option") (TyCon "IfaceRef"))) (field "nptRoute" (TyApp (TyCon "Option") (TyCon "Route"))) (field "nptPrerequisites" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "MethodReturnTraceStage" () ((variant "MRTProduced" (ConPos)) (variant "MRTChecked" (ConPos)) (variant "MRTStamped" (ConPos))) ())
(DImpl true "Eq" ((TyCon "MethodReturnTraceStage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MRTProduced") (PCon "MRTProduced")) () (EVar "True")) (arm (PTuple (PCon "MRTChecked") (PCon "MRTChecked")) () (EVar "True")) (arm (PTuple (PCon "MRTStamped") (PCon "MRTStamped")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "MethodReturnTraceStage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MRTProduced") () (ELit (LString "MRTProduced"))) (arm (PCon "MRTChecked") () (ELit (LString "MRTChecked"))) (arm (PCon "MRTStamped") () (ELit (LString "MRTStamped")))))))
(DData Public "MethodReturnTraceEntry" () ((variant "MethodReturnTraceEntry" (ConNamed (field "mrtStage" (TyCon "MethodReturnTraceStage")) (field "mrtInterface" (TyCon "IfaceRef")) (field "mrtMethod" (TyCon "String")) (field "mrtArguments" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))) (field "mrtScope" (TyCon "ScopeId")) (field "mrtOrigin" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mrtGoal" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mrtPublished" (TyApp (TyCon "Option") (TyCon "EvVal"))) (field "mrtQualifiedBody" (TyApp (TyCon "Option") (TyCon "Mono"))) (field "mrtWanted" (TyApp (TyCon "Option") (TyCon "Wanted"))) (field "mrtOutcome" (TyApp (TyCon "Option") (TyCon "SolverOutcome"))) (field "mrtRoute" (TyApp (TyCon "Option") (TyCon "Route"))) (field "mrtPrerequisites" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "MethodReturnMemoView" () ((variant "MethodReturnMemoView" (ConNamed (field "mrmvInterface" (TyCon "String")) (field "mrmvMethod" (TyCon "String")) (field "mrmvArguments" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "mrmvOutcome" (TyCon "String")) (field "mrmvPrerequisites" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "mrmvEvidence" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "MethodReturnMemoView")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$a0")) (rf "mrmvMethod" (PVar "$der$a1")) (rf "mrmvArguments" (PVar "$der$a2")) (rf "mrmvOutcome" (PVar "$der$a3")) (rf "mrmvPrerequisites" (PVar "$der$a4")) (rf "mrmvEvidence" (PVar "$der$a5"))) false) (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$b0")) (rf "mrmvMethod" (PVar "$der$b1")) (rf "mrmvArguments" (PVar "$der$b2")) (rf "mrmvOutcome" (PVar "$der$b3")) (rf "mrmvPrerequisites" (PVar "$der$b4")) (rf "mrmvEvidence" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "MethodReturnMemoView")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$a0")) (rf "mrmvMethod" (PVar "$der$a1")) (rf "mrmvArguments" (PVar "$der$a2")) (rf "mrmvOutcome" (PVar "$der$a3")) (rf "mrmvPrerequisites" (PVar "$der$a4")) (rf "mrmvEvidence" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodReturnMemoView {")) (ELit (LString " mrmvInterface = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", mrmvMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", mrmvArguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mrmvOutcome = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", mrmvPrerequisites = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", mrmvEvidence = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "GivenEntry" () ((variant "GivenEntry" (ConNamed (field "geSlot" (TyCon "PredicateSlot")) (field "geBinder" (TyCon "EvidenceBinderId")) (field "geProvenance" (TyCon "GivenProvenance"))))) ())
(DData Public "ScopeGivens" () ((variant "ScopeGivens" (ConNamed (field "sgAll" (TyApp (TyCon "List") (TyCon "GivenEntry"))) (field "sgByIface" (TyApp (TyApp (TyCon "Map") (TyCon "TabKey")) (TyApp (TyCon "List") (TyCon "GivenEntry"))))))) ())
(DData Public "GivenProvenance" () ((variant "DirectGiven" (ConPos)) (variant "ProjectedGiven" (ConPos (TyCon "EvidenceBinderId") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "GivenProvenance")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DirectGiven") (PCon "DirectGiven")) () (EVar "True")) (arm (PTuple (PCon "ProjectedGiven" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ProjectedGiven" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "EvCell" () ((variant "EvCell" (ConNamed (field "ecId" (TyCon "EvId")) (field "ecIface" (TyApp (TyCon "Ref") (TyCon "String"))) (field "ecArity" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (field "ecTag" (TyApp (TyCon "Ref") (TyCon "Route"))) (field "ecImpl" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "ecMeth" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "ecLoc" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Loc")))) (field "ecName" (TyApp (TyCon "Ref") (TyCon "String"))) (field "ecInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "SiteCell" () ((variant "OpSite" (ConPos (TyApp (TyCon "Ref") (TyCon "Route")) (TyCon "Loc"))) (variant "LitSite" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyApp (TyCon "Ref") (TyCon "Route")))) (variant "HeadSite" (ConPos (TyApp (TyCon "Ref") (TyCon "String"))))) ())
(DData Public "GraphRun" () ((variant "GraphRun" (ConNamed (field "tyvarCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "effvarCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "ctorExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "patternAuthIdsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "anyExistentialsRef" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "goals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Obligation")))) (field "numlitRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Route")))))) (field "numlitN" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "gGiven" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "ScopeGivens")))) (field "moduleRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "GraphMarks"))))) (field "stampCtxs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "StampCtx")))) (field "goalsN" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evBase" (TyCon "Int")) (field "evJudged" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "evScopedJudged" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "evTable" (TyApp (TyCon "Ref") (TyCon "EvTable"))) (field "evCells" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "EvCell"))))) (field "siteCells" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyTuple (TyCon "EvId") (TyCon "SiteCell")))))) (field "scopeStore" (TyCon "ScopeStore")) (field "localAbs" (TyCon "LocalAbsState")) (field "grants" (TyCon "GrantState")) (field "binderPending" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingBinder")))) (field "binderRows" (TyApp (TyCon "Ref") (TyCon "BinderTypeTable"))) (field "binderLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "liveRoots" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono")))) (field "liveGoals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LiveGoal"))))))) ())
(DData Public "Lineage" () ((variant "Lineage" (ConNamed (field "lnEvCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "lnLocalAbs" (TyCon "LocalAbsState")) (field "lnGrants" (TyCon "GrantState")) (field "lnTyvarHigh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "lnEffvarHigh" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DData Public "Interners" () ((variant "Interners" (ConNamed (field "lineage" (TyCon "Lineage")) (field "externCatalog" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DData Public "PendingBinder" () ((variant "PendingBinder" (ConPos (TyCon "BinderId") (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool")))) ())
(DData Public "LitLocs" () ((variant "LitAt" (ConPos (TyCon "Loc"))) (variant "LitJoin" (ConPos (TyCon "LitLocs") (TyCon "LitLocs")))) ())
(DData Public "PendingJoin" () ((variant "PendingJoin" (ConNamed (field "pjResult" (TyCon "Mono")) (field "pjValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono")))) (field "pjLevel" (TyCon "Int")) (field "pjContext" (TyCon "JoinContext")) (field "pjCollector" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffRow")) (TyCon "EffRow"))))))) ())
(DData Public "CheckRunSeed" () ((variant "CheckRunSeed" (ConNamed (field "crsOracle" (TyCon "Oracle")) (field "crsWarnings" (TyApp (TyCon "List") (TyCon "TcDiag")))))) ())
(DData Public "ModuleCtx" () ((variant "ModuleCtx" (ConNamed (field "mcCells" (TyCon "ModuleCells")) (field "mcGraph" (TyCon "GraphCtx")) (field "mcLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mcJudged" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "HeldFieldRead" () ((variant "HeldFieldRead" (ConPos (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool") (TyFun (TyCon "Unit") (TyCon "Unit"))))) ())
(DData Public "LiveMembers" () ((variant "LiveMembers" (ConNamed (field "lmMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "lmCells" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (field "lmIds" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "noLiveMembers" (TyCon "LiveMembers"))
(DFunDef false "noLiveMembers" () (ERecordCreate "LiveMembers" ((fa "lmMonos" (EListLit)) (fa "lmCells" (EListLit)) (fa "lmIds" (EVar "omEmpty")))))
(DData Public "ModuleCells" () ((variant "ModuleCells" (ConNamed (field "currentScope" (TyApp (TyCon "Ref") (TyCon "ScopeCursor"))) (field "admittedOccObls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "curEffect" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow")))) (field "effectSummaries" (TyApp (TyCon "SummarySolver") (TyCon "ObligationSite"))) (field "pendingJoinsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingJoin")))) (field "pendingJoinRoots" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "fileValueFlows" (TyApp (TyCon "Windowed") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) (field "openEffectScopes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "OpenEffectScope")))) (field "fileBoundCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileBoundCandidate")))) (field "moduleBoundCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FileBoundCandidate")))) (field "ownCalls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "OwnCall")))) (field "rigidEffvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rigidAuthvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "effectSitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "openRowSites" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow") (TyCon "Loc"))))) (field "rowFailureReportedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrorKeySetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "escapedExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "openedAuthvarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "indexSubstitutedRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "extendedBindersRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "displayHiddenBindersRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "openedExistentialsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (field "openedExistentialsStackRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))) (field "recordPopRef" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))) (field "fieldOwnersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "dataParamKindsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dataParamNameIndexRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) (field "dataParamPolarityIdxRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))))) (field "dataParamPolarityRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))) (field "dataParamRowAtomsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (field "aliasTableRef" (TyApp (TyCon "Ref") (TyCon "AliasTable"))) (field "numLitFromIntAnchorRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))) (field "bodyImplEnvRef" (TyApp (TyCon "Ref") (TyCon "ImplEnv"))) (field "malformedHeadsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))) (field "methodAliasEntriesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "NameIndex") (TyCon "MethodEntry")))) (field "methodScopeCtxRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath")) (TyCon "Int"))))) (field "methodScopeMemoRef" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "MethodScope"))) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "MethodScope"))))) (field "aliasMethodOriginsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "NameIndex") (TyCon "String")))) (field "implObls" (TyApp (TyCon "Windowed") (TyCon "UObligation"))) (field "poisonedVars" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "deferrableVarIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "liveMembersRef" (TyApp (TyCon "Ref") (TyCon "LiveMembers"))) (field "quiescentGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "GoalWindow") (TyCon "UObligation"))))) (field "heldLiveGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "GoalWindow") (TyCon "UObligation"))))) (field "heldWrittenGoals" (TyApp (TyCon "Windowed") (TyCon "HeldWrittenGoal"))) (field "annotatedGoalsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AnnotatedGoal")))) (field "determinedRowsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "declaredSigVarIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "tupleCallCandidates" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))) (field "numlitVarLocs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit")))) (field "patLitPending" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "patLitOpen" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono")))) (field "patLitDeferred" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "matchChecksDeferred" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "wholeLabelReads" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "WholeLabelRead"))))) (field "bindersWarned" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "indexDiscardsHeld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "ModuleCtx") (TyCon "Expr"))))) (field "fieldReadsHeld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "HeldFieldRead")))) (field "numlitRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "wideLitRanges" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "numlitOpen" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "LitLocs")))) (field "numlitOpLocs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit")))) (field "numlitCtxTags" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "JoinContext")))) (field "localBindRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LocalBinder")))) (field "localSchemesOut" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "ctorsOut" (TyApp (TyCon "Ref") (TyApp (TyCon "SpellingPop") (TyCon "Scheme")))) (field "seedOut" (TyApp (TyCon "Ref") (TyCon "ModuleSeed"))) (field "funPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))) (field "funPredicateSlotsIdxRef" (TyApp (TyCon "Ref") (TyCon "PredicateSlotIndex"))) (field "statedContextRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "StatedContext")))) (field "funConstraintDeclaredRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix"))))) (field "funConstraintDeclaredMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix"))))) (field "currentImportDefinersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "currentImportOriginsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "importedSchemeOblsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "obls" (TyApp (TyCon "Windowed") (TyCon "UObligation"))) (field "absorptions" (TyApp (TyCon "Windowed") (TyCon "AbsorptionEvent"))) (field "schemeObligationsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))))) (field "schemeDefIdsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "methodPredicateSlotsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "methodPredicateSlotsMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))) (field "currentFn" (TyApp (TyCon "Ref") (TyCon "String"))) (field "residualUnivRef" (TyApp (TyCon "Ref") (TyCon "ImplUniverse"))) (field "promotedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "fieldOwnerModulesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "fieldOwnerReachRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrors" (TyApp (TyCon "Windowed") (TyCon "TcDiag"))) (field "typeErrorMsgSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "typeErrorSitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ReportSites")))) (field "exprPartsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Loc")))))) (field "ambiguitySitesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Bool")))) (field "ambiguityVarsRef" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "errorsDetected" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "explainedSpans" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "performingLocals" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "BinderId") (TyCon "String"))))) (field "occursCheckFailed" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "currentLevel" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "markingRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "ModuleMarking")))) (field "standaloneValuesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "methodDispatchIdxByIdRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))))) (field "matchOracle" (TyApp (TyCon "Ref") (TyCon "Oracle"))) (field "matchWarnings" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "sigNameSetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "sigTyMapRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Ty")))) (field "currentModuleRef" (TyApp (TyCon "Ref") (TyCon "String"))) (field "invocationBasisRef" (TyApp (TyCon "Ref") (TyCon "InvocationBasis"))) (field "ownPopsRef" (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")))))))) ())
(DData Public "ReqWalk" () ((variant "ReqWalk" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Int"))) (TyCon "Int") (TyCon "WalkMemo")))) ())
(DData Public "MintMarks" () ((variant "MintMarks" (ConNamed (field "mmTyvars" (TyCon "Int")) (field "mmEffvars" (TyCon "Int"))))) ())
(DData Public "WalkMemo" () ((variant "WalkMemo" (ConNamed (field "wmMarks" (TyCon "MintMarks")) (field "wmRoutes" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RouteWalkEntry"))))) (field "wmJudged" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "wmSolved" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SolvedGoalEntry"))))) (field "wmFollowed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "wmStopped" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Public "SolvedGoalEntry" () ((variant "SolvedGoalEntry" (ConNamed (field "sgeIface" (TyCon "IfaceRef")) (field "sgeGoals" (TyApp (TyCon "List") (TyCon "Mono"))) (field "sgeResiduals" (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))) ())
(DData Public "RouteWalkEntry" () ((variant "RouteWalkEntry" (ConNamed (field "rweIface" (TyCon "IfaceRef")) (field "rweGoals" (TyApp (TyCon "List") (TyCon "Mono"))) (field "rweRow" (TyApp (TyCon "Option") (TyCon "ImplRow"))) (field "rweEncl" (TyCon "String")) (field "rweScope" (TyCon "ScopeId")) (field "rweRoutes" (TyApp (TyCon "List") (TyCon "Route"))) (field "rweInner" (TyCon "Inner"))))) ())
(DData Public "ReqStep" () ((variant "ReqOn" (ConPos (TyCon "ReqWalk"))) (variant "ReqCycle" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "ReqDeep" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "ReqStopped" (ConPos))) ())
(DData Public "PublishedInvocationView" () ((variant "PublishedInvocationView" (ConPos (TyApp (TyCon "List") (TyCon "PubScheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) ())
(DData Public "InvocationView" () ((variant "InvocationView" (ConPos (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) ())
(DData Public "InvocationBasis" () ((variant "CheckedBasis" (ConPos (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (variant "RecordedBasis" (ConPos (TyCon "InvocationView")))) ())
(DData Public "SigVars" () ((variant "SigVars" (ConNamed (field "svRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "svAuths" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (field "svKinds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "svAlias" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DData Public "AliasUse" () ((variant "AliasUse" (ConNamed (field "auName" (TyCon "String")) (field "auLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "auLabels" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))) (field "auGiven" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))) (field "auWithin" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DData Public "ValueScheme" () ((variant "ValueScheme" (ConNamed (field "vsScheme" (TyCon "Scheme")) (field "vsDeclared" (TyApp (TyCon "Option") (TyCon "CDeclared")))))) ())
(DData Public "EnvBinding" () ((variant "EnvBinding" (ConNamed (field "ebValue" (TyCon "ValueScheme")) (field "ebMethodRow" (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))) (field "ebStandalone" (TyApp (TyCon "Option") (TyCon "ValueScheme"))) (field "ebBuiltBy" (TyApp (TyCon "Option") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))))) ())
(DData Public "TcEnv" () ((variant "TcEnv" (ConNamed (field "teVars" (TyApp (TyCon "OrdMap") (TyCon "EnvBinding"))) (field "teCtors" (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))) (field "teAlphaLets" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))) (field "teIsLocal" (TyApp (TyCon "OrdMap") (TyCon "Bool"))) (field "teDyn" (TyCon "DynCtx"))))) ())
(DData Public "DoCtx" () ((variant "DoCtx" (ConNamed (field "doLoc" (TyCon "Loc")) (field "doDeferred" (TyCon "Bool")) (field "doReported" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "doUnitReported" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Public "GroupCtx" () ((variant "GroupCtx" (ConNamed (field "gcPendingEscapes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PendingEscape")))) (field "gcDeferredEscapes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))) (field "gcBodyRows" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Ty") (TyCon "EffRow")))))) (field "gcDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))) ())
(DData Public "WholeLabelRead" () ((variant "WholeLabelRead" (ConNamed (field "wrFn" (TyCon "String")) (field "wrOrder" (TyCon "String")) (field "wrLabel" (TyCon "String")) (field "wrWhy" (TyApp (TyCon "Option") (TyCon "PathRefusal"))) (field "wrLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "wrDeclared" (TyApp (TyCon "Option") (TyCon "Bool"))) (field "wrAwaited" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))) ())
(DData Public "PendingEscape" () ((variant "PendingEscape" (ConNamed (field "peMember" (TyCon "String")) (field "peLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "peMessage" (TyCon "String")) (field "peExtras" (TyApp (TyCon "List") (TyCon "Atom")))))) ())
(DData Public "PinWatch" () ((variant "PinWatch" (ConNamed (field "pwVars" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))) (field "pwRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "pwPins" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))) ())
(DData Public "ArgumentRead" () ((variant "WholeArgument" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono"))) (variant "PartOfArgument" (ConPos (TyCon "Mono")))) ())
(DData Public "DynCtx" () ((variant "DynCtx" (ConNamed (field "dcJoin" (TyApp (TyCon "Option") (TyCon "JoinContext"))) (field "dcNonCovariant" (TyCon "Bool")) (field "dcDo" (TyApp (TyCon "Option") (TyCon "DoCtx"))) (field "dcMethodMismatch" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcCallee" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcArgument" (TyApp (TyCon "Option") (TyCon "ArgumentRead"))) (field "dcBuilding" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Mono")))) (field "dcTupleCall" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "dcBlame" (TyApp (TyCon "Option") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "dcPins" (TyApp (TyCon "Option") (TyCon "PinWatch"))) (field "dcGroup" (TyApp (TyCon "Option") (TyCon "GroupCtx"))) (field "dcPerformSites" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "dcForcing" (TyCon "Bool")) (field "dcBody" (TyApp (TyCon "Option") (TyCon "Expr"))) (field "dcModule" (TyCon "ModuleCtx"))))) ())
(DTypeSig true "dynFor" (TyFun (TyCon "ModuleCtx") (TyCon "DynCtx")))
(DFunDef false "dynFor" ((PVar "mctx")) (ERecordCreate "DynCtx" ((fa "dcJoin" (EVar "None")) (fa "dcNonCovariant" (EVar "False")) (fa "dcDo" (EVar "None")) (fa "dcMethodMismatch" (EVar "None")) (fa "dcCallee" (EVar "None")) (fa "dcArgument" (EVar "None")) (fa "dcBuilding" (EVar "None")) (fa "dcTupleCall" (EVar "None")) (fa "dcBlame" (EVar "None")) (fa "dcPins" (EVar "None")) (fa "dcGroup" (EVar "None")) (fa "dcPerformSites" (EVar "None")) (fa "dcForcing" (EVar "False")) (fa "dcBody" (EVar "None")) (fa "dcModule" (EVar "mctx")))))
(DData Public "SiteCtx" () ((variant "SiteCtx" (ConNamed (field "sxSite" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "sxInner" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Inner")))) (field "sxModule" (TyCon "ModuleCtx"))))) ())
(DTypeSig true "siteFor" (TyFun (TyCon "ModuleCtx") (TyCon "SiteCtx")))
(DFunDef false "siteFor" ((PVar "mctx")) (ERecordCreate "SiteCtx" ((fa "sxSite" (EVar "None")) (fa "sxInner" (EVar "None")) (fa "sxModule" (EVar "mctx")))))
(DData Public "LocalAbs" () ((variant "LocalAbs" (ConNamed (field "laScope" (TyCon "ScopeId")) (field "laSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "laParams" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "LocalAbsState" () ((variant "LocalAbsState" (ConNamed (field "lasBinders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "LocalAbs"))))) (field "lasRecOccs" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EvId") (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "Loc"))))))) (field "lasNext" (TyApp (TyCon "Ref") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Int"))))) (field "lasMinted" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "lasQuantified" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DData Public "GrantBinder" () ((variant "TopGrantBinder" (ConPos (TyCon "String") (TyCon "String"))) (variant "LocalGrantBinder" (ConPos (TyCon "String"))) (variant "BodyGrantBinder" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DData Public "GrantOcc" () ((variant "GrantOcc" (ConNamed (field "goCallee" (TyCon "String")) (field "goCells" (TyApp (TyCon "List") (TyCon "Authority"))) (field "goRecIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "goTrailing" (TyApp (TyCon "Option") (TyCon "Int"))) (field "goChain" (TyApp (TyCon "List") (TyCon "GrantBinder"))) (field "goTails" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow"))))))) ())
(DData Public "MethodGrant" () ((variant "MethodGrant" (ConNamed (field "mgArity" (TyCon "Int")) (field "mgNames" (TyApp (TyCon "List") (TyCon "String"))) (field "mgTails" (TyCon "Int"))))) ())
(DData Public "GrantCallee" () ((variant "SourceCallee" (ConPos)) (variant "FileExternCallee" (ConPos)) (variant "NoGrantCallee" (ConPos))) ())
(DData Public "GrantState" () ((variant "GrantState" (ConNamed (field "gsOccs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "GrantOcc")))) (field "gsGrantOnly" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "gsTopIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "gsLocalIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "gsMethods" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "MethodGrant")))) (field "gsBodies" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "GrantBinder")))) (field "gsLastInst" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) (field "gsLastMethodInst" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) (field "gsSourceless" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "gsFresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "gsBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsValueBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsPassingModule" (TyApp (TyCon "Ref") (TyCon "String"))) (field "gsPassingValueBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsPlacedValues" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "gsPlacedBodies" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig true "grantTopKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "grantTopKey" ((PVar "mid") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig true "setGrantIds" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit"))))
(DFunDef false "setGrantIds" ((PVar "table") (PTuple (PVar "key") (PList))) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EVar "table") "value"))))
(DFunDef false "setGrantIds" ((PVar "table") (PTuple (PVar "key") (PVar "ids"))) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "ids")) (EFieldAccess (EVar "table") "value"))))
(DTypeSig true "methodGrantKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodGrantKey" ((PVar "ifaceWord") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ifaceWord"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DData Public "CtorFieldConflict" () ((variant "CtorWithholds" (ConPos (TyCon "String"))) (variant "CtorSlotsDiffer" (ConPos (TyCon "String") (TyCon "Int") (TyCon "String") (TyCon "Int"))) (variant "CtorTypesDiffer" (ConPos (TyCon "String") (TyCon "Mono") (TyCon "String") (TyCon "Mono")))) ())
(DData Public "BuiltinClass" () ((variant "BNum" (ConPos)) (variant "BEq" (ConPos)) (variant "BOrd" (ConPos)) (variant "BSemigroup" (ConPos))) ())
(DData Public "BuiltinClasses" () ((variant "BuiltinClasses" (ConNamed (field "bcNum" (TyCon "TyConOrigin")) (field "bcEq" (TyCon "TyConOrigin")) (field "bcOrd" (TyCon "TyConOrigin")) (field "bcSemigroup" (TyCon "TyConOrigin")) (field "bcNumPresent" (TyCon "Bool")) (field "bcEqPresent" (TyCon "Bool")) (field "bcOrdPresent" (TyCon "Bool")) (field "bcSemigroupPresent" (TyCon "Bool")) (field "bcPreludeSeeded" (TyCon "Bool"))))) ())
(DData Public "AdmittedAnswer" () ((variant "Selects" (ConPos (TyCon "IfaceRef") (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "SelectsNothing" (ConPos)) (variant "Undecided" (ConPos)) (variant "Unroutable" (ConPos (TyCon "IfaceRef")))) ())
(DData Public "SelectedValueOccurrence" () ((variant "SelectedValueOccurrence" (ConNamed (field "svoScheme" (TyCon "Scheme")) (field "svoInstance" (TyCon "MethodTrackedInstantiation")) (field "svoDicts" (TyCon "ShadowDicts"))))) ())
(DData Public "ExistentialScope" () ((variant "ExistentialScope" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Int")))) ())
(DData Public "RecordSubst" () ((variant "RecordSubst" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority")))))) ())
(DData Public "NumBoundaryDisposition" () ((variant "NumBoundaryOwnedMember" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedGroup" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedScc" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedMethodBody" (ConPos (TyCon "Int")))) ())
(DData Public "NumBoundary" () ((variant "NumBoundary" (ConNamed (field "nbDisposition" (TyCon "NumBoundaryDisposition")) (field "nbMembers" (TyApp (TyCon "List") (TyCon "Mono"))) (field "nbSurvivingIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "nbDefaultObls" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "nbAmbiguityObls" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "nbGuard" (TyCon "NumGuard"))))) ())
(DData Public "NumGuard" () ((variant "NumGuard" (ConNamed (field "ngGoals" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "ngRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ngOuterBelow" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Public "ArmedGuard" () ((variant "ArmedGuard" (ConNamed (field "agWindow" (TyCon "GoalWindow")) (field "agRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "agOuterBelow" (TyApp (TyCon "Option") (TyCon "Int"))) (field "agWithheld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "ArgRw" () ((variant "ArgRw" (ConPos (TyFun (TyCon "String") (TyCon "Bool")) (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))) (TyFun (TyCon "String") (TyCon "Bool"))))) ())
(DData Public "MethodTemplateGivenResult" () ((variant "MethodTemplateGivenNone" (ConPos)) (variant "MethodTemplateGivenOne" (ConPos (TyCon "GivenEntry"))) (variant "MethodTemplateGivenMany" (ConPos))) ())
(DData Public "CohImpl" () ((variant "CohImpl" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "MStep" ("k" "g" "s") ((variant "MVar" (ConPos (TyVar "k"))) (variant "MKids" (ConPos (TyApp (TyCon "List") (TyTuple (TyVar "g") (TyVar "s"))))) (variant "MOk" (ConPos)) (variant "MFail" (ConPos))) ())
(DData Public "CohScan" () ((variant "CohScan" (ConPos (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))) ())
(DData Public "CohSweep" () ((variant "CohSweepOwn" (ConPos)) (variant "CohSweepGlobal" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DData Public "KeyEntry" () ((variant "KeyEntry" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyCon "Ty") (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Int")))) ())
(DData Public "Undetermined" () ((variant "KeepNone" (ConPos)) (variant "CountImpls" (ConPos (TyCon "IfaceRef"))) (variant "CommitSuper" (ConPos))) ())
(DData Public "EntailKind" () ((variant "EKReturn" (ConPos (TyCon "Mono") (TyCon "Bool"))) (variant "EKNumReturn" (ConPos (TyCon "ClassPredicate") (TyCon "Mono") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "EKNestedTop" (ConPos (TyCon "IfaceRef") (TyCon "Undetermined") (TyCon "ReqWalk") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "EKArg" (ConPos (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "EKOp" (ConPos (TyCon "Bool"))) (variant "EKPredicateOp" (ConPos (TyCon "Bool") (TyCon "ClassPredicate")))) ())
(DData Public "ImplUniverse" () ((variant "ImplUniverse" (ConPos (TyCon "ImplScope") (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow")) (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))))) ())
(DData Public "GoalReach" () ((variant "ReachNone" (ConPos)) (variant "ReachOne" (ConPos (TyCon "ImplRow"))) (variant "ReachMany" (ConPos))) ())
(DData Public "LiveGoal" () ((variant "LiveGoal" (ConNamed (field "lgModule" (TyCon "String")) (field "lgBinding" (TyCon "Int")) (field "lgVerdict" (TyCon "HeldVerdict")) (field "lgGoal" (TyCon "UObligation"))))) ())
(DData Public "HeldVerdict" () ((variant "HeldUndetermined" (ConPos (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "GoalWindow"))) (variant "HeldWritten" (ConPos (TyCon "WrittenContext")))) ())
(DData Public "GoalWindow" () ((variant "GoalWindow" (ConNamed (field "gwGoals" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "UObligation")))) (field "gwByIndex" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "UObligation"))) (field "gwByVar" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) (field "gwPredsByVar" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))) ())
(DData Public "DeclaringBinder" () ((variant "DeclaredBySignature" (ConPos)) (variant "DeclaredByMethod" (ConPos (TyCon "String") (TyCon "Ty"))) (variant "DeclaredByAnnotation" (ConPos (TyCon "ScopeId")))) ())
(DData Public "WrittenContext" () ((variant "WrittenContext" (ConNamed (field "wcBinder" (TyCon "DeclaringBinder")) (field "wcVarMaps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))) (field "wcVars" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wcRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wcGivens" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "wcReported" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))) ())
(DData Public "HeldWrittenGoal" () ((variant "HeldWrittenGoal" (ConNamed (field "hwContext" (TyCon "WrittenContext")) (field "hwGoal" (TyCon "UObligation")) (field "hwFrozen" (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))))))) ())
(DData Public "AnnotatedGoal" () ((variant "AnnotatedGoal" (ConNamed (field "agContext" (TyCon "WrittenContext")) (field "agGoal" (TyCon "UObligation"))))) ())
(DData Public "SuperGoalEntry" () ((variant "SuperGoalEntry" (ConNamed (field "sgWalk" (TyCon "ReqWalk")) (field "sgIface" (TyCon "IfaceRef")) (field "sgArgs" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "ScopedImplMethod" () ((variant "ScopedImplMethod" (ConNamed (field "simMethod" (TyCon "ImplMethod")) (field "simScope" (TyCon "ScopeId"))))) ())
(DData Public "MethodBodyKind" () ((variant "ImplBody" (ConPos (TyCon "ImplBodySite"))) (variant "DefaultBody" (ConPos))) ())
(DData Public "FileBoundCandidate" () ((variant "FunctionInSlot" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono") (TyCon "ScopeId"))) (variant "InstanceOf" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono") (TyCon "ScopeId"))) (variant "ComposedOf" (ConPos (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Mono") (TyCon "ScopeId"))) (variant "CalledAtRow" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId") (TyCon "Bool"))) (variant "FunctionBody" (ConPos (TyCon "Expr") (TyCon "Int") (TyCon "Mono") (TyCon "ScopeId"))) (variant "ForcedBody" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId"))) (variant "PackedFlow" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) ())
(DData Public "OwnCall" () ((variant "OwnCall" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId") (TyCon "Expr")))) ())
(DData Public "HeadScope" () ((variant "HeadHolds" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "HeadShapeDiffers" (ConPos)) (variant "HeadRowsDiffer" (ConPos))) ())
(DData Public "HeadUse" () ((variant "JudgesHead" (ConPos)) (variant "ReadsHead" (ConPos))) ())
(DData Public "QualifierDebt" () ((variant "QualifierTop" (ConPos (TyCon "Authority"))) (variant "QualifierSame" (ConPos (TyCon "Authority") (TyCon "Authority")))) ())
(DData Public "OpenEffectScope" () ((variant "OpenEffectScope" (ConNamed (field "oesFlows" (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono"))) (TyCon "Int"))) (field "oesImplObls" (TyCon "Int")) (field "oesObls" (TyCon "Int")) (field "oesHeld" (TyCon "Int"))))) ())
(DData Public "ImplBodySite" () ((variant "ImplBodySite" (ConNamed (field "ibImplTvMap" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "ibHeadSig" (TyCon "SigVars")) (field "ibHeadMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "ibRequires" (TyApp (TyCon "List") (TyCon "Require"))) (field "ibScope" (TyCon "ScopeId"))))) ())
(DData Public "MethodBodyInstance" () ((variant "MethodBodyInstance" (ConNamed (field "mbiExpected" (TyCon "Mono")) (field "mbiContractForce" (TyCon "EffRow")) (field "mbiCheckedForce" (TyFun (TyCon "Unit") (TyCon "EffRow"))) (field "mbiSigVars" (TyCon "SigVars")) (field "mbiSurvivors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mbiDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mbiNamedVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))) ())
(DData Public "MethodBodyCheck" () ((variant "MethodBodyCheck" (ConNamed (field "mbcLaundered" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "Atom")))) (field "mbcEagerIndexed" (TyApp (TyCon "List") (TyCon "String"))) (field "mbcPerformedAt" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "HeadVarRoot" () ((variant "TypeVarRoot" (ConPos (TyCon "Int"))) (variant "RowVarRoot" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "HeadVarRoot")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TypeVarRoot" (PVar "$der$a0")) (PCon "TypeVarRoot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "RowVarRoot" (PVar "$der$a0")) (PCon "RowVarRoot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "DeclaredIndices" () ((variant "DeclaredIndices" (ConNamed (field "dxRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "dxAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DData Public "ScopedMember" () ((variant "ScopedMember" (ConNamed (field "smName" (TyCon "String")) (field "smMono" (TyCon "Mono")) (field "smOwned" (TyCon "BindingSummary")) (field "smDeclared" (TyApp (TyCon "Ref") (TyCon "DeclaredIndices"))) (field "smDeclaredVars" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (field "smSigned" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "smRecursive" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "EnvBinding")))) (field "smForce" (TyApp (TyCon "Option") (TyCon "EffRow"))) (field "smForceBound" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "EffRow")))) (field "smScope" (TyCon "ScopeId"))))) ())
(DData Public "ConstraintReg" () ((variant "ConstraintReg" (ConNamed (field "crName" (TyCon "String")) (field "crScope" (TyCon "ScopeId")) (field "crSigVars" (TyCon "SigVars")) (field "crIfaceMonos" (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) (field "crArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "ScopedScheme" () ((variant "ScopedScheme" (ConNamed (field "ssName" (TyCon "String")) (field "ssScheme" (TyCon "Scheme")) (field "ssScope" (TyCon "ScopeId"))))) ())
(DData Public "BindingRole" () ((variant "RoleQuantifies" (ConPos)) (variant "RoleMonomorphic" (ConPos)) (variant "RoleDeclared" (ConPos))) ())
(DData Public "ModuleBindings" () ((variant "ModuleBindings" (ConNamed (field "mbSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "mbStandaloneSchemes" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "mbMethodContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))))) ())
(DData Public "ExportBinding" () ((variant "ExportBinding" (ConNamed (field "xbScheme" (TyCon "Scheme")) (field "xbStandalone" (TyApp (TyCon "Option") (TyCon "Scheme"))) (field "xbExtern" (TyCon "Bool")) (field "xbDictionary" (TyCon "Bool"))))) ())
(DData Public "LocalBinder" () ((variant "LocalBinder" (ConNamed (field "lbName" (TyCon "String")) (field "lbLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "lbMono" (TyCon "Mono")) (field "lbContext" (TyApp (TyCon "List") (TyCon "VecObl")))))) ())
(DData Public "ModuleSeed" () ((variant "ModuleSeed" (ConNamed (field "msSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "msImportedValues" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "msImportedNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msImportedExterns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msImportedDictNames" (TyApp (TyCon "List") (TyCon "String"))) (field "msSuppliers" (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String")))))))) ())
(DData Public "PreludePreamble" () ((variant "PreludePreamble" (ConNamed (field "ppEnvAcc" (TyCon "DeclEnvAcc")) (field "ppMarkFacts" (TyCon "PreludeMarkFacts"))))) ())
(DData Public "GraphOut" () ((variant "GOutDiags" (ConPos)) (variant "GOutTrees" (ConPos))) ())
(DData Public "ModuleServe" ("e") ((variant "ModuleServe" (ConNamed (field "msServed" (TyApp (TyCon "List") (TyCon "String"))) (field "msFrozen" (TyCon "Int")) (field "msStep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "ServeStep") (TyVar "e"))))))))) ())
(DData Public "ServeStep" ("e") ((variant "ServeHit" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyVar "e") (TyApp (TyCon "ModuleServe") (TyVar "e")))) (variant "ServeCheck" (ConPos (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "e"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "e"))) (TyApp (TyCon "ModuleServe") (TyVar "e")))))))))) ())
(DData Public "GraphDrive" () ((variant "GraphDrive" (ConNamed (field "gdPerMod" (TyApp (TyCon "List") (TyCon "ModDiags"))) (field "gdCoreSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "gdCoreContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))) (field "gdCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "gdModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "gdResidual" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "gdEvTable" (TyCon "EvTable")) (field "gdDispositions" (TyCon "DispositionTable")) (field "gdBinders" (TyCon "BinderTypeTable")) (field "gdReport" (TyCon "TcReport")) (field "gdGraph" (TyCon "GraphCtx")) (field "gdOutputs" (TyCon "DriveOutputs"))))) ())
(DData Public "ElabFacts" () ((variant "ElabFacts" (ConNamed (field "efManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "efBinders" (TyCon "BinderTypeTable")) (field "efEntryOutcome" (TyCon "EntryOutcome")) (field "efInitOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig true "elabFactsOf" (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "BinderTypeTable") (TyCon "ElabFacts"))))
(DFunDef false "elabFactsOf" ((PVar "outputs") (PVar "binders")) (ERecordCreate "ElabFacts" ((fa "efManifests" (EFieldAccess (EVar "outputs") "doManifests")) (fa "efBinders" (EVar "binders")) (fa "efEntryOutcome" (EFieldAccess (EVar "outputs") "doEntryOutcome")) (fa "efInitOrders" (EFieldAccess (EVar "outputs") "doInitOrders")))))
(DData Public "ElabResult" () ((variant "ElabResult" (ConNamed (field "erCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "erModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "erPerModule" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))) (field "erResidual" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "erEvidence" (TyCon "EvTable")) (field "erDispositions" (TyCon "DispositionTable")) (field "erFacts" (TyCon "ElabFacts"))))) ())
(DData Public "MarkCtx" () ((variant "MarkCtx" (ConNamed (field "mcRp" (TyFun (TyCon "String") (TyCon "Bool"))) (field "mcAn" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DData Public "StampStep" () ((variant "SSNumlitFloats" (ConPos)) (variant "SSReturnSites" (ConPos)) (variant "SSBinopSites" (ConPos)) (variant "SSUnopSites" (ConPos)) (variant "SSArithSites" (ConPos)) (variant "SSArgStamps" (ConPos)) (variant "SSRecDictApps" (ConPos)) (variant "SSDictApps" (ConPos)) (variant "SSMethodDicts" (ConPos))) ())
(DData Public "StampCtx" () ((variant "StampCtx" (ConNamed (field "scModule" (TyCon "String")) (field "scModuleCtx" (TyCon "ModuleCtx")) (field "scRpNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scGoals" (TyApp (TyCon "List") (TyCon "Obligation"))) (field "scNumlits" (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Route"))))) (field "scLiveLocs" (TyApp (TyCon "List") (TyCon "String"))) (field "scInit" (TyApp (TyCon "Option") (TyFun (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Route")))) (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))))) ())
(DData Public "DrainFinding" () ((variant "DrainFinding" (ConNamed (field "dfModule" (TyCon "String")) (field "dfDiag" (TyCon "TcDiag")) (field "dfVerdict" (TyCon "Bool")) (field "dfLive" (TyCon "Bool"))))) ())
(DData Public "MarkSets" () ((variant "MarkSets" (ConNamed (field "msReturnMarks" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msArgMarks" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msPreludeDictNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msScopeClass" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))) (field "msAliasKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))) (field "msReference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))) (field "msNamespace" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))) (field "msSpellings" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String"))))) (field "msDeclared" (TyFun (TyCon "Ident") (TyCon "Bool")))))) ())
(DData Public "AliasKeyBinding" () ((variant "AliasKeyValue" (ConPos)) (variant "AliasKeyMethod" (ConPos (TyCon "Ident"))) (variant "AliasKeyAmbiguous" (ConPos (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "String")))) (variant "AliasKeyUnknown" (ConPos))) ())
(DImpl true "Eq" ((TyCon "AliasKeyBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AliasKeyValue") (PCon "AliasKeyValue")) () (EVar "True")) (arm (PTuple (PCon "AliasKeyMethod" (PVar "$der$a0")) (PCon "AliasKeyMethod" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "AliasKeyAmbiguous" (PVar "$der$a0") (PVar "$der$a1")) (PCon "AliasKeyAmbiguous" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AliasKeyUnknown") (PCon "AliasKeyUnknown")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AliasKeyBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "AliasKeyValue") () (ELit (LString "AliasKeyValue"))) (arm (PCon "AliasKeyMethod" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AliasKeyMethod ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "AliasKeyAmbiguous" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AliasKeyAmbiguous ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AliasKeyUnknown") () (ELit (LString "AliasKeyUnknown")))))))
(DData Public "ScopeClass" () ((variant "ScopeValue" (ConPos)) (variant "ScopeMethod" (ConPos)) (variant "ScopeOther" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ScopeClass")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ScopeValue") (PCon "ScopeValue")) () (EVar "True")) (arm (PTuple (PCon "ScopeMethod") (PCon "ScopeMethod")) () (EVar "True")) (arm (PTuple (PCon "ScopeOther") (PCon "ScopeOther")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScopeClass")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ScopeValue") () (ELit (LString "ScopeValue"))) (arm (PCon "ScopeMethod") () (ELit (LString "ScopeMethod"))) (arm (PCon "ScopeOther") () (ELit (LString "ScopeOther")))))))
(DData Public "GraphPreamble" () ((variant "GraphPreamble" (ConNamed (field "gpRuntimeSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "gpCoreSchemes" (TyCon "ModuleBindings")) (field "gpCorePub" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))) (field "gpCoreContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))) (field "gpCoreTree" (TyApp (TyCon "List") (TyCon "Decl"))) (field "gpMarkSets" (TyCon "MarkSets")) (field "gpCoreCtx" (TyCon "ModuleCtx"))))) ())
(DData Public "PreludeMarkFacts" () ((variant "PreludeMarkFacts" (ConNamed (field "pmfReturnPos" (TyApp (TyCon "List") (TyCon "String"))) (field "pmfMethodConstraints" (TyApp (TyCon "List") (TyCon "String"))) (field "pmfArgDispatch" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "pmfArgDispatchById" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "pmfConstrainedNames" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "ModuleMarking" () ((variant "ModuleMarking" (ConNamed (field "mmCtx" (TyCon "MarkCtx")) (field "mmTop" (TyApp (TyCon "OrdMap") (TyCon "NameRef"))) (field "mmDictSet" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "mmUserNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mmExterns" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "refBindingId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Int")))))
(DFunDef false "refBindingId" ((PVar "mctx") (PVar "x") (PCon "Global" PWild)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeDefIdsRef") "value"))))
(DFunDef false "refBindingId" (PWild PWild (PCon "Local" PWild)) (ELit (LInt 0)))
(DData Public "PassEvidence" () ((variant "PassEvidence" (ConPos (TyCon "EvIndex") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "EvVal")))))) ())
(DData Public "PassMethod" () ((variant "PassMethod" (ConPos (TyCon "String") (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))) ())
(DData Public "Accumulate" () ((variant "AccumulateNone" (ConPos)) (variant "AccumulateBoth" (ConPos))) ())
(DData Public "ModulePlace" () ((variant "LastModule" (ConPos)) (variant "NotLastModule" (ConPos))) ())
(DData Public "FoldPlan" ("e" "acc") ((variant "FoldPlan" (ConNamed (field "fpAccumulate" (TyCon "Accumulate")) (field "fpWorker" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleBindings") (TyVar "e") (TyCon "ModuleCtx"))))))))) (field "fpCollect" (TyFun (TyCon "ModulePlace") (TyFun (TyCon "String") (TyFun (TyVar "e") (TyFun (TyVar "acc") (TyVar "acc")))))) (field "fpBaseSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "fpCoreV" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))) ())
