# META
source_lines=895
stages=DESUGAR,MARK
# SOURCE
-- One module's checked diagnostics-arm contribution as a value, the key it is
-- valid under, and the one process cache of them.
--
-- A `ModuleInterface` is what a diagnostics drive needs from a module before the
-- entry to continue as if it had checked it: the module's frozen diagnostics row,
-- its own export bindings, and the rows its check added to the graph record.  It is
-- admissible by `prelude_interface.mdk`'s rule: no `Decl`, no `Ref`, no live
-- `Scheme`.  Every scheme, slot and record a later module reads is copied over
-- fresh cells when it is recorded and again each time it is applied, so no drive
-- shares a cell with another; the diagnostics row is frozen once and only rendered.
--
-- What a module's check adds, and how `applyModuleInterface` replays it:
--   * the lists a module prepends to (the constructor universe, the predicate slots,
--     the declared prefixes, the scheme obligations, the evidence entries and the
--     sticky diagnostics): the recorded prefix, in front of the current list.  A
--     module's check re-orders the bare slot rows it does not own without changing
--     any first-match lookup, so the replayed order answers every reader alike;
--   * the dispatch-index universe, which a module appends to: the recorded suffix;
--   * the function-name universe, the existential and pattern-authority ids, the
--     binder rows and the grant tables: the recorded new keys, inserted;
--   * the constructor and record populations: the module's own rows, inserted by
--     identity (`spInsert`), then its floor-only spellings.
-- Nothing else a module writes is read by a later module on the diagnostics arm: a
-- module records only after its goals are drained, and its given environment,
-- scopes and evidence cells are read only inside it.  No id is relocated: binder
-- and evidence ordinals are process-global.  The variable ids an interface holds
-- that a drive could meet are its existential and pattern-authority ids, which come
-- from the effect-variable counter (`tc_vars.mdk:freshAuthvarRanged` calls
-- `tc_mono.mdk:newEffvarId`); a drive that serves starts both counters above the
-- largest of them (`Lineage`, `tc_state.mdk:raiseToHighWater`).  A quantified id
-- needs no such start: `tc_scheme.mdk:instantiate` replaces each by a fresh
-- variable.  A module whose own roots keep a variable no quantifier binds (a weak
-- top-level variable the drain does not default) is never recorded
-- (`serve_policy.mdk:ownRootsOpen`), and neither is a REPL input that exports a type with an
-- effect row no quantifier binds (`serve_policy.mdk:holdsOpenRow`).  The
-- evidence cells a served module minted are not carried, so the
-- served drive's evidence table lacks their entries; no diagnostics-arm reader reads
-- that table.
--
-- A tree drive needs more of a module than its interface: the trees the drive
-- continues with, and the rows its graph-end passes read for them (`ModuleTrees`).
-- The trees are the module's marked trees, taken before `dictPass`, which the
-- serving drive runs again over the whole graph. The trees hold no cells.
-- The captured grant occurrences and file bounds share the recording check's
-- authority variables: the grant pass resolves one against the other.
-- In process the trees' evidence ordinals stay below
-- every ordinal the serving drive mints, so they are carried as recorded.
--
-- The cache holds one interface per module id, the newest recorded, with no count
-- cap.  Each recorded interface carries a process serial, and an importer's key
-- carries the serial of each import (`moduleInterfaceIdentity`), so an importer
-- whose import was re-recorded misses without any digest.
import types.tc_goals.{EvCell(..), SiteCell(..)}
import types.tc_types.{
  GraphCtx(..), CrossRun(..), GraphRun(..), ModuleCtx(..), ModuleCells(..),
  LocalAbs(..), LocalAbsState(..)
}
import types.tc_slots.{PredicateSlot, MethodPredicateSlot, CDeclaredPrefix}
import types.tc_decl_envs.{RecordInfo, PublishedInvocationView(..)}
import types.tc_grant_state.{
  GrantState(..), MethodGrant, GrantBinder, GrantOcc, grantTopKey,
  methodGrantKey, setGrantIds
}
import types.tc_slot_tables.{
  qualRows, qualPrepend, funSlotRows, funSlotTablePrepend
}
import types.tc_bindings.{ExportBinding(..)}
import frontend.ast.{
  TabKey, DataVis, Variant, EvTable, Ident, Decl(..), EvEntry(..), EvVal(..),
  EvId(..), IfaceMethod(..), declBinderNames
}
import list.{drop, take, mapAccum}
import map as M
import map.{Map}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omDelete, omLookup, omHasKey, omRestrict,
  omFromNames, omFromPairs
}
import support.util.{joinNl, lenKey, listLen, isNonEmptyL, dedup, lookupAssoc}
import types.invocation_basis.{invocationViewOf, publishInvocationView}
import types.prelude_interface.{
  freezeScheme, thawScheme, zonkSlot, zonkMethodSlot, zonkRecord, mapSlots
}
import types.publish.{
  ModDiags, PubScheme(..), TcDiag, emptyZonk, zonkScheme, zonkVecObl
}
import types.registry.{SpellingPop, spInsert, spMap, spRows, spFloor}
import types.effect_rows.{EffRow}
import types.repr.{IfaceRef, Mono, VecObl}
import types.route_key.{EvIndex, evidenceLookup, ifaceWordOf, replaceEntryIn}
import types.runtime_types.{BinderRow, BinderTypeTable, addBinderRow}
import types.stored_reads.{StoredRow, addStored, storedRowsOf}

-- ── the key ─────────────────────────────────────────────────────────────────

-- What an interface is valid under: the module id, the source key its driver passes
-- (the module id, its path and the exact source the loader parsed), the identity of
-- each direct import, and the drive's graph key (its configuration, the prelude
-- generation and every module's instance heads),
-- followed by the interface declarations of the modules before it, whose method
-- names it reads by bare name. An import that was checked and not recorded has a
-- serial no interface carries.
public export data ModuleKey = ModuleKey {
  mkModule : String,
  mkSource : String,
  mkImports : List (String, String),
  mkGraph : String,
}

-- The source key of a loaded module: its id, its path and the exact source the
-- loader parsed.  A keyed drive's step keys and the key an interface read from a
-- file is seeded under are both this text, so a seeded interface hits only the
-- source it was keyed by.
export
moduleSourceKey : String -> String -> String -> String
moduleSourceKey mid path src = joinNl [mid, path, src]

-- The one rendering of a key, which the cache compares.  Every field is
-- length-prefixed, so two keys render alike only when they are equal.
export
moduleKeyText : ModuleKey -> String
moduleKeyText k =
  joinNl
    ([lenKey k.mkModule, lenKey k.mkSource, lenKey k.mkGraph]
      ++ map importPairText k.mkImports)

-- A direct import's id and identity, length-prefixed each.
importPairText : (String, String) -> String
importPairText imp = "\{lenKey (fst imp)}\{lenKey (snd imp)}"

-- What an interface FILE is valid under: a function of the module's import
-- closure and nothing else.  `fkSource` is the digest of the module's source text,
-- never its path, so a copied or installed tree keys alike.  `fkImports` pairs each
-- direct import with the digest of that import's own key text, so an edit anywhere
-- in the closure reaches every module above it; an import outside the loaded modules
-- (the prelude) is covered by `fkPrelude`, the digests of the two prelude texts.
-- No instance head, signature name or IO join is a field: a module's file must hold
-- the same content wherever in a load order it is checked.
public export data FileKey = FileKey {
  fkModule : String,
  fkSource : String,
  fkImports : List (String, String),
  fkPrelude : List String,
  fkCompiler : String,
  fkFormat : Int,
}

-- The one rendering of a file key.  Every field is length-prefixed, so two keys
-- render alike only when they are equal.
export
fileKeyText : FileKey -> String
fileKeyText k =
  joinNl
    ([
        lenKey k.fkModule,
        lenKey k.fkSource,
        lenKey k.fkCompiler,
        lenKey (intToString k.fkFormat),
        lenKey (joinNl (map lenKey k.fkPrelude)),
      ]
      ++ map importPairText k.fkImports)

-- A loaded module as its file key reads it: its id, its source text and the ids
-- of its direct imports.
export type ModuleSource = (String, String, List String)

-- Each row carries the digest of the exact source loaded for that module.
export
fileKeysFromDigests : (String -> String) ->
  Int ->
  List String ->
  String ->
  List (String, String, List String) ->
  List FileKey
fileKeysFromDigests digest format prelude compiler modules =
  let template = FileKey {
    fkModule = "",
    fkSource = "",
    fkImports = [],
    fkPrelude = prelude,
    fkCompiler = compiler,
    fkFormat = format,
  }
  snd (mapAccum (keyOne digest template) omEmpty modules)

-- [template] with the module's own id, source digest and import digests filled in.
keyOne : (String -> String) ->
  FileKey ->
  OrdMap String ->
  (String, String, List String) ->
  (OrdMap String, FileKey)
keyOne digest template seen (modId, sourceDigest, imports) =
  let key = { template |
    fkModule = modId,
    fkSource = sourceDigest,
    fkImports = importDigests seen imports,
  }
  (omInsert modId (digest (fileKeyText key)) seen, key)

importDigests : OrdMap String -> List String -> List (String, String)
importDigests seen imports =
  filterMap (i => map (d => (i, d)) (omLookup i seen)) imports

-- ── the interface value ─────────────────────────────────────────────────────

-- An export binding over fresh cells.  Its scheme and its standalone alternative are
-- copied with one zonk state, so a variable the two share stays one variable.
public export data FrozenExport = FrozenExport {
  feScheme : PubScheme,
  feStandalone : Option PubScheme,
  feExtern : Bool,
  feDictionary : Bool,
}

-- `miExports` is what every importer reads.  `miPrivate` is the rest of the
-- module's top-level value bindings, which only its test sibling reads
-- (`docs/design/TEST-SIBLING-ACCESS-DESIGN.md` §3.1): the interface records
-- both whoever imports the module, and the drive selects when it applies it.
public export data ModuleInterface = ModuleInterface {
  miKey : ModuleKey,
  miKeyText : String,
  miSerial : Int,
  -- What importers observe of the module, as a digest, when the drive that
  -- holds it names modules by that (`StepKeys.RecordingForFiles`); else "".
  miContent : String,
  miRow : ModDiags,
  miExports : List (String, FrozenExport),
  miPrivate : List (String, FrozenExport),
  miDispatchIdx : List ((IfaceRef, String), Int),
  miDataCtors : List (TabKey, (DataVis, List String, List Variant)),
  miCtorPop : SpellingPop PubScheme,
  miRecordPop : SpellingPop RecordInfo,
  miFunSlots : List (String, List PredicateSlot),
  miFunSlotsQual : List ((String, String), List PredicateSlot),
  miDeclared : List (String, CDeclaredPrefix),
  miDeclaredQual : List ((String, String), CDeclaredPrefix),
  miMethodSlots : List (String, List MethodPredicateSlot),
  miMethodSlotsQual : List ((String, String), List MethodPredicateSlot),
  miSchemeOblsQual : List ((String, String), List VecObl),
  miExistentials : List Int,
  miPatternAuth : List Int,
  miRefusedAliases : List String,
  miAnyExistentials : Bool,
  miEvTable : EvTable,
  miBinders : List BinderRow,
  miTopIds : List (String, List Int),
  miMethodGrants : List (String, MethodGrant),
  miSticky : List (String, TcDiag),
  -- What storing the module's definitions without parameters reads of their
  -- dictionaries, private ones' rows included: a re-export or an impl can carry them.
  miStoredReads : List StoredRow,
  miInvocationView : PublishedInvocationView,
  miTrees : Option ModuleTrees,
}

-- A module's tree content, recorded by a tree drive (`None` on an interface a
-- diagnostics drive recorded, which a tree drive does not serve):
--   * its marked trees;
--   * the entries of the method and site cells its check minted, as the check left
--     them; the grant pass of the serving drive still counts a method's grants into
--     the arity of its occurrences;
--   * the rows the graph-end passes read for its trees: the grant ids of each of its
--     top-level binders, the abstraction and grant ids of each local it named and the
--     grants of each method its interfaces declare, keyed by names that carry the
--     module's id and so recorded for every such name, with an empty list or `None`
--     where it takes none; the file bounds of its sites, keyed by the module and the
--     site; and the authority variables no caller supplies;
--   * the names it promoted, which a later module is marked with, and its `main`;
--   * its initialisation-order row as its check recorded it, `None` when the check
--     recorded none, which a replay keeps absent rather than empty.
public export data ModuleTrees = ModuleTrees {
  mtMarked : List Decl,
  mtEvidence : EvTable,
  mtEvFirst : Int,
  mtEvCount : Int,
  -- Uses minted since the module started, keyed by its evidence ordinals.
  mtGrantOccs : List (Int, GrantOcc),
  mtGrantOnly : List Int,
  mtTopIds : List (String, List Int),
  mtLocalAbs : List (String, Option LocalAbs),
  mtLocalIds : List (String, List Int),
  mtMethodGrants : List (String, Option MethodGrant),
  mtSourceless : List Int,
  mtBounds : List (String, List (EffRow, List GrantBinder)),
  mtValueBounds : List (String, List (Mono, List GrantBinder)),
  mtPromoted : (String, List String),
  mtMain : Option PubScheme,
  mtInitOrder : Option (String, List String),
}

-- The rows of a graph record a module's check adds to, read at one point: the
-- view before the module and the view after it are what an interface records the
-- difference of.
export data ModuleRows = ModuleRows {
  mrDispatchIdx : List ((IfaceRef, String), Int),
  mrDataCtors : List (TabKey, (DataVis, List String, List Variant)),
  mrFunSlots : List (String, List PredicateSlot),
  mrFunSlotsQual : List ((String, String), List PredicateSlot),
  mrDeclared : List (String, CDeclaredPrefix),
  mrDeclaredQual : List ((String, String), CDeclaredPrefix),
  mrMethodSlots : List (String, List MethodPredicateSlot),
  mrMethodSlotsQual : List ((String, String), List MethodPredicateSlot),
  mrSchemeOblsQual : List ((String, String), List VecObl),
  mrExistentials : Map Int Unit,
  mrPatternAuth : Map Int Unit,
  mrRefusedAliases : OrdMap Unit,
  mrAnyExistentials : Bool,
  mrEvTable : EvTable,
  mrBinders : BinderTypeTable,
  mrBinderLog : List Int,
  mrTopIds : OrdMap (List Int),
  mrMethodGrants : OrdMap MethodGrant,
  mrSticky : List (String, TcDiag),
  mrEvCounter : Int,
  mrSourceless : Map Int Unit,
  mrBounds : OrdMap (List (EffRow, List GrantBinder)),
  mrValueBounds : OrdMap (List (Mono, List GrantBinder)),
}

export
captureModuleRows : GraphCtx -> ModuleRows
captureModuleRows g =
  let c = g.crossRun
  let r = g.graphRun
  let logged = r.binderLog.value
  r.binderLog := []
  ModuleRows {
    mrDispatchIdx = c.universeMethodDispatchIdxByIdRef.value,
    mrDataCtors = c.universeDataCtors.value,
    mrFunSlots = funSlotRows c.crossModuleFunPredicateSlotsRef.value,
    mrFunSlotsQual = qualRows c.crossModuleFunPredicateSlotsQualRef.value,
    mrDeclared = c.crossModuleFunConstraintDeclaredRef.value,
    mrDeclaredQual = qualRows c.crossModuleFunConstraintDeclaredQualRef.value,
    mrMethodSlots = c.crossModuleMethodPredicateSlotsRef.value,
    mrMethodSlotsQual = qualRows c.crossModuleMethodPredicateSlotsQualRef.value,
    mrSchemeOblsQual = qualRows c.crossModuleSchemeOblsQualRef.value,
    mrExistentials = r.ctorExistentialsRef.value,
    mrPatternAuth = r.patternAuthIdsRef.value,
    mrRefusedAliases = r.refusedAliasesRef.value,
    mrAnyExistentials = r.anyExistentialsRef.value,
    mrEvTable = r.evTable.value,
    mrBinders = r.binderRows.value,
    mrBinderLog = logged,
    mrTopIds = r.grants.gsTopIds.value,
    mrMethodGrants = r.grants.gsMethods.value,
    mrSticky = g.typeErrorsStickyDiags.value,
    mrEvCounter = r.evCounter.value,
    mrSourceless = r.grants.gsSourceless.value,
    mrBounds = r.grants.gsBounds.value,
    mrValueBounds = r.grants.gsValueBounds.value,
  }

-- ── freeze and apply ────────────────────────────────────────────────────────

-- The rows [after] holds in front of [before]'s.
newPrefix : List a -> List a -> List a
newPrefix after before = take (listLen after - listLen before) after

zonkObls : List (k, List VecObl) -> List (k, List VecObl)
zonkObls rows =
  map (row => (fst row, snd (mapAccum zonkVecObl emptyZonk (snd row)))) rows

freezeExport : ExportBinding -> FrozenExport
freezeExport xb =
  let (z, s) = zonkScheme emptyZonk xb.xbScheme
  FrozenExport {
    feScheme = PubScheme { psScheme = s, psContext = [] },
    feStandalone =
      map
        (alt => PubScheme { psScheme = snd (zonkScheme z alt), psContext = [] })
        xb.xbStandalone,
    feExtern = xb.xbExtern,
    feDictionary = xb.xbDictionary,
  }

thawExport : FrozenExport -> ExportBinding
thawExport fe =
  let (z, s) = zonkScheme emptyZonk fe.feScheme.psScheme
  ExportBinding {
    xbScheme = s,
    xbStandalone = map (alt => snd (zonkScheme z alt.psScheme)) fe.feStandalone,
    xbExtern = fe.feExtern,
    xbDictionary = fe.feDictionary,
  }

-- The interface of a module just checked and drained: [row] is its frozen
-- diagnostics row, [exports] its own export bindings and [private] the rest of its
-- top-level bindings, [before] the view taken before its check, [mctx] its record
-- after the drain and [trees] its tree content, which only a tree drive records.
-- [served] asks for the private bindings and the invocation view, which only a
-- later hit in this process reads.
export
freezeModuleInterface : ModuleKey ->
  Int ->
  ModDiags ->
  List (String, ExportBinding) ->
  List (String, ExportBinding) ->
  ModuleRows ->
  ModuleCtx ->
  Option ModuleTrees ->
  Bool ->
  ModuleInterface
freezeModuleInterface key serial row exports private before mctx trees served =
  let after = captureModuleRows mctx.mcGraph
  let (ctorPop, recordPop) = mctx.mcCells.ownPopsRef.value
  let existentials =
    M.keys (M.difference after.mrExistentials before.mrExistentials)
  ModuleInterface {
    miKey = key,
    miKeyText = moduleKeyText key,
    miSerial = serial,
    miContent = "",
    miRow = row,
    miExports = map (b => (fst b, freezeExport (snd b))) exports,
    miPrivate =
      if served then map (b => (fst b, freezeExport (snd b))) private else [],
    miDispatchIdx = drop (listLen before.mrDispatchIdx) after.mrDispatchIdx,
    miDataCtors = newPrefix after.mrDataCtors before.mrDataCtors,
    miCtorPop = spMap freezeScheme ctorPop,
    miRecordPop = spMap zonkRecord recordPop,
    miFunSlots =
      mapSlots zonkSlot (newPrefix after.mrFunSlots before.mrFunSlots),
    miFunSlotsQual =
      mapSlots zonkSlot (newPrefix after.mrFunSlotsQual before.mrFunSlotsQual),
    miDeclared = newPrefix after.mrDeclared before.mrDeclared,
    miDeclaredQual = newPrefix after.mrDeclaredQual before.mrDeclaredQual,
    miMethodSlots =
      mapSlots
        zonkMethodSlot
        (newPrefix after.mrMethodSlots before.mrMethodSlots),
    miMethodSlotsQual =
      mapSlots
        zonkMethodSlot
        (newPrefix after.mrMethodSlotsQual before.mrMethodSlotsQual),
    miSchemeOblsQual =
      zonkObls (newPrefix after.mrSchemeOblsQual before.mrSchemeOblsQual),
    miExistentials = existentials,
    miPatternAuth =
      M.keys (M.difference after.mrPatternAuth before.mrPatternAuth),
    miRefusedAliases =
      M.keys (M.difference after.mrRefusedAliases before.mrRefusedAliases),
    -- Set by this module when it registered an existential constructor, or when it
    -- turned the flag on.
    miAnyExistentials =
      isNonEmptyL existentials
        || after.mrAnyExistentials && not before.mrAnyExistentials,
    miEvTable = newPrefix after.mrEvTable before.mrEvTable,
    miBinders = addedBinders before.mrBinders after,
    miTopIds = M.entries (M.difference after.mrTopIds before.mrTopIds),
    miMethodGrants =
      M.entries (M.difference after.mrMethodGrants before.mrMethodGrants),
    miSticky = newPrefix after.mrSticky before.mrSticky,
    miStoredReads =
      storedRowsOf key.mkModule mctx.mcGraph.crossRun.storedReadsRef.value,
    miInvocationView =
      if served then
        publishInvocationView (invocationViewOf mctx)
      else
        PublishedInvocationView [] [] [],
    miTrees = trees,
  }

-- The rows of the binders logged up to [after] that [held] lacks, by ordinal.
-- The log bounds the walk by what the module added, where a difference of the two
-- tables would walk every binder before it.
addedBinders : BinderTypeTable -> ModuleRows -> List BinderRow
addedBinders held after =
  map
    snd
    (M.entries
      (fold
        (acc i => addedBinder held after.mrBinders i acc)
        M.empty
        after.mrBinderLog))

addedBinder : BinderTypeTable ->
  BinderTypeTable ->
  Int ->
  Map Int BinderRow ->
  Map Int BinderRow
addedBinder held table i acc =
  if M.has i held then
    acc
  else match M.get i table
    Some row => M.insert i row acc
    None => acc

-- The tree content of module [mid], just checked and drained, from its marked trees
-- [marked], its frozen schemes [published], the view [before] taken before its check
-- and its record [mctx].
export
freezeModuleTrees : String ->
  List Decl ->
  List (String, PubScheme) ->
  ModuleRows ->
  ModuleCtx ->
  ModuleTrees
freezeModuleTrees mid marked published before mctx =
  let r = mctx.mcGraph.graphRun
  let gs = r.grants
  let locals = r.localAbs.lasMinted.value
  ModuleTrees {
    mtMarked = marked,
    mtEvidence = cellEntriesFrom r before.mrEvCounter,
    mtEvFirst = before.mrEvCounter,
    mtEvCount = r.evCounter.value - before.mrEvCounter,
    mtGrantOccs = M.entriesFrom (Some before.mrEvCounter) None gs.gsOccs.value,
    mtGrantOnly =
      map
        fst
        (M.entriesFrom (Some before.mrEvCounter) None gs.gsGrantOnly.value),
    mtTopIds =
      idsUnder
        (map (grantTopKey mid) (topBinderNames marked))
        gs.gsTopIds.value,
    mtLocalAbs =
      map
        (row => (fst row, map zonkLocalAbs (snd row)))
        (M.entries (omRestrict locals r.localAbs.lasBinders.value)),
    mtLocalIds = idsUnder locals gs.gsLocalIds.value,
    mtMethodGrants =
      map (k => (k, omLookup k gs.gsMethods.value)) (methodGrantKeys marked),
    mtSourceless =
      M.keys (M.difference gs.gsSourceless.value before.mrSourceless),
    mtBounds = M.entries (M.difference gs.gsBounds.value before.mrBounds),
    mtValueBounds =
      M.entries (M.difference gs.gsValueBounds.value before.mrValueBounds),
    mtPromoted = (mid, mctx.mcCells.promotedRef.value),
    mtMain = lookupAssoc "main" published,
    mtInitOrder =
      map
        (order => (mid, order))
        (lookupAssoc mid mctx.mcGraph.crossRun.initOrdersRef.value),
  }

-- Replays [t] into [g], the record the serving drive continues from, and returns
-- the module's marked trees.  Each row keyed by name replaces what another check of
-- the module id wrote under that name, and a name the recording holds no row for
-- loses the row it has, so the rows are the ones these trees were checked with.
export
applyModuleTrees : GraphCtx -> ModuleTrees -> List Decl
applyModuleTrees g t =
  let r = g.graphRun
  let gs = r.grants
  let las = r.localAbs
  r.evTable := t.mtEvidence ++ r.evTable.value
  gs.gsOccs :=
    fold (acc (i, occ) => M.insert i occ acc) gs.gsOccs.value t.mtGrantOccs
  gs.gsGrantOnly := insertIds t.mtGrantOnly gs.gsGrantOnly.value
  each (setGrantIds gs.gsTopIds) t.mtTopIds
  each (row => forgetLocalRows las gs (fst row)) t.mtLocalIds
  las.lasBinders :=
    omFromPairs
      (map (row => (fst row, map zonkLocalAbs (snd row))) t.mtLocalAbs)
      las.lasBinders.value
  each (setGrantIds gs.gsLocalIds) t.mtLocalIds
  gs.gsMethods :=
    fold
      (acc row => match snd row
        Some mg => omInsert (fst row) mg acc
        None => omDelete (fst row) acc)
      gs.gsMethods.value
      t.mtMethodGrants
  gs.gsSourceless := insertIds t.mtSourceless gs.gsSourceless.value
  gs.gsBounds := omFromPairs t.mtBounds gs.gsBounds.value
  gs.gsValueBounds := omFromPairs t.mtValueBounds gs.gsValueBounds.value
  g.promotionHarvestRef :=
    omInsert (fst t.mtPromoted) (snd t.mtPromoted) g.promotionHarvestRef.value
  match t.mtMain
    Some p => g.mainSchemeRef := Some (thawScheme p)
    None => ()
  match t.mtInitOrder
    Some row =>
      g.crossRun.initOrdersRef := row :: g.crossRun.initOrdersRef.value
    None => ()
  t.mtMarked

zonkLocalAbs : LocalAbs -> LocalAbs
zonkLocalAbs la = { la | laSlots = map zonkSlot la.laSlots }

-- Delete every row recorded under the renamed local binder [name].
export
forgetLocalRows : LocalAbsState -> GrantState -> String -> Unit
forgetLocalRows las gs name =
  las.lasBinders := omDelete name las.lasBinders.value
  las.lasRecOccs := omDelete name las.lasRecOccs.value
  gs.gsLocalIds := omDelete name gs.gsLocalIds.value

-- The keys of the methods the interfaces of [prog] declare.
methodGrantKeys : List Decl -> List String
methodGrantKeys prog = flatMap declMethodGrantKeys prog

declMethodGrantKeys : Decl -> List String
declMethodGrantKeys (DInterface { name, methods, ifaceOrigin, ... }) =
  map
    ((IfaceMethod m _ _ _) => methodGrantKey (ifaceWordOf ifaceOrigin name) m)
    methods
-- a declaration that declares no interface method
declMethodGrantKeys _ = []

-- Each of [keys] with the grant ids [table] holds under it, empty for none.
idsUnder : List String -> OrdMap (List Int) -> List (String, List Int)
idsUnder keys table = map (k => (k, optionOr [] (omLookup k table))) keys

-- The names the top-level definitions of [prog] bind.
topBinderNames : List Decl -> List String
topBinderNames prog = dedup (flatMap declBinderNames prog)

-- ── evidence cells ──────────────────────────────────────────────────────────

-- Every method and site cell of [r] minted at ordinal [lo] or later, as published
-- entries, method cells first: the per-node half of a drive's evidence table.
export
cellEntriesFrom : GraphRun -> Int -> EvTable
cellEntriesFrom r lo =
  let from = max 0 (lo - r.evBase)
  let cells = r.evCells.value
  let sites = r.siteCells.value
  methodCellEntriesFrom cells from (arrayLength cells - 1) []
    ++ siteCellEntriesFrom sites from (arrayLength sites - 1) []

methodCellEntriesFrom : Array (Option EvCell) ->
  Int ->
  Int ->
  EvTable ->
  EvTable
methodCellEntriesFrom arr lo i0 acc0 = go i0 acc0
  where
    go i acc
      | i < lo = acc
      | otherwise = match arrayGetUnsafe i arr
        None => go (i - 1) acc
        Some c =>
          let arity =
            optionOrPanic
              "method cell published before its selected scheme supplied an arity"
              c.ecArity.value
          go
            (i - 1)
            (EvEntry
                c.ecId
                (EvMethod
                  c.ecIface.value
                  arity
                  c.ecTag.value
                  c.ecImpl.value
                  c.ecMeth.value)
              :: acc)

siteCellEntriesFrom : Array (Option (EvId, SiteCell)) ->
  Int ->
  Int ->
  EvTable ->
  EvTable
siteCellEntriesFrom arr lo i0 acc0 = go i0 acc0
  where
    go i acc
      | i < lo = acc
      | otherwise = match arrayGetUnsafe i arr
        None => go (i - 1) acc
        Some (ev, c) => go (i - 1) (EvEntry ev (siteCellValue c) :: acc)

siteCellValue : SiteCell -> EvVal
siteCellValue (OpSite r _) = EvOne r.value
siteCellValue (LitSite f r) = EvLit f.value r.value
siteCellValue (HeadSite h) = EvHead h.value

-- The grant pass counts a method's grants into the arity of each of its
-- occurrences, which the published table carries.  An occurrence in a module the
-- drive served has no cell in this lineage, so the count goes to its entry in the
-- drive's index [idx], and the published table reads the served entries back out of
-- the index after the pass (`servedEntriesFrom`).
export
setServedArity : EvIndex -> EvId -> Int -> Unit
setServedArity idx ev arity =
  match evidenceLookup (Some idx) "served method occurrence" ev
    Ok (EvMethod iface _ tag impls meths) =>
      replaceEntryIn idx (EvEntry ev (EvMethod iface arity tag impls meths))
    Ok _ =>
      panic
        "evidence table: a method occurrence answered by another kind of entry"
    Err message => panic message

-- [rows] with each method entry below ordinal [base], the served ones, as [idx]
-- holds it.
export
servedEntriesFrom : EvIndex -> Int -> EvTable -> EvTable
servedEntriesFrom idx base rows = map (servedEntryIn idx base) rows

servedEntryIn : EvIndex -> Int -> EvEntry -> EvEntry
servedEntryIn idx base (e@(EvEntry ev (EvMethod _ _ _ _ _))) =
  let (EvId _ i) = ev
  if i < base then match evidenceLookup (Some idx) "served method occurrence" ev
    Ok v => EvEntry ev v
    Err message => panic message
  else
    e
servedEntryIn _ _ e = e

-- [own]'s rows inserted into [pop] by identity, each spelling's rows in their own
-- order, then [own]'s floor entries for the spellings that hold no row of [own].
mergePop : SpellingPop a -> SpellingPop a -> SpellingPop a
mergePop own pop =
  let rows = spRows own
  let withRows =
    fold
      (acc e => fold (acc2 row => insertRow (fst e) row acc2) acc (snd e))
      pop
      (M.entries rows)
  fold
    (acc e =>
      if omHasKey (fst e) rows then
        acc
      else
        spInsert None (fst e) "" (snd e) acc)
    withRows
    (M.entries (spFloor own))

insertRow : String -> (Ident, String, a) -> SpellingPop a -> SpellingPop a
insertRow spelling (ident, owner, payload) pop =
  spInsert (Some ident) spelling owner payload pop

insertIds : List Int -> Map Int Unit -> Map Int Unit
insertIds ids m = fold (acc i => M.insert i () acc) m ids

-- Replays [mi]'s rows into [g], the record the serving drive continues from, and
-- returns the module's diagnostics row and its own export bindings over fresh cells.
export
applyModuleInterface : GraphCtx ->
  ModuleInterface ->
  (ModDiags, List (String, ExportBinding))
applyModuleInterface g mi =
  let c = g.crossRun
  let r = g.graphRun
  let gs = r.grants
  c.universeMethodDispatchIdxByIdRef :=
    c.universeMethodDispatchIdxByIdRef.value ++ mi.miDispatchIdx
  c.universeDataCtors := mi.miDataCtors ++ c.universeDataCtors.value
  c.universeCtorPop :=
    mergePop (spMap thawScheme mi.miCtorPop) c.universeCtorPop.value
  c.universeRecordPop :=
    mergePop (spMap zonkRecord mi.miRecordPop) c.universeRecordPop.value
  c.crossModuleFunPredicateSlotsRef :=
    funSlotTablePrepend
      (mapSlots zonkSlot mi.miFunSlots)
      c.crossModuleFunPredicateSlotsRef.value
  c.crossModuleFunPredicateSlotsQualRef :=
    qualPrepend
      (mapSlots zonkSlot mi.miFunSlotsQual)
      c.crossModuleFunPredicateSlotsQualRef.value
  c.crossModuleFunConstraintDeclaredRef :=
    mi.miDeclared ++ c.crossModuleFunConstraintDeclaredRef.value
  c.crossModuleFunConstraintDeclaredQualRef :=
    qualPrepend
      mi.miDeclaredQual
      c.crossModuleFunConstraintDeclaredQualRef.value
  c.crossModuleMethodPredicateSlotsRef :=
    mapSlots zonkMethodSlot mi.miMethodSlots
      ++ c.crossModuleMethodPredicateSlotsRef.value
  c.crossModuleMethodPredicateSlotsQualRef :=
    qualPrepend
      (mapSlots zonkMethodSlot mi.miMethodSlotsQual)
      c.crossModuleMethodPredicateSlotsQualRef.value
  c.crossModuleSchemeOblsQualRef :=
    qualPrepend
      (zonkObls mi.miSchemeOblsQual)
      c.crossModuleSchemeOblsQualRef.value
  c.storedReadsRef := addStored mi.miStoredReads c.storedReadsRef.value
  r.ctorExistentialsRef :=
    insertIds mi.miExistentials r.ctorExistentialsRef.value
  r.patternAuthIdsRef := insertIds mi.miPatternAuth r.patternAuthIdsRef.value
  r.refusedAliasesRef :=
    omFromNames mi.miRefusedAliases r.refusedAliasesRef.value
  r.anyExistentialsRef := r.anyExistentialsRef.value || mi.miAnyExistentials
  r.evTable := mi.miEvTable ++ r.evTable.value
  r.binderRows :=
    fold (acc row => addBinderRow row acc) r.binderRows.value mi.miBinders
  gs.gsTopIds :=
    fold (acc e => omInsert (fst e) (snd e) acc) gs.gsTopIds.value mi.miTopIds
  gs.gsMethods :=
    fold
      (acc e => omInsert (fst e) (snd e) acc)
      gs.gsMethods.value
      mi.miMethodGrants
  g.typeErrorsSticky := g.typeErrorsSticky.value || isNonEmptyL mi.miSticky
  g.typeErrorsStickyDiags := mi.miSticky ++ g.typeErrorsStickyDiags.value
  (mi.miRow, map (b => (fst b, thawExport (snd b))) mi.miExports)

-- [mi]'s private bindings over fresh cells, for the drive whose test sibling
-- imports the module.
export
privateBindingsOf : ModuleInterface -> List (String, ExportBinding)
privateBindingsOf mi = map (b => (fst b, thawExport (snd b))) mi.miPrivate

-- ── the process cache ───────────────────────────────────────────────────────

-- [mcSerial] is the last serial handed out.  [mcRows] holds, for each module of the
-- last recording drive it was in, the rows it gave that drive's graph key and its
-- interface rows.
data ModuleCache = ModuleCache {
  mcEntries : OrdMap ModuleInterface,
  mcRows : OrdMap (List String, List String),
  mcSerial : Int,
}

emptyModuleCache : ModuleCache
emptyModuleCache =
  ModuleCache { mcEntries = omEmpty, mcRows = omEmpty, mcSerial = 0 }

moduleCacheRef : Ref ModuleCache
moduleCacheRef = Ref emptyModuleCache

-- Keeps the graph-key rows and interface rows of each module of a recording drive.
export
noteGraphRows : List (String, (List String, List String)) -> Unit
noteGraphRows rows =
  let cache = moduleCacheRef.value
  moduleCacheRef := { cache | mcRows = omFromPairs rows cache.mcRows }

-- The rows [mid] gave the last recording drive it was in: none for a module no
-- such drive has read.
export
graphRowsOf : String -> (List String, List String)
graphRowsOf mid = match omLookup mid moduleCacheRef.value.mcRows
  Some rows => rows
  None => ([], [])

-- A serial no earlier call returned: the serial of an interface about to be recorded,
-- or the identity of a module checked and not recorded, which no key recorded before
-- can name.
export
freshModuleSerial : Unit -> Int
freshModuleSerial _ =
  let cache = moduleCacheRef.value
  let next = cache.mcSerial + 1
  moduleCacheRef := { cache | mcSerial = next }
  next

-- What an importer's key carries for this module: the digest of what importers
-- observe of it when the drive gave it one, else its serial, in decimal.
export
moduleInterfaceIdentity : ModuleInterface -> String
moduleInterfaceIdentity mi =
  if mi.miContent == "" then intToString mi.miSerial else mi.miContent

export
moduleCacheHit : ModuleKey -> Option ModuleInterface
moduleCacheHit key = do
  mi <- omLookup key.mkModule moduleCacheRef.value.mcEntries
  if mi.miKeyText == moduleKeyText key then Some mi else None

-- Keeps [mi] as its module's interface, replacing the one recorded before.
export
recordModuleInterface : ModuleInterface -> Unit
recordModuleInterface mi =
  moduleCacheRef := withInterface moduleCacheRef.value mi

-- Drops the interfaces of every module outside [mids], so the cache is bounded by
-- the graph last analyzed rather than by every module id ever loaded.
export
retainModuleInterfaces : List String -> Unit
retainModuleInterfaces mids =
  let cache = moduleCacheRef.value
  moduleCacheRef := { cache |
    mcEntries = omRestrict mids cache.mcEntries,
    mcRows = omRestrict mids cache.mcRows,
  }

-- A server's next drive must miss any file its current load could not seed.
export
forgetModuleInterfaces : List String -> Unit
forgetModuleInterfaces [] = ()
forgetModuleInterfaces mids =
  let cache = moduleCacheRef.value
  moduleCacheRef := { cache |
    mcEntries = fold (acc mid => omDelete mid acc) cache.mcEntries mids,
  }

-- Adds interfaces read from elsewhere.  The serials handed out afterwards start
-- above theirs.
export
seedModuleInterfaces : List ModuleInterface -> Unit
seedModuleInterfaces mis =
  moduleCacheRef := fold withInterface moduleCacheRef.value mis

withInterface : ModuleCache -> ModuleInterface -> ModuleCache
withInterface cache mi = ModuleCache {
  mcEntries = omInsert mi.miKey.mkModule mi cache.mcEntries,
  mcRows = cache.mcRows,
  mcSerial = max cache.mcSerial mi.miSerial,
}

export
currentModuleInterfaces : Unit -> List ModuleInterface
currentModuleInterfaces _ = map snd (M.entries moduleCacheRef.value.mcEntries)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_goals") ((mem "EvCell" true) (mem "SiteCell" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "CrossRun" true) (mem "GraphRun" true) (mem "ModuleCtx" true) (mem "ModuleCells" true) (mem "LocalAbs" true) (mem "LocalAbsState" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlot" false) (mem "MethodPredicateSlot" false) (mem "CDeclaredPrefix" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "RecordInfo" false) (mem "PublishedInvocationView" true))))
(DUse false (UseGroup ("types" "tc_grant_state") ((mem "GrantState" true) (mem "MethodGrant" false) (mem "GrantBinder" false) (mem "GrantOcc" false) (mem "grantTopKey" false) (mem "methodGrantKey" false) (mem "setGrantIds" false))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "qualRows" false) (mem "qualPrepend" false) (mem "funSlotRows" false) (mem "funSlotTablePrepend" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ExportBinding" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TabKey" false) (mem "DataVis" false) (mem "Variant" false) (mem "EvTable" false) (mem "Ident" false) (mem "Decl" true) (mem "EvEntry" true) (mem "EvVal" true) (mem "EvId" true) (mem "IfaceMethod" true) (mem "declBinderNames" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false) (mem "mapAccum" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omDelete" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omRestrict" false) (mem "omFromNames" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "lenKey" false) (mem "listLen" false) (mem "isNonEmptyL" false) (mem "dedup" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "invocationViewOf" false) (mem "publishInvocationView" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "freezeScheme" false) (mem "thawScheme" false) (mem "zonkSlot" false) (mem "zonkMethodSlot" false) (mem "zonkRecord" false) (mem "mapSlots" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" false) (mem "PubScheme" true) (mem "TcDiag" false) (mem "emptyZonk" false) (mem "zonkScheme" false) (mem "zonkVecObl" false))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false) (mem "spInsert" false) (mem "spMap" false) (mem "spRows" false) (mem "spFloor" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" false) (mem "VecObl" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "EvIndex" false) (mem "evidenceLookup" false) (mem "ifaceWordOf" false) (mem "replaceEntryIn" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "BinderTypeTable" false) (mem "addBinderRow" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredRow" false) (mem "addStored" false) (mem "storedRowsOf" false))))
(DData Public "ModuleKey" () ((variant "ModuleKey" (ConNamed (field "mkModule" (TyCon "String")) (field "mkSource" (TyCon "String")) (field "mkImports" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "mkGraph" (TyCon "String"))))) ())
(DTypeSig true "moduleSourceKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "moduleSourceKey" ((PVar "mid") (PVar "path") (PVar "src")) (EApp (EVar "joinNl") (EListLit (EVar "mid") (EVar "path") (EVar "src"))))
(DTypeSig true "moduleKeyText" (TyFun (TyCon "ModuleKey") (TyCon "String")))
(DFunDef false "moduleKeyText" ((PVar "k")) (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "mkModule")) (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "mkSource")) (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "mkGraph"))) (EApp (EApp (EVar "map") (EVar "importPairText")) (EFieldAccess (EVar "k") "mkImports")))))
(DTypeSig false "importPairText" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "importPairText" ((PVar "imp")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "imp"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "snd") (EVar "imp"))))) (ELit (LString ""))))
(DData Public "FileKey" () ((variant "FileKey" (ConNamed (field "fkModule" (TyCon "String")) (field "fkSource" (TyCon "String")) (field "fkImports" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "fkPrelude" (TyApp (TyCon "List") (TyCon "String"))) (field "fkCompiler" (TyCon "String")) (field "fkFormat" (TyCon "Int"))))) ())
(DTypeSig true "fileKeyText" (TyFun (TyCon "FileKey") (TyCon "String")))
(DFunDef false "fileKeyText" ((PVar "k")) (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "fkModule")) (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "fkSource")) (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "fkCompiler")) (EApp (EVar "lenKey") (EApp (EVar "intToString") (EFieldAccess (EVar "k") "fkFormat"))) (EApp (EVar "lenKey") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "lenKey")) (EFieldAccess (EVar "k") "fkPrelude"))))) (EApp (EApp (EVar "map") (EVar "importPairText")) (EFieldAccess (EVar "k") "fkImports")))))
(DTypeAlias true "ModuleSource" () (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DTypeSig true "fileKeysFromDigests" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "FileKey"))))))))
(DFunDef false "fileKeysFromDigests" ((PVar "digest") (PVar "format") (PVar "prelude") (PVar "compiler") (PVar "modules")) (EBlock (DoLet false false (PVar "template") (ERecordCreate "FileKey" ((fa "fkModule" (ELit (LString ""))) (fa "fkSource" (ELit (LString ""))) (fa "fkImports" (EListLit)) (fa "fkPrelude" (EVar "prelude")) (fa "fkCompiler" (EVar "compiler")) (fa "fkFormat" (EVar "format"))))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EVar "mapAccum") (EApp (EApp (EVar "keyOne") (EVar "digest")) (EVar "template"))) (EVar "omEmpty")) (EVar "modules"))))))
(DTypeSig false "keyOne" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "FileKey") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "FileKey")))))))
(DFunDef false "keyOne" ((PVar "digest") (PVar "template") (PVar "seen") (PTuple (PVar "modId") (PVar "sourceDigest") (PVar "imports"))) (EBlock (DoLet false false (PVar "key") (ERecordUpdate (EVar "template") ((fa "fkModule" (EVar "modId")) (fa "fkSource" (EVar "sourceDigest")) (fa "fkImports" (EApp (EApp (EVar "importDigests") (EVar "seen")) (EVar "imports")))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "modId")) (EApp (EVar "digest") (EApp (EVar "fileKeyText") (EVar "key")))) (EVar "seen")) (EVar "key")))))
(DTypeSig false "importDigests" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "importDigests" ((PVar "seen") (PVar "imports")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "i") (EVar "d")))) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "seen"))))) (EVar "imports")))
(DData Public "FrozenExport" () ((variant "FrozenExport" (ConNamed (field "feScheme" (TyCon "PubScheme")) (field "feStandalone" (TyApp (TyCon "Option") (TyCon "PubScheme"))) (field "feExtern" (TyCon "Bool")) (field "feDictionary" (TyCon "Bool"))))) ())
(DData Public "ModuleInterface" () ((variant "ModuleInterface" (ConNamed (field "miKey" (TyCon "ModuleKey")) (field "miKeyText" (TyCon "String")) (field "miSerial" (TyCon "Int")) (field "miContent" (TyCon "String")) (field "miRow" (TyCon "ModDiags")) (field "miExports" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FrozenExport")))) (field "miPrivate" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FrozenExport")))) (field "miDispatchIdx" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "miDataCtors" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant")))))) (field "miCtorPop" (TyApp (TyCon "SpellingPop") (TyCon "PubScheme"))) (field "miRecordPop" (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))) (field "miFunSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "miFunSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "miDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix")))) (field "miDeclaredQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "CDeclaredPrefix")))) (field "miMethodSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "miMethodSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "miSchemeOblsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "miExistentials" (TyApp (TyCon "List") (TyCon "Int"))) (field "miPatternAuth" (TyApp (TyCon "List") (TyCon "Int"))) (field "miRefusedAliases" (TyApp (TyCon "List") (TyCon "String"))) (field "miAnyExistentials" (TyCon "Bool")) (field "miEvTable" (TyCon "EvTable")) (field "miBinders" (TyApp (TyCon "List") (TyCon "BinderRow"))) (field "miTopIds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) (field "miMethodGrants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "MethodGrant")))) (field "miSticky" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "miStoredReads" (TyApp (TyCon "List") (TyCon "StoredRow"))) (field "miInvocationView" (TyCon "PublishedInvocationView")) (field "miTrees" (TyApp (TyCon "Option") (TyCon "ModuleTrees")))))) ())
(DData Public "ModuleTrees" () ((variant "ModuleTrees" (ConNamed (field "mtMarked" (TyApp (TyCon "List") (TyCon "Decl"))) (field "mtEvidence" (TyCon "EvTable")) (field "mtEvFirst" (TyCon "Int")) (field "mtEvCount" (TyCon "Int")) (field "mtGrantOccs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "GrantOcc")))) (field "mtGrantOnly" (TyApp (TyCon "List") (TyCon "Int"))) (field "mtTopIds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) (field "mtLocalAbs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "LocalAbs"))))) (field "mtLocalIds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) (field "mtMethodGrants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodGrant"))))) (field "mtSourceless" (TyApp (TyCon "List") (TyCon "Int"))) (field "mtBounds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "mtValueBounds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "mtPromoted" (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (field "mtMain" (TyApp (TyCon "Option") (TyCon "PubScheme"))) (field "mtInitOrder" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DData Abstract "ModuleRows" () ((variant "ModuleRows" (ConNamed (field "mrDispatchIdx" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "mrDataCtors" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant")))))) (field "mrFunSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "mrFunSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "mrDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix")))) (field "mrDeclaredQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "CDeclaredPrefix")))) (field "mrMethodSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "mrMethodSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "mrSchemeOblsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "mrExistentials" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "mrPatternAuth" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "mrRefusedAliases" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mrAnyExistentials" (TyCon "Bool")) (field "mrEvTable" (TyCon "EvTable")) (field "mrBinders" (TyCon "BinderTypeTable")) (field "mrBinderLog" (TyApp (TyCon "List") (TyCon "Int"))) (field "mrTopIds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrMethodGrants" (TyApp (TyCon "OrdMap") (TyCon "MethodGrant"))) (field "mrSticky" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "mrEvCounter" (TyCon "Int")) (field "mrSourceless" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "mrBounds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "GrantBinder")))))) (field "mrValueBounds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))))) ())
(DTypeSig true "captureModuleRows" (TyFun (TyCon "GraphCtx") (TyCon "ModuleRows")))
(DFunDef false "captureModuleRows" ((PVar "g")) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "g") "crossRun")) (DoLet false false (PVar "r") (EFieldAccess (EVar "g") "graphRun")) (DoLet false false (PVar "logged") (EFieldAccess (EFieldAccess (EVar "r") "binderLog") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "binderLog")) (EListLit))) (DoExpr (ERecordCreate "ModuleRows" ((fa "mrDispatchIdx" (EFieldAccess (EFieldAccess (EVar "c") "universeMethodDispatchIdxByIdRef") "value")) (fa "mrDataCtors" (EFieldAccess (EFieldAccess (EVar "c") "universeDataCtors") "value")) (fa "mrFunSlots" (EApp (EVar "funSlotRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsRef") "value"))) (fa "mrFunSlotsQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsQualRef") "value"))) (fa "mrDeclared" (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredRef") "value")) (fa "mrDeclaredQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredQualRef") "value"))) (fa "mrMethodSlots" (EFieldAccess (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsRef") "value")) (fa "mrMethodSlotsQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsQualRef") "value"))) (fa "mrSchemeOblsQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleSchemeOblsQualRef") "value"))) (fa "mrExistentials" (EFieldAccess (EFieldAccess (EVar "r") "ctorExistentialsRef") "value")) (fa "mrPatternAuth" (EFieldAccess (EFieldAccess (EVar "r") "patternAuthIdsRef") "value")) (fa "mrRefusedAliases" (EFieldAccess (EFieldAccess (EVar "r") "refusedAliasesRef") "value")) (fa "mrAnyExistentials" (EFieldAccess (EFieldAccess (EVar "r") "anyExistentialsRef") "value")) (fa "mrEvTable" (EFieldAccess (EFieldAccess (EVar "r") "evTable") "value")) (fa "mrBinders" (EFieldAccess (EFieldAccess (EVar "r") "binderRows") "value")) (fa "mrBinderLog" (EVar "logged")) (fa "mrTopIds" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsTopIds") "value")) (fa "mrMethodGrants" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsMethods") "value")) (fa "mrSticky" (EFieldAccess (EFieldAccess (EVar "g") "typeErrorsStickyDiags") "value")) (fa "mrEvCounter" (EFieldAccess (EFieldAccess (EVar "r") "evCounter") "value")) (fa "mrSourceless" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsSourceless") "value")) (fa "mrBounds" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsBounds") "value")) (fa "mrValueBounds" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsValueBounds") "value")))))))
(DTypeSig false "newPrefix" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "newPrefix" ((PVar "after") (PVar "before")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "after")) (EApp (EVar "listLen") (EVar "before")))) (EVar "after")))
(DTypeSig false "zonkObls" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "zonkObls" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "mapAccum") (EVar "zonkVecObl")) (EVar "emptyZonk")) (EApp (EVar "snd") (EVar "row"))))))) (EVar "rows")))
(DTypeSig false "freezeExport" (TyFun (TyCon "ExportBinding") (TyCon "FrozenExport")))
(DFunDef false "freezeExport" ((PVar "xb")) (EBlock (DoLet false false (PTuple (PVar "z") (PVar "s")) (EApp (EApp (EVar "zonkScheme") (EVar "emptyZonk")) (EFieldAccess (EVar "xb") "xbScheme"))) (DoExpr (ERecordCreate "FrozenExport" ((fa "feScheme" (ERecordCreate "PubScheme" ((fa "psScheme" (EVar "s")) (fa "psContext" (EListLit))))) (fa "feStandalone" (EApp (EApp (EVar "map") (ELam ((PVar "alt")) (ERecordCreate "PubScheme" ((fa "psScheme" (EApp (EVar "snd") (EApp (EApp (EVar "zonkScheme") (EVar "z")) (EVar "alt")))) (fa "psContext" (EListLit)))))) (EFieldAccess (EVar "xb") "xbStandalone"))) (fa "feExtern" (EFieldAccess (EVar "xb") "xbExtern")) (fa "feDictionary" (EFieldAccess (EVar "xb") "xbDictionary")))))))
(DTypeSig false "thawExport" (TyFun (TyCon "FrozenExport") (TyCon "ExportBinding")))
(DFunDef false "thawExport" ((PVar "fe")) (EBlock (DoLet false false (PTuple (PVar "z") (PVar "s")) (EApp (EApp (EVar "zonkScheme") (EVar "emptyZonk")) (EFieldAccess (EFieldAccess (EVar "fe") "feScheme") "psScheme"))) (DoExpr (ERecordCreate "ExportBinding" ((fa "xbScheme" (EVar "s")) (fa "xbStandalone" (EApp (EApp (EVar "map") (ELam ((PVar "alt")) (EApp (EVar "snd") (EApp (EApp (EVar "zonkScheme") (EVar "z")) (EFieldAccess (EVar "alt") "psScheme"))))) (EFieldAccess (EVar "fe") "feStandalone"))) (fa "xbExtern" (EFieldAccess (EVar "fe") "feExtern")) (fa "xbDictionary" (EFieldAccess (EVar "fe") "feDictionary")))))))
(DTypeSig true "freezeModuleInterface" (TyFun (TyCon "ModuleKey") (TyFun (TyCon "Int") (TyFun (TyCon "ModDiags") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyCon "ModuleRows") (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "ModuleTrees")) (TyFun (TyCon "Bool") (TyCon "ModuleInterface")))))))))))
(DFunDef false "freezeModuleInterface" ((PVar "key") (PVar "serial") (PVar "row") (PVar "exports") (PVar "private") (PVar "before") (PVar "mctx") (PVar "trees") (PVar "served")) (EBlock (DoLet false false (PVar "after") (EApp (EVar "captureModuleRows") (EFieldAccess (EVar "mctx") "mcGraph"))) (DoLet false false (PTuple (PVar "ctorPop") (PVar "recordPop")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownPopsRef") "value")) (DoLet false false (PVar "existentials") (EApp (EVar "M.keys") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrExistentials")) (EFieldAccess (EVar "before") "mrExistentials")))) (DoExpr (ERecordCreate "ModuleInterface" ((fa "miKey" (EVar "key")) (fa "miKeyText" (EApp (EVar "moduleKeyText") (EVar "key"))) (fa "miSerial" (EVar "serial")) (fa "miContent" (ELit (LString ""))) (fa "miRow" (EVar "row")) (fa "miExports" (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "freezeExport") (EApp (EVar "snd") (EVar "b")))))) (EVar "exports"))) (fa "miPrivate" (EIf (EVar "served") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "freezeExport") (EApp (EVar "snd") (EVar "b")))))) (EVar "private")) (EListLit))) (fa "miDispatchIdx" (EApp (EApp (EVar "drop") (EApp (EVar "listLen") (EFieldAccess (EVar "before") "mrDispatchIdx"))) (EFieldAccess (EVar "after") "mrDispatchIdx"))) (fa "miDataCtors" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrDataCtors")) (EFieldAccess (EVar "before") "mrDataCtors"))) (fa "miCtorPop" (EApp (EApp (EVar "spMap") (EVar "freezeScheme")) (EVar "ctorPop"))) (fa "miRecordPop" (EApp (EApp (EVar "spMap") (EVar "zonkRecord")) (EVar "recordPop"))) (fa "miFunSlots" (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrFunSlots")) (EFieldAccess (EVar "before") "mrFunSlots")))) (fa "miFunSlotsQual" (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrFunSlotsQual")) (EFieldAccess (EVar "before") "mrFunSlotsQual")))) (fa "miDeclared" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrDeclared")) (EFieldAccess (EVar "before") "mrDeclared"))) (fa "miDeclaredQual" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrDeclaredQual")) (EFieldAccess (EVar "before") "mrDeclaredQual"))) (fa "miMethodSlots" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrMethodSlots")) (EFieldAccess (EVar "before") "mrMethodSlots")))) (fa "miMethodSlotsQual" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrMethodSlotsQual")) (EFieldAccess (EVar "before") "mrMethodSlotsQual")))) (fa "miSchemeOblsQual" (EApp (EVar "zonkObls") (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrSchemeOblsQual")) (EFieldAccess (EVar "before") "mrSchemeOblsQual")))) (fa "miExistentials" (EVar "existentials")) (fa "miPatternAuth" (EApp (EVar "M.keys") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrPatternAuth")) (EFieldAccess (EVar "before") "mrPatternAuth")))) (fa "miRefusedAliases" (EApp (EVar "M.keys") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrRefusedAliases")) (EFieldAccess (EVar "before") "mrRefusedAliases")))) (fa "miAnyExistentials" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "existentials")) (EBinOp "&&" (EFieldAccess (EVar "after") "mrAnyExistentials") (EApp (EVar "not") (EFieldAccess (EVar "before") "mrAnyExistentials"))))) (fa "miEvTable" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrEvTable")) (EFieldAccess (EVar "before") "mrEvTable"))) (fa "miBinders" (EApp (EApp (EVar "addedBinders") (EFieldAccess (EVar "before") "mrBinders")) (EVar "after"))) (fa "miTopIds" (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrTopIds")) (EFieldAccess (EVar "before") "mrTopIds")))) (fa "miMethodGrants" (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrMethodGrants")) (EFieldAccess (EVar "before") "mrMethodGrants")))) (fa "miSticky" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrSticky")) (EFieldAccess (EVar "before") "mrSticky"))) (fa "miStoredReads" (EApp (EApp (EVar "storedRowsOf") (EFieldAccess (EVar "key") "mkModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "storedReadsRef") "value"))) (fa "miInvocationView" (EIf (EVar "served") (EApp (EVar "publishInvocationView") (EApp (EVar "invocationViewOf") (EVar "mctx"))) (EApp (EApp (EApp (EVar "PublishedInvocationView") (EListLit)) (EListLit)) (EListLit)))) (fa "miTrees" (EVar "trees")))))))
(DTypeSig false "addedBinders" (TyFun (TyCon "BinderTypeTable") (TyFun (TyCon "ModuleRows") (TyApp (TyCon "List") (TyCon "BinderRow")))))
(DFunDef false "addedBinders" ((PVar "held") (PVar "after")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EApp (EApp (EVar "addedBinder") (EVar "held")) (EFieldAccess (EVar "after") "mrBinders")) (EVar "i")) (EVar "acc")))) (EVar "M.empty")) (EFieldAccess (EVar "after") "mrBinderLog")))))
(DTypeSig false "addedBinder" (TyFun (TyCon "BinderTypeTable") (TyFun (TyCon "BinderTypeTable") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "BinderRow")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "BinderRow")))))))
(DFunDef false "addedBinder" ((PVar "held") (PVar "table") (PVar "i") (PVar "acc")) (EIf (EApp (EApp (EVar "M.has") (EVar "i")) (EVar "held")) (EVar "acc") (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EVar "table")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (EVar "row")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))))
(DTypeSig true "freezeModuleTrees" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyCon "ModuleRows") (TyFun (TyCon "ModuleCtx") (TyCon "ModuleTrees")))))))
(DFunDef false "freezeModuleTrees" ((PVar "mid") (PVar "marked") (PVar "published") (PVar "before") (PVar "mctx")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "gs") (EFieldAccess (EVar "r") "grants")) (DoLet false false (PVar "locals") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "localAbs") "lasMinted") "value")) (DoExpr (ERecordCreate "ModuleTrees" ((fa "mtMarked" (EVar "marked")) (fa "mtEvidence" (EApp (EApp (EVar "cellEntriesFrom") (EVar "r")) (EFieldAccess (EVar "before") "mrEvCounter"))) (fa "mtEvFirst" (EFieldAccess (EVar "before") "mrEvCounter")) (fa "mtEvCount" (EBinOp "-" (EFieldAccess (EFieldAccess (EVar "r") "evCounter") "value") (EFieldAccess (EVar "before") "mrEvCounter"))) (fa "mtGrantOccs" (EApp (EApp (EApp (EVar "M.entriesFrom") (EApp (EVar "Some") (EFieldAccess (EVar "before") "mrEvCounter"))) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "gs") "gsOccs") "value"))) (fa "mtGrantOnly" (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "M.entriesFrom") (EApp (EVar "Some") (EFieldAccess (EVar "before") "mrEvCounter"))) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "gs") "gsGrantOnly") "value")))) (fa "mtTopIds" (EApp (EApp (EVar "idsUnder") (EApp (EApp (EVar "map") (EApp (EVar "grantTopKey") (EVar "mid"))) (EApp (EVar "topBinderNames") (EVar "marked")))) (EFieldAccess (EFieldAccess (EVar "gs") "gsTopIds") "value"))) (fa "mtLocalAbs" (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "map") (EVar "zonkLocalAbs")) (EApp (EVar "snd") (EVar "row")))))) (EApp (EVar "M.entries") (EApp (EApp (EVar "omRestrict") (EVar "locals")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "localAbs") "lasBinders") "value"))))) (fa "mtLocalIds" (EApp (EApp (EVar "idsUnder") (EVar "locals")) (EFieldAccess (EFieldAccess (EVar "gs") "gsLocalIds") "value"))) (fa "mtMethodGrants" (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EFieldAccess (EVar "gs") "gsMethods") "value"))))) (EApp (EVar "methodGrantKeys") (EVar "marked")))) (fa "mtSourceless" (EApp (EVar "M.keys") (EApp (EApp (EVar "M.difference") (EFieldAccess (EFieldAccess (EVar "gs") "gsSourceless") "value")) (EFieldAccess (EVar "before") "mrSourceless")))) (fa "mtBounds" (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EFieldAccess (EFieldAccess (EVar "gs") "gsBounds") "value")) (EFieldAccess (EVar "before") "mrBounds")))) (fa "mtValueBounds" (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EFieldAccess (EFieldAccess (EVar "gs") "gsValueBounds") "value")) (EFieldAccess (EVar "before") "mrValueBounds")))) (fa "mtPromoted" (ETuple (EVar "mid") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value"))) (fa "mtMain" (EApp (EApp (EVar "lookupAssoc") (ELit (LString "main"))) (EVar "published"))) (fa "mtInitOrder" (EApp (EApp (EVar "map") (ELam ((PVar "order")) (ETuple (EVar "mid") (EVar "order")))) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "initOrdersRef") "value")))))))))
(DTypeSig true "applyModuleTrees" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ModuleTrees") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "applyModuleTrees" ((PVar "g") (PVar "t")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "g") "graphRun")) (DoLet false false (PVar "gs") (EFieldAccess (EVar "r") "grants")) (DoLet false false (PVar "las") (EFieldAccess (EVar "r") "localAbs")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "evTable")) (EBinOp "++" (EFieldAccess (EVar "t") "mtEvidence") (EFieldAccess (EFieldAccess (EVar "r") "evTable") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsOccs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "occ"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (EVar "occ")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "gs") "gsOccs") "value")) (EFieldAccess (EVar "t") "mtGrantOccs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsGrantOnly")) (EApp (EApp (EVar "insertIds") (EFieldAccess (EVar "t") "mtGrantOnly")) (EFieldAccess (EFieldAccess (EVar "gs") "gsGrantOnly") "value")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "setGrantIds") (EFieldAccess (EVar "gs") "gsTopIds"))) (EFieldAccess (EVar "t") "mtTopIds"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "forgetLocalRows") (EVar "las")) (EVar "gs")) (EApp (EVar "fst") (EVar "row"))))) (EFieldAccess (EVar "t") "mtLocalIds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "las") "lasBinders")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "map") (EVar "zonkLocalAbs")) (EApp (EVar "snd") (EVar "row")))))) (EFieldAccess (EVar "t") "mtLocalAbs"))) (EFieldAccess (EFieldAccess (EVar "las") "lasBinders") "value")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "setGrantIds") (EFieldAccess (EVar "gs") "gsLocalIds"))) (EFieldAccess (EVar "t") "mtLocalIds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsMethods")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EApp (EVar "snd") (EVar "row")) (arm (PCon "Some" (PVar "mg")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "row"))) (EVar "mg")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EVar "omDelete") (EApp (EVar "fst") (EVar "row"))) (EVar "acc")))))) (EFieldAccess (EFieldAccess (EVar "gs") "gsMethods") "value")) (EFieldAccess (EVar "t") "mtMethodGrants")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsSourceless")) (EApp (EApp (EVar "insertIds") (EFieldAccess (EVar "t") "mtSourceless")) (EFieldAccess (EFieldAccess (EVar "gs") "gsSourceless") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsBounds")) (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "t") "mtBounds")) (EFieldAccess (EFieldAccess (EVar "gs") "gsBounds") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsValueBounds")) (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "t") "mtValueBounds")) (EFieldAccess (EFieldAccess (EVar "gs") "gsValueBounds") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "promotionHarvestRef")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EFieldAccess (EVar "t") "mtPromoted"))) (EApp (EVar "snd") (EFieldAccess (EVar "t") "mtPromoted"))) (EFieldAccess (EFieldAccess (EVar "g") "promotionHarvestRef") "value")))) (DoExpr (EMatch (EFieldAccess (EVar "t") "mtMain") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "mainSchemeRef")) (EApp (EVar "Some") (EApp (EVar "thawScheme") (EVar "p"))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EFieldAccess (EVar "t") "mtInitOrder") (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "g") "crossRun") "initOrdersRef")) (EBinOp "::" (EVar "row") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "g") "crossRun") "initOrdersRef") "value")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EFieldAccess (EVar "t") "mtMarked"))))
(DTypeSig false "zonkLocalAbs" (TyFun (TyCon "LocalAbs") (TyCon "LocalAbs")))
(DFunDef false "zonkLocalAbs" ((PVar "la")) (ERecordUpdate (EVar "la") ((fa "laSlots" (EApp (EApp (EVar "map") (EVar "zonkSlot")) (EFieldAccess (EVar "la") "laSlots"))))))
(DTypeSig true "forgetLocalRows" (TyFun (TyCon "LocalAbsState") (TyFun (TyCon "GrantState") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "forgetLocalRows" ((PVar "las") (PVar "gs") (PVar "name")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "las") "lasBinders")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "las") "lasBinders") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "las") "lasRecOccs")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "las") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsLocalIds")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "gs") "gsLocalIds") "value"))))))
(DTypeSig false "methodGrantKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodGrantKeys" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "declMethodGrantKeys")) (EVar "prog")))
(DTypeSig false "declMethodGrantKeys" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declMethodGrantKeys" ((PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) true)) (EApp (EApp (EVar "map") (ELam ((PCon "IfaceMethod" (PVar "m") PWild PWild PWild)) (EApp (EApp (EVar "methodGrantKey") (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "m")))) (EVar "methods")))
(DFunDef false "declMethodGrantKeys" (PWild) (EListLit))
(DTypeSig false "idsUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "idsUnder" ((PVar "keys") (PVar "table")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "table")))))) (EVar "keys")))
(DTypeSig false "topBinderNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topBinderNames" ((PVar "prog")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "declBinderNames")) (EVar "prog"))))
(DTypeSig true "cellEntriesFrom" (TyFun (TyCon "GraphRun") (TyFun (TyCon "Int") (TyCon "EvTable"))))
(DFunDef false "cellEntriesFrom" ((PVar "r") (PVar "lo")) (EBlock (DoLet false false (PVar "from") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "lo") (EFieldAccess (EVar "r") "evBase")))) (DoLet false false (PVar "cells") (EFieldAccess (EFieldAccess (EVar "r") "evCells") "value")) (DoLet false false (PVar "sites") (EFieldAccess (EFieldAccess (EVar "r") "siteCells") "value")) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "methodCellEntriesFrom") (EVar "cells")) (EVar "from")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "cells")) (ELit (LInt 1)))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "siteCellEntriesFrom") (EVar "sites")) (EVar "from")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "sites")) (ELit (LInt 1)))) (EListLit))))))
(DTypeSig false "methodCellEntriesFrom" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "EvCell"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "EvTable") (TyCon "EvTable"))))))
(DFunDef false "methodCellEntriesFrom" ((PVar "arr") (PVar "lo") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "acc"))) (arm (PCon "Some" (PVar "c")) () (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "method cell published before its selected scheme supplied an arity"))) (EFieldAccess (EFieldAccess (EVar "c") "ecArity") "value"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "EvEntry") (EFieldAccess (EVar "c") "ecId")) (EApp (EApp (EApp (EApp (EApp (EVar "EvMethod") (EFieldAccess (EFieldAccess (EVar "c") "ecIface") "value")) (EVar "arity")) (EFieldAccess (EFieldAccess (EVar "c") "ecTag") "value")) (EFieldAccess (EFieldAccess (EVar "c") "ecImpl") "value")) (EFieldAccess (EFieldAccess (EVar "c") "ecMeth") "value"))) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "siteCellEntriesFrom" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyTuple (TyCon "EvId") (TyCon "SiteCell")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "EvTable") (TyCon "EvTable"))))))
(DFunDef false "siteCellEntriesFrom" ((PVar "arr") (PVar "lo") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "acc"))) (arm (PCon "Some" (PTuple (PVar "ev") (PVar "c"))) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "EvEntry") (EVar "ev")) (EApp (EVar "siteCellValue") (EVar "c"))) (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "siteCellValue" (TyFun (TyCon "SiteCell") (TyCon "EvVal")))
(DFunDef false "siteCellValue" ((PCon "OpSite" (PVar "r") PWild)) (EApp (EVar "EvOne") (EFieldAccess (EVar "r") "value")))
(DFunDef false "siteCellValue" ((PCon "LitSite" (PVar "f") (PVar "r"))) (EApp (EApp (EVar "EvLit") (EFieldAccess (EVar "f") "value")) (EFieldAccess (EVar "r") "value")))
(DFunDef false "siteCellValue" ((PCon "HeadSite" (PVar "h"))) (EApp (EVar "EvHead") (EFieldAccess (EVar "h") "value")))
(DTypeSig true "setServedArity" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvId") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "setServedArity" ((PVar "idx") (PVar "ev") (PVar "arity")) (EMatch (EApp (EApp (EApp (EVar "evidenceLookup") (EApp (EVar "Some") (EVar "idx"))) (ELit (LString "served method occurrence"))) (EVar "ev")) (arm (PCon "Ok" (PCon "EvMethod" (PVar "iface") PWild (PVar "tag") (PVar "impls") (PVar "meths"))) () (EApp (EApp (EVar "replaceEntryIn") (EVar "idx")) (EApp (EApp (EVar "EvEntry") (EVar "ev")) (EApp (EApp (EApp (EApp (EApp (EVar "EvMethod") (EVar "iface")) (EVar "arity")) (EVar "tag")) (EVar "impls")) (EVar "meths"))))) (arm (PCon "Ok" PWild) () (EApp (EVar "panic") (ELit (LString "evidence table: a method occurrence answered by another kind of entry")))) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "panic") (EVar "message")))))
(DTypeSig true "servedEntriesFrom" (TyFun (TyCon "EvIndex") (TyFun (TyCon "Int") (TyFun (TyCon "EvTable") (TyCon "EvTable")))))
(DFunDef false "servedEntriesFrom" ((PVar "idx") (PVar "base") (PVar "rows")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "servedEntryIn") (EVar "idx")) (EVar "base"))) (EVar "rows")))
(DTypeSig false "servedEntryIn" (TyFun (TyCon "EvIndex") (TyFun (TyCon "Int") (TyFun (TyCon "EvEntry") (TyCon "EvEntry")))))
(DFunDef false "servedEntryIn" ((PVar "idx") (PVar "base") (PAs "e" (PCon "EvEntry" (PVar "ev") (PCon "EvMethod" PWild PWild PWild PWild PWild)))) (EBlock (DoLet false false (PCon "EvId" PWild (PVar "i")) (EVar "ev")) (DoExpr (EIf (EBinOp "<" (EVar "i") (EVar "base")) (EMatch (EApp (EApp (EApp (EVar "evidenceLookup") (EApp (EVar "Some") (EVar "idx"))) (ELit (LString "served method occurrence"))) (EVar "ev")) (arm (PCon "Ok" (PVar "v")) () (EApp (EApp (EVar "EvEntry") (EVar "ev")) (EVar "v"))) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "panic") (EVar "message")))) (EVar "e")))))
(DFunDef false "servedEntryIn" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "mergePop" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "SpellingPop") (TyVar "a")))))
(DFunDef false "mergePop" ((PVar "own") (PVar "pop")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "spRows") (EVar "own"))) (DoLet false false (PVar "withRows") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "row")) (EApp (EApp (EApp (EVar "insertRow") (EApp (EVar "fst") (EVar "e"))) (EVar "row")) (EVar "acc2")))) (EVar "acc")) (EApp (EVar "snd") (EVar "e"))))) (EVar "pop")) (EApp (EVar "M.entries") (EVar "rows")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "e")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "rows")) (EVar "acc") (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EVar "None")) (EApp (EVar "fst") (EVar "e"))) (ELit (LString ""))) (EApp (EVar "snd") (EVar "e"))) (EVar "acc"))))) (EVar "withRows")) (EApp (EVar "M.entries") (EApp (EVar "spFloor") (EVar "own")))))))
(DTypeSig false "insertRow" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")) (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "SpellingPop") (TyVar "a"))))))
(DFunDef false "insertRow" ((PVar "spelling") (PTuple (PVar "ident") (PVar "owner") (PVar "payload")) (PVar "pop")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EVar "Some") (EVar "ident"))) (EVar "spelling")) (EVar "owner")) (EVar "payload")) (EVar "pop")))
(DTypeSig false "insertIds" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "insertIds" ((PVar "ids") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (ELit LUnit)) (EVar "acc")))) (EVar "m")) (EVar "ids")))
(DTypeSig true "applyModuleInterface" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ModuleInterface") (TyTuple (TyCon "ModDiags") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))))
(DFunDef false "applyModuleInterface" ((PVar "g") (PVar "mi")) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "g") "crossRun")) (DoLet false false (PVar "r") (EFieldAccess (EVar "g") "graphRun")) (DoLet false false (PVar "gs") (EFieldAccess (EVar "r") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "universeMethodDispatchIdxByIdRef")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "c") "universeMethodDispatchIdxByIdRef") "value") (EFieldAccess (EVar "mi") "miDispatchIdx")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "universeDataCtors")) (EBinOp "++" (EFieldAccess (EVar "mi") "miDataCtors") (EFieldAccess (EFieldAccess (EVar "c") "universeDataCtors") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "universeCtorPop")) (EApp (EApp (EVar "mergePop") (EApp (EApp (EVar "spMap") (EVar "thawScheme")) (EFieldAccess (EVar "mi") "miCtorPop"))) (EFieldAccess (EFieldAccess (EVar "c") "universeCtorPop") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "universeRecordPop")) (EApp (EApp (EVar "mergePop") (EApp (EApp (EVar "spMap") (EVar "zonkRecord")) (EFieldAccess (EVar "mi") "miRecordPop"))) (EFieldAccess (EFieldAccess (EVar "c") "universeRecordPop") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsRef")) (EApp (EApp (EVar "funSlotTablePrepend") (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EFieldAccess (EVar "mi") "miFunSlots"))) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EFieldAccess (EVar "mi") "miFunSlotsQual"))) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredRef")) (EBinOp "++" (EFieldAccess (EVar "mi") "miDeclared") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredQualRef")) (EApp (EApp (EVar "qualPrepend") (EFieldAccess (EVar "mi") "miDeclaredQual")) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsRef")) (EBinOp "++" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EVar "mi") "miMethodSlots")) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EVar "mi") "miMethodSlotsQual"))) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleSchemeOblsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EVar "zonkObls") (EFieldAccess (EVar "mi") "miSchemeOblsQual"))) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleSchemeOblsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "storedReadsRef")) (EApp (EApp (EVar "addStored") (EFieldAccess (EVar "mi") "miStoredReads")) (EFieldAccess (EFieldAccess (EVar "c") "storedReadsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "ctorExistentialsRef")) (EApp (EApp (EVar "insertIds") (EFieldAccess (EVar "mi") "miExistentials")) (EFieldAccess (EFieldAccess (EVar "r") "ctorExistentialsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "patternAuthIdsRef")) (EApp (EApp (EVar "insertIds") (EFieldAccess (EVar "mi") "miPatternAuth")) (EFieldAccess (EFieldAccess (EVar "r") "patternAuthIdsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "refusedAliasesRef")) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "mi") "miRefusedAliases")) (EFieldAccess (EFieldAccess (EVar "r") "refusedAliasesRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "anyExistentialsRef")) (EBinOp "||" (EFieldAccess (EFieldAccess (EVar "r") "anyExistentialsRef") "value") (EFieldAccess (EVar "mi") "miAnyExistentials")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "evTable")) (EBinOp "++" (EFieldAccess (EVar "mi") "miEvTable") (EFieldAccess (EFieldAccess (EVar "r") "evTable") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "binderRows")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EVar "addBinderRow") (EVar "row")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "r") "binderRows") "value")) (EFieldAccess (EVar "mi") "miBinders")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsTopIds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "gs") "gsTopIds") "value")) (EFieldAccess (EVar "mi") "miTopIds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsMethods")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "gs") "gsMethods") "value")) (EFieldAccess (EVar "mi") "miMethodGrants")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "typeErrorsSticky")) (EBinOp "||" (EFieldAccess (EFieldAccess (EVar "g") "typeErrorsSticky") "value") (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "mi") "miSticky"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "typeErrorsStickyDiags")) (EBinOp "++" (EFieldAccess (EVar "mi") "miSticky") (EFieldAccess (EFieldAccess (EVar "g") "typeErrorsStickyDiags") "value")))) (DoExpr (ETuple (EFieldAccess (EVar "mi") "miRow") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "thawExport") (EApp (EVar "snd") (EVar "b")))))) (EFieldAccess (EVar "mi") "miExports"))))))
(DTypeSig true "privateBindingsOf" (TyFun (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))
(DFunDef false "privateBindingsOf" ((PVar "mi")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "thawExport") (EApp (EVar "snd") (EVar "b")))))) (EFieldAccess (EVar "mi") "miPrivate")))
(DData Private "ModuleCache" () ((variant "ModuleCache" (ConNamed (field "mcEntries" (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface"))) (field "mcRows" (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) (field "mcSerial" (TyCon "Int"))))) ())
(DTypeSig false "emptyModuleCache" (TyCon "ModuleCache"))
(DFunDef false "emptyModuleCache" () (ERecordCreate "ModuleCache" ((fa "mcEntries" (EVar "omEmpty")) (fa "mcRows" (EVar "omEmpty")) (fa "mcSerial" (ELit (LInt 0))))))
(DTypeSig false "moduleCacheRef" (TyApp (TyCon "Ref") (TyCon "ModuleCache")))
(DFunDef false "moduleCacheRef" () (EApp (EVar "Ref") (EVar "emptyModuleCache")))
(DTypeSig true "noteGraphRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "Unit")))
(DFunDef false "noteGraphRows" ((PVar "rows")) (EBlock (DoLet false false (PVar "cache") (EFieldAccess (EVar "moduleCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (ERecordUpdate (EVar "cache") ((fa "mcRows" (EApp (EApp (EVar "omFromPairs") (EVar "rows")) (EFieldAccess (EVar "cache") "mcRows")))))))))
(DTypeSig true "graphRowsOf" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "graphRowsOf" ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "moduleCacheRef") "value") "mcRows")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (ETuple (EListLit) (EListLit)))))
(DTypeSig true "freshModuleSerial" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "freshModuleSerial" (PWild) (EBlock (DoLet false false (PVar "cache") (EFieldAccess (EVar "moduleCacheRef") "value")) (DoLet false false (PVar "next") (EBinOp "+" (EFieldAccess (EVar "cache") "mcSerial") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (ERecordUpdate (EVar "cache") ((fa "mcSerial" (EVar "next")))))) (DoExpr (EVar "next"))))
(DTypeSig true "moduleInterfaceIdentity" (TyFun (TyCon "ModuleInterface") (TyCon "String")))
(DFunDef false "moduleInterfaceIdentity" ((PVar "mi")) (EIf (EBinOp "==" (EFieldAccess (EVar "mi") "miContent") (ELit (LString ""))) (EApp (EVar "intToString") (EFieldAccess (EVar "mi") "miSerial")) (EFieldAccess (EVar "mi") "miContent")))
(DTypeSig true "moduleCacheHit" (TyFun (TyCon "ModuleKey") (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))
(DFunDef false "moduleCacheHit" ((PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "key") "mkModule")) (EFieldAccess (EFieldAccess (EVar "moduleCacheRef") "value") "mcEntries"))) (ELam ((PVar "mi")) (EIf (EBinOp "==" (EFieldAccess (EVar "mi") "miKeyText") (EApp (EVar "moduleKeyText") (EVar "key"))) (EApp (EVar "Some") (EVar "mi")) (EVar "None")))))
(DTypeSig true "recordModuleInterface" (TyFun (TyCon "ModuleInterface") (TyCon "Unit")))
(DFunDef false "recordModuleInterface" ((PVar "mi")) (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (EApp (EApp (EVar "withInterface") (EFieldAccess (EVar "moduleCacheRef") "value")) (EVar "mi"))))
(DTypeSig true "retainModuleInterfaces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "retainModuleInterfaces" ((PVar "mids")) (EBlock (DoLet false false (PVar "cache") (EFieldAccess (EVar "moduleCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (ERecordUpdate (EVar "cache") ((fa "mcEntries" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "cache") "mcEntries"))) (fa "mcRows" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "cache") "mcRows")))))))))
(DTypeSig true "forgetModuleInterfaces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "forgetModuleInterfaces" ((PList)) (ELit LUnit))
(DFunDef false "forgetModuleInterfaces" ((PVar "mids")) (EBlock (DoLet false false (PVar "cache") (EFieldAccess (EVar "moduleCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (ERecordUpdate (EVar "cache") ((fa "mcEntries" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "mid")) (EApp (EApp (EVar "omDelete") (EVar "mid")) (EVar "acc")))) (EFieldAccess (EVar "cache") "mcEntries")) (EVar "mids")))))))))
(DTypeSig true "seedModuleInterfaces" (TyFun (TyApp (TyCon "List") (TyCon "ModuleInterface")) (TyCon "Unit")))
(DFunDef false "seedModuleInterfaces" ((PVar "mis")) (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (EApp (EApp (EApp (EVar "fold") (EVar "withInterface")) (EFieldAccess (EVar "moduleCacheRef") "value")) (EVar "mis"))))
(DTypeSig false "withInterface" (TyFun (TyCon "ModuleCache") (TyFun (TyCon "ModuleInterface") (TyCon "ModuleCache"))))
(DFunDef false "withInterface" ((PVar "cache") (PVar "mi")) (ERecordCreate "ModuleCache" ((fa "mcEntries" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "mi")) (EFieldAccess (EVar "cache") "mcEntries"))) (fa "mcRows" (EFieldAccess (EVar "cache") "mcRows")) (fa "mcSerial" (EApp (EApp (EVar "max") (EFieldAccess (EVar "cache") "mcSerial")) (EFieldAccess (EVar "mi") "miSerial"))))))
(DTypeSig true "currentModuleInterfaces" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "ModuleInterface"))))
(DFunDef false "currentModuleInterfaces" (PWild) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "moduleCacheRef") "value") "mcEntries"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_goals") ((mem "EvCell" true) (mem "SiteCell" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "CrossRun" true) (mem "GraphRun" true) (mem "ModuleCtx" true) (mem "ModuleCells" true) (mem "LocalAbs" true) (mem "LocalAbsState" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlot" false) (mem "MethodPredicateSlot" false) (mem "CDeclaredPrefix" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "RecordInfo" false) (mem "PublishedInvocationView" true))))
(DUse false (UseGroup ("types" "tc_grant_state") ((mem "GrantState" true) (mem "MethodGrant" false) (mem "GrantBinder" false) (mem "GrantOcc" false) (mem "grantTopKey" false) (mem "methodGrantKey" false) (mem "setGrantIds" false))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "qualRows" false) (mem "qualPrepend" false) (mem "funSlotRows" false) (mem "funSlotTablePrepend" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ExportBinding" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TabKey" false) (mem "DataVis" false) (mem "Variant" false) (mem "EvTable" false) (mem "Ident" false) (mem "Decl" true) (mem "EvEntry" true) (mem "EvVal" true) (mem "EvId" true) (mem "IfaceMethod" true) (mem "declBinderNames" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false) (mem "mapAccum" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omDelete" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omRestrict" false) (mem "omFromNames" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "lenKey" false) (mem "listLen" false) (mem "isNonEmptyL" false) (mem "dedup" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "invocationViewOf" false) (mem "publishInvocationView" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "freezeScheme" false) (mem "thawScheme" false) (mem "zonkSlot" false) (mem "zonkMethodSlot" false) (mem "zonkRecord" false) (mem "mapSlots" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" false) (mem "PubScheme" true) (mem "TcDiag" false) (mem "emptyZonk" false) (mem "zonkScheme" false) (mem "zonkVecObl" false))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false) (mem "spInsert" false) (mem "spMap" false) (mem "spRows" false) (mem "spFloor" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" false) (mem "VecObl" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "EvIndex" false) (mem "evidenceLookup" false) (mem "ifaceWordOf" false) (mem "replaceEntryIn" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "BinderTypeTable" false) (mem "addBinderRow" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredRow" false) (mem "addStored" false) (mem "storedRowsOf" false))))
(DData Public "ModuleKey" () ((variant "ModuleKey" (ConNamed (field "mkModule" (TyCon "String")) (field "mkSource" (TyCon "String")) (field "mkImports" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "mkGraph" (TyCon "String"))))) ())
(DTypeSig true "moduleSourceKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "moduleSourceKey" ((PVar "mid") (PVar "path") (PVar "src")) (EApp (EVar "joinNl") (EListLit (EVar "mid") (EVar "path") (EVar "src"))))
(DTypeSig true "moduleKeyText" (TyFun (TyCon "ModuleKey") (TyCon "String")))
(DFunDef false "moduleKeyText" ((PVar "k")) (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "mkModule")) (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "mkSource")) (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "mkGraph"))) (EApp (EApp (EMethodRef "map") (EVar "importPairText")) (EFieldAccess (EVar "k") "mkImports")))))
(DTypeSig false "importPairText" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "importPairText" ((PVar "imp")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "imp"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "snd") (EVar "imp"))))) (ELit (LString ""))))
(DData Public "FileKey" () ((variant "FileKey" (ConNamed (field "fkModule" (TyCon "String")) (field "fkSource" (TyCon "String")) (field "fkImports" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "fkPrelude" (TyApp (TyCon "List") (TyCon "String"))) (field "fkCompiler" (TyCon "String")) (field "fkFormat" (TyCon "Int"))))) ())
(DTypeSig true "fileKeyText" (TyFun (TyCon "FileKey") (TyCon "String")))
(DFunDef false "fileKeyText" ((PVar "k")) (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "fkModule")) (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "fkSource")) (EApp (EVar "lenKey") (EFieldAccess (EVar "k") "fkCompiler")) (EApp (EVar "lenKey") (EApp (EVar "intToString") (EFieldAccess (EVar "k") "fkFormat"))) (EApp (EVar "lenKey") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "lenKey")) (EFieldAccess (EVar "k") "fkPrelude"))))) (EApp (EApp (EMethodRef "map") (EVar "importPairText")) (EFieldAccess (EVar "k") "fkImports")))))
(DTypeAlias true "ModuleSource" () (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DTypeSig true "fileKeysFromDigests" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "FileKey"))))))))
(DFunDef false "fileKeysFromDigests" ((PVar "digest") (PVar "format") (PVar "prelude") (PVar "compiler") (PVar "modules")) (EBlock (DoLet false false (PVar "template") (ERecordCreate "FileKey" ((fa "fkModule" (ELit (LString ""))) (fa "fkSource" (ELit (LString ""))) (fa "fkImports" (EListLit)) (fa "fkPrelude" (EVar "prelude")) (fa "fkCompiler" (EVar "compiler")) (fa "fkFormat" (EVar "format"))))) (DoExpr (EApp (EVar "snd") (EApp (EApp (EApp (EVar "mapAccum") (EApp (EApp (EVar "keyOne") (EVar "digest")) (EVar "template"))) (EVar "omEmpty")) (EVar "modules"))))))
(DTypeSig false "keyOne" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "FileKey") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "FileKey")))))))
(DFunDef false "keyOne" ((PVar "digest") (PVar "template") (PVar "seen") (PTuple (PVar "modId") (PVar "sourceDigest") (PVar "imports"))) (EBlock (DoLet false false (PVar "key") (ERecordUpdate (EVar "template") ((fa "fkModule" (EVar "modId")) (fa "fkSource" (EVar "sourceDigest")) (fa "fkImports" (EApp (EApp (EVar "importDigests") (EVar "seen")) (EVar "imports")))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "modId")) (EApp (EVar "digest") (EApp (EVar "fileKeyText") (EVar "key")))) (EVar "seen")) (EVar "key")))))
(DTypeSig false "importDigests" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "importDigests" ((PVar "seen") (PVar "imports")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "i") (EVar "d")))) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "seen"))))) (EVar "imports")))
(DData Public "FrozenExport" () ((variant "FrozenExport" (ConNamed (field "feScheme" (TyCon "PubScheme")) (field "feStandalone" (TyApp (TyCon "Option") (TyCon "PubScheme"))) (field "feExtern" (TyCon "Bool")) (field "feDictionary" (TyCon "Bool"))))) ())
(DData Public "ModuleInterface" () ((variant "ModuleInterface" (ConNamed (field "miKey" (TyCon "ModuleKey")) (field "miKeyText" (TyCon "String")) (field "miSerial" (TyCon "Int")) (field "miContent" (TyCon "String")) (field "miRow" (TyCon "ModDiags")) (field "miExports" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FrozenExport")))) (field "miPrivate" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FrozenExport")))) (field "miDispatchIdx" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "miDataCtors" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant")))))) (field "miCtorPop" (TyApp (TyCon "SpellingPop") (TyCon "PubScheme"))) (field "miRecordPop" (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))) (field "miFunSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "miFunSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "miDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix")))) (field "miDeclaredQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "CDeclaredPrefix")))) (field "miMethodSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "miMethodSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "miSchemeOblsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "miExistentials" (TyApp (TyCon "List") (TyCon "Int"))) (field "miPatternAuth" (TyApp (TyCon "List") (TyCon "Int"))) (field "miRefusedAliases" (TyApp (TyCon "List") (TyCon "String"))) (field "miAnyExistentials" (TyCon "Bool")) (field "miEvTable" (TyCon "EvTable")) (field "miBinders" (TyApp (TyCon "List") (TyCon "BinderRow"))) (field "miTopIds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) (field "miMethodGrants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "MethodGrant")))) (field "miSticky" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "miStoredReads" (TyApp (TyCon "List") (TyCon "StoredRow"))) (field "miInvocationView" (TyCon "PublishedInvocationView")) (field "miTrees" (TyApp (TyCon "Option") (TyCon "ModuleTrees")))))) ())
(DData Public "ModuleTrees" () ((variant "ModuleTrees" (ConNamed (field "mtMarked" (TyApp (TyCon "List") (TyCon "Decl"))) (field "mtEvidence" (TyCon "EvTable")) (field "mtEvFirst" (TyCon "Int")) (field "mtEvCount" (TyCon "Int")) (field "mtGrantOccs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "GrantOcc")))) (field "mtGrantOnly" (TyApp (TyCon "List") (TyCon "Int"))) (field "mtTopIds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) (field "mtLocalAbs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "LocalAbs"))))) (field "mtLocalIds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) (field "mtMethodGrants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodGrant"))))) (field "mtSourceless" (TyApp (TyCon "List") (TyCon "Int"))) (field "mtBounds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "mtValueBounds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "mtPromoted" (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (field "mtMain" (TyApp (TyCon "Option") (TyCon "PubScheme"))) (field "mtInitOrder" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DData Abstract "ModuleRows" () ((variant "ModuleRows" (ConNamed (field "mrDispatchIdx" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "mrDataCtors" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant")))))) (field "mrFunSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "mrFunSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "mrDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix")))) (field "mrDeclaredQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "CDeclaredPrefix")))) (field "mrMethodSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "mrMethodSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "mrSchemeOblsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl"))))) (field "mrExistentials" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "mrPatternAuth" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "mrRefusedAliases" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mrAnyExistentials" (TyCon "Bool")) (field "mrEvTable" (TyCon "EvTable")) (field "mrBinders" (TyCon "BinderTypeTable")) (field "mrBinderLog" (TyApp (TyCon "List") (TyCon "Int"))) (field "mrTopIds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "mrMethodGrants" (TyApp (TyCon "OrdMap") (TyCon "MethodGrant"))) (field "mrSticky" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "mrEvCounter" (TyCon "Int")) (field "mrSourceless" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "mrBounds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "GrantBinder")))))) (field "mrValueBounds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))))) ())
(DTypeSig true "captureModuleRows" (TyFun (TyCon "GraphCtx") (TyCon "ModuleRows")))
(DFunDef false "captureModuleRows" ((PVar "g")) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "g") "crossRun")) (DoLet false false (PVar "r") (EFieldAccess (EVar "g") "graphRun")) (DoLet false false (PVar "logged") (EFieldAccess (EFieldAccess (EVar "r") "binderLog") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "binderLog")) (EListLit))) (DoExpr (ERecordCreate "ModuleRows" ((fa "mrDispatchIdx" (EFieldAccess (EFieldAccess (EVar "c") "universeMethodDispatchIdxByIdRef") "value")) (fa "mrDataCtors" (EFieldAccess (EFieldAccess (EVar "c") "universeDataCtors") "value")) (fa "mrFunSlots" (EApp (EVar "funSlotRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsRef") "value"))) (fa "mrFunSlotsQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsQualRef") "value"))) (fa "mrDeclared" (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredRef") "value")) (fa "mrDeclaredQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredQualRef") "value"))) (fa "mrMethodSlots" (EFieldAccess (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsRef") "value")) (fa "mrMethodSlotsQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsQualRef") "value"))) (fa "mrSchemeOblsQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleSchemeOblsQualRef") "value"))) (fa "mrExistentials" (EFieldAccess (EFieldAccess (EVar "r") "ctorExistentialsRef") "value")) (fa "mrPatternAuth" (EFieldAccess (EFieldAccess (EVar "r") "patternAuthIdsRef") "value")) (fa "mrRefusedAliases" (EFieldAccess (EFieldAccess (EVar "r") "refusedAliasesRef") "value")) (fa "mrAnyExistentials" (EFieldAccess (EFieldAccess (EVar "r") "anyExistentialsRef") "value")) (fa "mrEvTable" (EFieldAccess (EFieldAccess (EVar "r") "evTable") "value")) (fa "mrBinders" (EFieldAccess (EFieldAccess (EVar "r") "binderRows") "value")) (fa "mrBinderLog" (EVar "logged")) (fa "mrTopIds" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsTopIds") "value")) (fa "mrMethodGrants" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsMethods") "value")) (fa "mrSticky" (EFieldAccess (EFieldAccess (EVar "g") "typeErrorsStickyDiags") "value")) (fa "mrEvCounter" (EFieldAccess (EFieldAccess (EVar "r") "evCounter") "value")) (fa "mrSourceless" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsSourceless") "value")) (fa "mrBounds" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsBounds") "value")) (fa "mrValueBounds" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "grants") "gsValueBounds") "value")))))))
(DTypeSig false "newPrefix" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "newPrefix" ((PVar "after") (PVar "before")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "after")) (EApp (EVar "listLen") (EVar "before")))) (EVar "after")))
(DTypeSig false "zonkObls" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "zonkObls" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "mapAccum") (EVar "zonkVecObl")) (EVar "emptyZonk")) (EApp (EVar "snd") (EVar "row"))))))) (EVar "rows")))
(DTypeSig false "freezeExport" (TyFun (TyCon "ExportBinding") (TyCon "FrozenExport")))
(DFunDef false "freezeExport" ((PVar "xb")) (EBlock (DoLet false false (PTuple (PVar "z") (PVar "s")) (EApp (EApp (EVar "zonkScheme") (EVar "emptyZonk")) (EFieldAccess (EVar "xb") "xbScheme"))) (DoExpr (ERecordCreate "FrozenExport" ((fa "feScheme" (ERecordCreate "PubScheme" ((fa "psScheme" (EVar "s")) (fa "psContext" (EListLit))))) (fa "feStandalone" (EApp (EApp (EMethodRef "map") (ELam ((PVar "alt")) (ERecordCreate "PubScheme" ((fa "psScheme" (EApp (EVar "snd") (EApp (EApp (EVar "zonkScheme") (EVar "z")) (EVar "alt")))) (fa "psContext" (EListLit)))))) (EFieldAccess (EVar "xb") "xbStandalone"))) (fa "feExtern" (EFieldAccess (EVar "xb") "xbExtern")) (fa "feDictionary" (EFieldAccess (EVar "xb") "xbDictionary")))))))
(DTypeSig false "thawExport" (TyFun (TyCon "FrozenExport") (TyCon "ExportBinding")))
(DFunDef false "thawExport" ((PVar "fe")) (EBlock (DoLet false false (PTuple (PVar "z") (PVar "s")) (EApp (EApp (EVar "zonkScheme") (EVar "emptyZonk")) (EFieldAccess (EFieldAccess (EVar "fe") "feScheme") "psScheme"))) (DoExpr (ERecordCreate "ExportBinding" ((fa "xbScheme" (EVar "s")) (fa "xbStandalone" (EApp (EApp (EMethodRef "map") (ELam ((PVar "alt")) (EApp (EVar "snd") (EApp (EApp (EVar "zonkScheme") (EVar "z")) (EFieldAccess (EVar "alt") "psScheme"))))) (EFieldAccess (EVar "fe") "feStandalone"))) (fa "xbExtern" (EFieldAccess (EVar "fe") "feExtern")) (fa "xbDictionary" (EFieldAccess (EVar "fe") "feDictionary")))))))
(DTypeSig true "freezeModuleInterface" (TyFun (TyCon "ModuleKey") (TyFun (TyCon "Int") (TyFun (TyCon "ModDiags") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyCon "ModuleRows") (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "ModuleTrees")) (TyFun (TyCon "Bool") (TyCon "ModuleInterface")))))))))))
(DFunDef false "freezeModuleInterface" ((PVar "key") (PVar "serial") (PVar "row") (PVar "exports") (PVar "private") (PVar "before") (PVar "mctx") (PVar "trees") (PVar "served")) (EBlock (DoLet false false (PVar "after") (EApp (EVar "captureModuleRows") (EFieldAccess (EVar "mctx") "mcGraph"))) (DoLet false false (PTuple (PVar "ctorPop") (PVar "recordPop")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownPopsRef") "value")) (DoLet false false (PVar "existentials") (EApp (EVar "M.keys") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrExistentials")) (EFieldAccess (EVar "before") "mrExistentials")))) (DoExpr (ERecordCreate "ModuleInterface" ((fa "miKey" (EVar "key")) (fa "miKeyText" (EApp (EVar "moduleKeyText") (EVar "key"))) (fa "miSerial" (EVar "serial")) (fa "miContent" (ELit (LString ""))) (fa "miRow" (EVar "row")) (fa "miExports" (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "freezeExport") (EApp (EVar "snd") (EVar "b")))))) (EVar "exports"))) (fa "miPrivate" (EIf (EVar "served") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "freezeExport") (EApp (EVar "snd") (EVar "b")))))) (EVar "private")) (EListLit))) (fa "miDispatchIdx" (EApp (EApp (EVar "drop") (EApp (EVar "listLen") (EFieldAccess (EVar "before") "mrDispatchIdx"))) (EFieldAccess (EVar "after") "mrDispatchIdx"))) (fa "miDataCtors" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrDataCtors")) (EFieldAccess (EVar "before") "mrDataCtors"))) (fa "miCtorPop" (EApp (EApp (EVar "spMap") (EVar "freezeScheme")) (EVar "ctorPop"))) (fa "miRecordPop" (EApp (EApp (EVar "spMap") (EVar "zonkRecord")) (EVar "recordPop"))) (fa "miFunSlots" (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrFunSlots")) (EFieldAccess (EVar "before") "mrFunSlots")))) (fa "miFunSlotsQual" (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrFunSlotsQual")) (EFieldAccess (EVar "before") "mrFunSlotsQual")))) (fa "miDeclared" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrDeclared")) (EFieldAccess (EVar "before") "mrDeclared"))) (fa "miDeclaredQual" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrDeclaredQual")) (EFieldAccess (EVar "before") "mrDeclaredQual"))) (fa "miMethodSlots" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrMethodSlots")) (EFieldAccess (EVar "before") "mrMethodSlots")))) (fa "miMethodSlotsQual" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrMethodSlotsQual")) (EFieldAccess (EVar "before") "mrMethodSlotsQual")))) (fa "miSchemeOblsQual" (EApp (EVar "zonkObls") (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrSchemeOblsQual")) (EFieldAccess (EVar "before") "mrSchemeOblsQual")))) (fa "miExistentials" (EVar "existentials")) (fa "miPatternAuth" (EApp (EVar "M.keys") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrPatternAuth")) (EFieldAccess (EVar "before") "mrPatternAuth")))) (fa "miRefusedAliases" (EApp (EVar "M.keys") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrRefusedAliases")) (EFieldAccess (EVar "before") "mrRefusedAliases")))) (fa "miAnyExistentials" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "existentials")) (EBinOp "&&" (EFieldAccess (EVar "after") "mrAnyExistentials") (EApp (EVar "not") (EFieldAccess (EVar "before") "mrAnyExistentials"))))) (fa "miEvTable" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrEvTable")) (EFieldAccess (EVar "before") "mrEvTable"))) (fa "miBinders" (EApp (EApp (EVar "addedBinders") (EFieldAccess (EVar "before") "mrBinders")) (EVar "after"))) (fa "miTopIds" (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrTopIds")) (EFieldAccess (EVar "before") "mrTopIds")))) (fa "miMethodGrants" (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EFieldAccess (EVar "after") "mrMethodGrants")) (EFieldAccess (EVar "before") "mrMethodGrants")))) (fa "miSticky" (EApp (EApp (EVar "newPrefix") (EFieldAccess (EVar "after") "mrSticky")) (EFieldAccess (EVar "before") "mrSticky"))) (fa "miStoredReads" (EApp (EApp (EVar "storedRowsOf") (EFieldAccess (EVar "key") "mkModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "storedReadsRef") "value"))) (fa "miInvocationView" (EIf (EVar "served") (EApp (EVar "publishInvocationView") (EApp (EVar "invocationViewOf") (EVar "mctx"))) (EApp (EApp (EApp (EVar "PublishedInvocationView") (EListLit)) (EListLit)) (EListLit)))) (fa "miTrees" (EVar "trees")))))))
(DTypeSig false "addedBinders" (TyFun (TyCon "BinderTypeTable") (TyFun (TyCon "ModuleRows") (TyApp (TyCon "List") (TyCon "BinderRow")))))
(DFunDef false "addedBinders" ((PVar "held") (PVar "after")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EApp (EApp (EVar "addedBinder") (EVar "held")) (EFieldAccess (EVar "after") "mrBinders")) (EVar "i")) (EVar "acc")))) (EVar "M.empty")) (EFieldAccess (EVar "after") "mrBinderLog")))))
(DTypeSig false "addedBinder" (TyFun (TyCon "BinderTypeTable") (TyFun (TyCon "BinderTypeTable") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "BinderRow")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "BinderRow")))))))
(DFunDef false "addedBinder" ((PVar "held") (PVar "table") (PVar "i") (PVar "acc")) (EIf (EApp (EApp (EVar "M.has") (EVar "i")) (EVar "held")) (EVar "acc") (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EVar "table")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (EVar "row")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))))
(DTypeSig true "freezeModuleTrees" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyCon "ModuleRows") (TyFun (TyCon "ModuleCtx") (TyCon "ModuleTrees")))))))
(DFunDef false "freezeModuleTrees" ((PVar "mid") (PVar "marked") (PVar "published") (PVar "before") (PVar "mctx")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "gs") (EFieldAccess (EVar "r") "grants")) (DoLet false false (PVar "locals") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "localAbs") "lasMinted") "value")) (DoExpr (ERecordCreate "ModuleTrees" ((fa "mtMarked" (EVar "marked")) (fa "mtEvidence" (EApp (EApp (EVar "cellEntriesFrom") (EVar "r")) (EFieldAccess (EVar "before") "mrEvCounter"))) (fa "mtEvFirst" (EFieldAccess (EVar "before") "mrEvCounter")) (fa "mtEvCount" (EBinOp "-" (EFieldAccess (EFieldAccess (EVar "r") "evCounter") "value") (EFieldAccess (EVar "before") "mrEvCounter"))) (fa "mtGrantOccs" (EApp (EApp (EApp (EVar "M.entriesFrom") (EApp (EVar "Some") (EFieldAccess (EVar "before") "mrEvCounter"))) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "gs") "gsOccs") "value"))) (fa "mtGrantOnly" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "M.entriesFrom") (EApp (EVar "Some") (EFieldAccess (EVar "before") "mrEvCounter"))) (EVar "None")) (EFieldAccess (EFieldAccess (EVar "gs") "gsGrantOnly") "value")))) (fa "mtTopIds" (EApp (EApp (EVar "idsUnder") (EApp (EApp (EMethodRef "map") (EApp (EVar "grantTopKey") (EVar "mid"))) (EApp (EVar "topBinderNames") (EVar "marked")))) (EFieldAccess (EFieldAccess (EVar "gs") "gsTopIds") "value"))) (fa "mtLocalAbs" (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EMethodRef "map") (EVar "zonkLocalAbs")) (EApp (EVar "snd") (EVar "row")))))) (EApp (EVar "M.entries") (EApp (EApp (EVar "omRestrict") (EVar "locals")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "r") "localAbs") "lasBinders") "value"))))) (fa "mtLocalIds" (EApp (EApp (EVar "idsUnder") (EVar "locals")) (EFieldAccess (EFieldAccess (EVar "gs") "gsLocalIds") "value"))) (fa "mtMethodGrants" (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EFieldAccess (EVar "gs") "gsMethods") "value"))))) (EApp (EVar "methodGrantKeys") (EVar "marked")))) (fa "mtSourceless" (EApp (EVar "M.keys") (EApp (EApp (EVar "M.difference") (EFieldAccess (EFieldAccess (EVar "gs") "gsSourceless") "value")) (EFieldAccess (EVar "before") "mrSourceless")))) (fa "mtBounds" (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EFieldAccess (EFieldAccess (EVar "gs") "gsBounds") "value")) (EFieldAccess (EVar "before") "mrBounds")))) (fa "mtValueBounds" (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EFieldAccess (EFieldAccess (EVar "gs") "gsValueBounds") "value")) (EFieldAccess (EVar "before") "mrValueBounds")))) (fa "mtPromoted" (ETuple (EVar "mid") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value"))) (fa "mtMain" (EApp (EApp (EVar "lookupAssoc") (ELit (LString "main"))) (EVar "published"))) (fa "mtInitOrder" (EApp (EApp (EMethodRef "map") (ELam ((PVar "order")) (ETuple (EVar "mid") (EVar "order")))) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "initOrdersRef") "value")))))))))
(DTypeSig true "applyModuleTrees" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ModuleTrees") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "applyModuleTrees" ((PVar "g") (PVar "t")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "g") "graphRun")) (DoLet false false (PVar "gs") (EFieldAccess (EVar "r") "grants")) (DoLet false false (PVar "las") (EFieldAccess (EVar "r") "localAbs")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "evTable")) (EBinOp "++" (EFieldAccess (EVar "t") "mtEvidence") (EFieldAccess (EFieldAccess (EVar "r") "evTable") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsOccs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "occ"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (EVar "occ")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "gs") "gsOccs") "value")) (EFieldAccess (EVar "t") "mtGrantOccs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsGrantOnly")) (EApp (EApp (EVar "insertIds") (EFieldAccess (EVar "t") "mtGrantOnly")) (EFieldAccess (EFieldAccess (EVar "gs") "gsGrantOnly") "value")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "setGrantIds") (EFieldAccess (EVar "gs") "gsTopIds"))) (EFieldAccess (EVar "t") "mtTopIds"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "forgetLocalRows") (EVar "las")) (EVar "gs")) (EApp (EVar "fst") (EVar "row"))))) (EFieldAccess (EVar "t") "mtLocalIds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "las") "lasBinders")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EMethodRef "map") (EVar "zonkLocalAbs")) (EApp (EVar "snd") (EVar "row")))))) (EFieldAccess (EVar "t") "mtLocalAbs"))) (EFieldAccess (EFieldAccess (EVar "las") "lasBinders") "value")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "setGrantIds") (EFieldAccess (EVar "gs") "gsLocalIds"))) (EFieldAccess (EVar "t") "mtLocalIds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsMethods")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EApp (EVar "snd") (EVar "row")) (arm (PCon "Some" (PVar "mg")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "row"))) (EVar "mg")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EVar "omDelete") (EApp (EVar "fst") (EVar "row"))) (EVar "acc")))))) (EFieldAccess (EFieldAccess (EVar "gs") "gsMethods") "value")) (EFieldAccess (EVar "t") "mtMethodGrants")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsSourceless")) (EApp (EApp (EVar "insertIds") (EFieldAccess (EVar "t") "mtSourceless")) (EFieldAccess (EFieldAccess (EVar "gs") "gsSourceless") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsBounds")) (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "t") "mtBounds")) (EFieldAccess (EFieldAccess (EVar "gs") "gsBounds") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsValueBounds")) (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "t") "mtValueBounds")) (EFieldAccess (EFieldAccess (EVar "gs") "gsValueBounds") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "promotionHarvestRef")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EFieldAccess (EVar "t") "mtPromoted"))) (EApp (EVar "snd") (EFieldAccess (EVar "t") "mtPromoted"))) (EFieldAccess (EFieldAccess (EVar "g") "promotionHarvestRef") "value")))) (DoExpr (EMatch (EFieldAccess (EVar "t") "mtMain") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "mainSchemeRef")) (EApp (EVar "Some") (EApp (EVar "thawScheme") (EVar "p"))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EFieldAccess (EVar "t") "mtInitOrder") (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "g") "crossRun") "initOrdersRef")) (EBinOp "::" (EVar "row") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "g") "crossRun") "initOrdersRef") "value")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EFieldAccess (EVar "t") "mtMarked"))))
(DTypeSig false "zonkLocalAbs" (TyFun (TyCon "LocalAbs") (TyCon "LocalAbs")))
(DFunDef false "zonkLocalAbs" ((PVar "la")) (ERecordUpdate (EVar "la") ((fa "laSlots" (EApp (EApp (EMethodRef "map") (EVar "zonkSlot")) (EFieldAccess (EVar "la") "laSlots"))))))
(DTypeSig true "forgetLocalRows" (TyFun (TyCon "LocalAbsState") (TyFun (TyCon "GrantState") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "forgetLocalRows" ((PVar "las") (PVar "gs") (PVar "name")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "las") "lasBinders")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "las") "lasBinders") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "las") "lasRecOccs")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "las") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsLocalIds")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "gs") "gsLocalIds") "value"))))))
(DTypeSig false "methodGrantKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodGrantKeys" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "declMethodGrantKeys")) (EVar "prog")))
(DTypeSig false "declMethodGrantKeys" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declMethodGrantKeys" ((PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "IfaceMethod" (PVar "m") PWild PWild PWild)) (EApp (EApp (EVar "methodGrantKey") (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "m")))) (EVar "methods")))
(DFunDef false "declMethodGrantKeys" (PWild) (EListLit))
(DTypeSig false "idsUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "idsUnder" ((PVar "keys") (PVar "table")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "table")))))) (EVar "keys")))
(DTypeSig false "topBinderNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topBinderNames" ((PVar "prog")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "declBinderNames")) (EVar "prog"))))
(DTypeSig true "cellEntriesFrom" (TyFun (TyCon "GraphRun") (TyFun (TyCon "Int") (TyCon "EvTable"))))
(DFunDef false "cellEntriesFrom" ((PVar "r") (PVar "lo")) (EBlock (DoLet false false (PVar "from") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "lo") (EFieldAccess (EVar "r") "evBase")))) (DoLet false false (PVar "cells") (EFieldAccess (EFieldAccess (EVar "r") "evCells") "value")) (DoLet false false (PVar "sites") (EFieldAccess (EFieldAccess (EVar "r") "siteCells") "value")) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "methodCellEntriesFrom") (EVar "cells")) (EVar "from")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "cells")) (ELit (LInt 1)))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "siteCellEntriesFrom") (EVar "sites")) (EVar "from")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "sites")) (ELit (LInt 1)))) (EListLit))))))
(DTypeSig false "methodCellEntriesFrom" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "EvCell"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "EvTable") (TyCon "EvTable"))))))
(DFunDef false "methodCellEntriesFrom" ((PVar "arr") (PVar "lo") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "acc"))) (arm (PCon "Some" (PVar "c")) () (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "method cell published before its selected scheme supplied an arity"))) (EFieldAccess (EFieldAccess (EVar "c") "ecArity") "value"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "EvEntry") (EFieldAccess (EVar "c") "ecId")) (EApp (EApp (EApp (EApp (EApp (EVar "EvMethod") (EFieldAccess (EFieldAccess (EVar "c") "ecIface") "value")) (EVar "arity")) (EFieldAccess (EFieldAccess (EVar "c") "ecTag") "value")) (EFieldAccess (EFieldAccess (EVar "c") "ecImpl") "value")) (EFieldAccess (EFieldAccess (EVar "c") "ecMeth") "value"))) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "siteCellEntriesFrom" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyTuple (TyCon "EvId") (TyCon "SiteCell")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "EvTable") (TyCon "EvTable"))))))
(DFunDef false "siteCellEntriesFrom" ((PVar "arr") (PVar "lo") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "acc"))) (arm (PCon "Some" (PTuple (PVar "ev") (PVar "c"))) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "EvEntry") (EVar "ev")) (EApp (EVar "siteCellValue") (EVar "c"))) (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "siteCellValue" (TyFun (TyCon "SiteCell") (TyCon "EvVal")))
(DFunDef false "siteCellValue" ((PCon "OpSite" (PVar "r") PWild)) (EApp (EVar "EvOne") (EFieldAccess (EVar "r") "value")))
(DFunDef false "siteCellValue" ((PCon "LitSite" (PVar "f") (PVar "r"))) (EApp (EApp (EVar "EvLit") (EFieldAccess (EVar "f") "value")) (EFieldAccess (EVar "r") "value")))
(DFunDef false "siteCellValue" ((PCon "HeadSite" (PVar "h"))) (EApp (EVar "EvHead") (EFieldAccess (EVar "h") "value")))
(DTypeSig true "setServedArity" (TyFun (TyCon "EvIndex") (TyFun (TyCon "EvId") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "setServedArity" ((PVar "idx") (PVar "ev") (PVar "arity")) (EMatch (EApp (EApp (EApp (EVar "evidenceLookup") (EApp (EVar "Some") (EVar "idx"))) (ELit (LString "served method occurrence"))) (EVar "ev")) (arm (PCon "Ok" (PCon "EvMethod" (PVar "iface") PWild (PVar "tag") (PVar "impls") (PVar "meths"))) () (EApp (EApp (EVar "replaceEntryIn") (EVar "idx")) (EApp (EApp (EVar "EvEntry") (EVar "ev")) (EApp (EApp (EApp (EApp (EApp (EVar "EvMethod") (EVar "iface")) (EVar "arity")) (EVar "tag")) (EVar "impls")) (EVar "meths"))))) (arm (PCon "Ok" PWild) () (EApp (EVar "panic") (ELit (LString "evidence table: a method occurrence answered by another kind of entry")))) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "panic") (EVar "message")))))
(DTypeSig true "servedEntriesFrom" (TyFun (TyCon "EvIndex") (TyFun (TyCon "Int") (TyFun (TyCon "EvTable") (TyCon "EvTable")))))
(DFunDef false "servedEntriesFrom" ((PVar "idx") (PVar "base") (PVar "rows")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "servedEntryIn") (EVar "idx")) (EVar "base"))) (EVar "rows")))
(DTypeSig false "servedEntryIn" (TyFun (TyCon "EvIndex") (TyFun (TyCon "Int") (TyFun (TyCon "EvEntry") (TyCon "EvEntry")))))
(DFunDef false "servedEntryIn" ((PVar "idx") (PVar "base") (PAs "e" (PCon "EvEntry" (PVar "ev") (PCon "EvMethod" PWild PWild PWild PWild PWild)))) (EBlock (DoLet false false (PCon "EvId" PWild (PVar "i")) (EVar "ev")) (DoExpr (EIf (EBinOp "<" (EVar "i") (EVar "base")) (EMatch (EApp (EApp (EApp (EVar "evidenceLookup") (EApp (EVar "Some") (EVar "idx"))) (ELit (LString "served method occurrence"))) (EVar "ev")) (arm (PCon "Ok" (PVar "v")) () (EApp (EApp (EVar "EvEntry") (EVar "ev")) (EVar "v"))) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "panic") (EVar "message")))) (EVar "e")))))
(DFunDef false "servedEntryIn" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "mergePop" (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "SpellingPop") (TyVar "a")))))
(DFunDef false "mergePop" ((PVar "own") (PVar "pop")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "spRows") (EVar "own"))) (DoLet false false (PVar "withRows") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "row")) (EApp (EApp (EApp (EVar "insertRow") (EApp (EVar "fst") (EVar "e"))) (EVar "row")) (EVar "acc2")))) (EVar "acc")) (EApp (EVar "snd") (EVar "e"))))) (EVar "pop")) (EApp (EVar "M.entries") (EVar "rows")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "e")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "rows")) (EVar "acc") (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EVar "None")) (EApp (EVar "fst") (EVar "e"))) (ELit (LString ""))) (EApp (EVar "snd") (EVar "e"))) (EVar "acc"))))) (EVar "withRows")) (EApp (EVar "M.entries") (EApp (EVar "spFloor") (EVar "own")))))))
(DTypeSig false "insertRow" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyVar "a")) (TyFun (TyApp (TyCon "SpellingPop") (TyVar "a")) (TyApp (TyCon "SpellingPop") (TyVar "a"))))))
(DFunDef false "insertRow" ((PVar "spelling") (PTuple (PVar "ident") (PVar "owner") (PVar "payload")) (PVar "pop")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EVar "Some") (EVar "ident"))) (EVar "spelling")) (EVar "owner")) (EVar "payload")) (EVar "pop")))
(DTypeSig false "insertIds" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "insertIds" ((PVar "ids") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (ELit LUnit)) (EVar "acc")))) (EVar "m")) (EVar "ids")))
(DTypeSig true "applyModuleInterface" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ModuleInterface") (TyTuple (TyCon "ModDiags") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))))
(DFunDef false "applyModuleInterface" ((PVar "g") (PVar "mi")) (EBlock (DoLet false false (PVar "c") (EFieldAccess (EVar "g") "crossRun")) (DoLet false false (PVar "r") (EFieldAccess (EVar "g") "graphRun")) (DoLet false false (PVar "gs") (EFieldAccess (EVar "r") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "universeMethodDispatchIdxByIdRef")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "c") "universeMethodDispatchIdxByIdRef") "value") (EFieldAccess (EVar "mi") "miDispatchIdx")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "universeDataCtors")) (EBinOp "++" (EFieldAccess (EVar "mi") "miDataCtors") (EFieldAccess (EFieldAccess (EVar "c") "universeDataCtors") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "universeCtorPop")) (EApp (EApp (EVar "mergePop") (EApp (EApp (EVar "spMap") (EVar "thawScheme")) (EFieldAccess (EVar "mi") "miCtorPop"))) (EFieldAccess (EFieldAccess (EVar "c") "universeCtorPop") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "universeRecordPop")) (EApp (EApp (EVar "mergePop") (EApp (EApp (EVar "spMap") (EVar "zonkRecord")) (EFieldAccess (EVar "mi") "miRecordPop"))) (EFieldAccess (EFieldAccess (EVar "c") "universeRecordPop") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsRef")) (EApp (EApp (EVar "funSlotTablePrepend") (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EFieldAccess (EVar "mi") "miFunSlots"))) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EFieldAccess (EVar "mi") "miFunSlotsQual"))) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunPredicateSlotsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredRef")) (EBinOp "++" (EFieldAccess (EVar "mi") "miDeclared") (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredQualRef")) (EApp (EApp (EVar "qualPrepend") (EFieldAccess (EVar "mi") "miDeclaredQual")) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleFunConstraintDeclaredQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsRef")) (EBinOp "++" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EVar "mi") "miMethodSlots")) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EVar "mi") "miMethodSlotsQual"))) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleMethodPredicateSlotsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "crossModuleSchemeOblsQualRef")) (EApp (EApp (EVar "qualPrepend") (EApp (EVar "zonkObls") (EFieldAccess (EVar "mi") "miSchemeOblsQual"))) (EFieldAccess (EFieldAccess (EVar "c") "crossModuleSchemeOblsQualRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "c") "storedReadsRef")) (EApp (EApp (EVar "addStored") (EFieldAccess (EVar "mi") "miStoredReads")) (EFieldAccess (EFieldAccess (EVar "c") "storedReadsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "ctorExistentialsRef")) (EApp (EApp (EVar "insertIds") (EFieldAccess (EVar "mi") "miExistentials")) (EFieldAccess (EFieldAccess (EVar "r") "ctorExistentialsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "patternAuthIdsRef")) (EApp (EApp (EVar "insertIds") (EFieldAccess (EVar "mi") "miPatternAuth")) (EFieldAccess (EFieldAccess (EVar "r") "patternAuthIdsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "refusedAliasesRef")) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "mi") "miRefusedAliases")) (EFieldAccess (EFieldAccess (EVar "r") "refusedAliasesRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "anyExistentialsRef")) (EBinOp "||" (EFieldAccess (EFieldAccess (EVar "r") "anyExistentialsRef") "value") (EFieldAccess (EVar "mi") "miAnyExistentials")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "evTable")) (EBinOp "++" (EFieldAccess (EVar "mi") "miEvTable") (EFieldAccess (EFieldAccess (EVar "r") "evTable") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "r") "binderRows")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EVar "addBinderRow") (EVar "row")) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "r") "binderRows") "value")) (EFieldAccess (EVar "mi") "miBinders")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsTopIds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "gs") "gsTopIds") "value")) (EFieldAccess (EVar "mi") "miTopIds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gs") "gsMethods")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e"))) (EVar "acc")))) (EFieldAccess (EFieldAccess (EVar "gs") "gsMethods") "value")) (EFieldAccess (EVar "mi") "miMethodGrants")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "typeErrorsSticky")) (EBinOp "||" (EFieldAccess (EFieldAccess (EVar "g") "typeErrorsSticky") "value") (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "mi") "miSticky"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "typeErrorsStickyDiags")) (EBinOp "++" (EFieldAccess (EVar "mi") "miSticky") (EFieldAccess (EFieldAccess (EVar "g") "typeErrorsStickyDiags") "value")))) (DoExpr (ETuple (EFieldAccess (EVar "mi") "miRow") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "thawExport") (EApp (EVar "snd") (EVar "b")))))) (EFieldAccess (EVar "mi") "miExports"))))))
(DTypeSig true "privateBindingsOf" (TyFun (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))
(DFunDef false "privateBindingsOf" ((PVar "mi")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "thawExport") (EApp (EVar "snd") (EVar "b")))))) (EFieldAccess (EVar "mi") "miPrivate")))
(DData Private "ModuleCache" () ((variant "ModuleCache" (ConNamed (field "mcEntries" (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface"))) (field "mcRows" (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) (field "mcSerial" (TyCon "Int"))))) ())
(DTypeSig false "emptyModuleCache" (TyCon "ModuleCache"))
(DFunDef false "emptyModuleCache" () (ERecordCreate "ModuleCache" ((fa "mcEntries" (EVar "omEmpty")) (fa "mcRows" (EVar "omEmpty")) (fa "mcSerial" (ELit (LInt 0))))))
(DTypeSig false "moduleCacheRef" (TyApp (TyCon "Ref") (TyCon "ModuleCache")))
(DFunDef false "moduleCacheRef" () (EApp (EVar "Ref") (EVar "emptyModuleCache")))
(DTypeSig true "noteGraphRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) (TyCon "Unit")))
(DFunDef false "noteGraphRows" ((PVar "rows")) (EBlock (DoLet false false (PVar "cache") (EFieldAccess (EVar "moduleCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (ERecordUpdate (EVar "cache") ((fa "mcRows" (EApp (EApp (EVar "omFromPairs") (EVar "rows")) (EFieldAccess (EVar "cache") "mcRows")))))))))
(DTypeSig true "graphRowsOf" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "graphRowsOf" ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "moduleCacheRef") "value") "mcRows")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (ETuple (EListLit) (EListLit)))))
(DTypeSig true "freshModuleSerial" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "freshModuleSerial" (PWild) (EBlock (DoLet false false (PVar "cache") (EFieldAccess (EVar "moduleCacheRef") "value")) (DoLet false false (PVar "next") (EBinOp "+" (EFieldAccess (EVar "cache") "mcSerial") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (ERecordUpdate (EVar "cache") ((fa "mcSerial" (EVar "next")))))) (DoExpr (EVar "next"))))
(DTypeSig true "moduleInterfaceIdentity" (TyFun (TyCon "ModuleInterface") (TyCon "String")))
(DFunDef false "moduleInterfaceIdentity" ((PVar "mi")) (EIf (EBinOp "==" (EFieldAccess (EVar "mi") "miContent") (ELit (LString ""))) (EApp (EVar "intToString") (EFieldAccess (EVar "mi") "miSerial")) (EFieldAccess (EVar "mi") "miContent")))
(DTypeSig true "moduleCacheHit" (TyFun (TyCon "ModuleKey") (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))
(DFunDef false "moduleCacheHit" ((PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "key") "mkModule")) (EFieldAccess (EFieldAccess (EVar "moduleCacheRef") "value") "mcEntries"))) (ELam ((PVar "mi")) (EIf (EBinOp "==" (EFieldAccess (EVar "mi") "miKeyText") (EApp (EVar "moduleKeyText") (EVar "key"))) (EApp (EVar "Some") (EVar "mi")) (EVar "None")))))
(DTypeSig true "recordModuleInterface" (TyFun (TyCon "ModuleInterface") (TyCon "Unit")))
(DFunDef false "recordModuleInterface" ((PVar "mi")) (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (EApp (EApp (EVar "withInterface") (EFieldAccess (EVar "moduleCacheRef") "value")) (EVar "mi"))))
(DTypeSig true "retainModuleInterfaces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "retainModuleInterfaces" ((PVar "mids")) (EBlock (DoLet false false (PVar "cache") (EFieldAccess (EVar "moduleCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (ERecordUpdate (EVar "cache") ((fa "mcEntries" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "cache") "mcEntries"))) (fa "mcRows" (EApp (EApp (EVar "omRestrict") (EVar "mids")) (EFieldAccess (EVar "cache") "mcRows")))))))))
(DTypeSig true "forgetModuleInterfaces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "forgetModuleInterfaces" ((PList)) (ELit LUnit))
(DFunDef false "forgetModuleInterfaces" ((PVar "mids")) (EBlock (DoLet false false (PVar "cache") (EFieldAccess (EVar "moduleCacheRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (ERecordUpdate (EVar "cache") ((fa "mcEntries" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "mid")) (EApp (EApp (EVar "omDelete") (EVar "mid")) (EVar "acc")))) (EFieldAccess (EVar "cache") "mcEntries")) (EVar "mids")))))))))
(DTypeSig true "seedModuleInterfaces" (TyFun (TyApp (TyCon "List") (TyCon "ModuleInterface")) (TyCon "Unit")))
(DFunDef false "seedModuleInterfaces" ((PVar "mis")) (EApp (EApp (EVar "$setRef") (EVar "moduleCacheRef")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "withInterface")) (EFieldAccess (EVar "moduleCacheRef") "value")) (EVar "mis"))))
(DTypeSig false "withInterface" (TyFun (TyCon "ModuleCache") (TyFun (TyCon "ModuleInterface") (TyCon "ModuleCache"))))
(DFunDef false "withInterface" ((PVar "cache") (PVar "mi")) (ERecordCreate "ModuleCache" ((fa "mcEntries" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "mi")) (EFieldAccess (EVar "cache") "mcEntries"))) (fa "mcRows" (EFieldAccess (EVar "cache") "mcRows")) (fa "mcSerial" (EApp (EApp (EMethodRef "max") (EFieldAccess (EVar "cache") "mcSerial")) (EFieldAccess (EVar "mi") "miSerial"))))))
(DTypeSig true "currentModuleInterfaces" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "ModuleInterface"))))
(DFunDef false "currentModuleInterfaces" (PWild) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "moduleCacheRef") "value") "mcEntries"))))
