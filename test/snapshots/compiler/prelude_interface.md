# META
source_lines=313
stages=DESUGAR,MARK
# SOURCE
import types.tc_types.{GraphCtx(..), CrossRun(..), GraphRun(..)}
import types.tc_slots.{
  emptyMethodRowUniverse, PredicateSlot(..), PredicateSlotArgs(..),
  MethodPredicateSlot(..), CDeclaredPrefix
}
import types.tc_decl_envs.{
  BuiltinClasses, RecordInfo(..), InvocationView, PublishedInvocationView
}
import types.tc_slot_tables.{
  qualTableOf, qualRows, qualEmpty, funSlotRows, funSlotTableOf
}
import types.tc_bindings.{ModuleBindings(..)}
import types.invocation_basis.{publishInvocationView}
-- The prelude interface as a value, and the one process cache that holds it.
--
-- A `PreludeInterface` is what a drive needs from the prelude's core pass to
-- continue as if it had run that pass: the accumulated cross-module universes,
-- the predicate slots, the declared prefixes, the extern catalog, the id
-- counters and the published rows.  It is admissible only if every field is a
-- pure function of the module's declarations: no `Decl`, no `Ref`, no live
-- `Scheme` (a `PubScheme` after `freezePub` is the admitted form, and a thaw
-- never hands frozen cells to inference but instantiates fresh ones from
-- them), and no read of process-global state.  The mark sets are therefore not
-- a field (they hold `Decl`s), and neither are the rows computed once from the
-- whole graph, which `graphPreamble` recomputes per drive.  No field type
-- carries a lineage id or a binder ordinal.
--
-- `freezeInterface` reads each `Ref` once; `thawInterface` mints fresh ones.
-- The cache (`preludeCacheRef`) keeps one entry: the interface sections of one
-- compiler generation, each valid for the IO joins it lists.  A key
-- (`InterfaceKey`) names what an on-disk copy was built from; the caller
-- hashes the source texts and supplies the compiler identity.
import frontend.ast.{TabKey, DataVis, Variant}
import list.{mapAccum, zip}
import map as M
import map.{Map, entries}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omFromPairs}
import support.util.{joinWith, lookupAssoc, reverseL, isNonEmptyL}
import types.effect_rows.{Atom, atomKey, renderAtom}
import types.publish.{
  PubScheme(..), freezePub, freezeRows, emptyZonk, zonkMono, ZState
}
import types.registry.{SpellingPop, spMap}
import types.repr.{Mono, Scheme, IfaceRef, VecObl}
import types.stored_reads.{StoredRow, addStored, emptyStored, storedRowsOf}

-- ── the interface value ─────────────────────────────────────────────────────

public export data PreludeInterface = PreludeInterface {
  piMethodDispatchIdx : List ((IfaceRef, String), Int),
  piDataCtors : List (TabKey, (DataVis, List String, List Variant)),
  piCtorPop : SpellingPop PubScheme,
  piRecordPop : SpellingPop RecordInfo,
  piBuiltinClasses : BuiltinClasses,
  piFunPredicateSlots : List (String, List PredicateSlot),
  piFunPredicateSlotsQual : List ((String, String), List PredicateSlot),
  piFunConstraintDeclared : List (String, CDeclaredPrefix),
  piFunConstraintDeclaredQual : List ((String, String), CDeclaredPrefix),
  piMethodPredicateSlots : List (String, List MethodPredicateSlot),
  piMethodPredicateSlotsQual : List ((String, String), List MethodPredicateSlot),
  piCtorExistentials : Map Int Unit,
  piAnyExistentials : Bool,
  piExternNames : OrdMap Unit,
  piTyvarNext : Int,
  piEffvarNext : Int,
  piCore : List (String, PubScheme),
  piStandaloneNames : OrdMap Unit,
  piInvocationView : PublishedInvocationView,
  piInitOrder : List String,
  piStoredReads : List StoredRow,
}

-- The four `GraphRun` values a cache hit restores.
public export data GraphRunSeed = GraphRunSeed {
  grsCtorExistentials : Map Int Unit,
  grsAnyExistentials : Bool,
  grsTyvarNext : Int,
  grsEffvarNext : Int,
}

-- ── freeze and thaw ─────────────────────────────────────────────────────────

-- Every mono of a value rebuilt over fresh cells, one cell per id.  Frozen and
-- thawed values both come out of this, so neither shares a cell with its source.
zonkMonoList : ZState -> List Mono -> (ZState, List Mono)
zonkMonoList = mapAccum zonkMono

export
zonkSlot : PredicateSlot -> PredicateSlot
zonkSlot (PredicateSlot { psIface = iface, psArgs = (PSArgsKnown args), psBoundIds = ids }) = PredicateSlot {
  psIface = iface,
  psArgs = PSArgsKnown (snd (zonkMonoList emptyZonk args)),
  psBoundIds = ids,
}
zonkSlot slot = slot

export
zonkMethodSlot : MethodPredicateSlot -> MethodPredicateSlot
zonkMethodSlot slot = { slot | mpsPredicate = zonkSlot slot.mpsPredicate }

export
zonkRecord : RecordInfo -> RecordInfo
zonkRecord (RecordInfo ids authIds result fields index) =
  let (z1, result1) = zonkMono emptyZonk result
  let (z2, fieldMonos) = zonkMonoList z1 (map snd fields)
  let (_, indexMonos) = zonkMonoList z2 (map snd (entries index))
  RecordInfo
    ids
    authIds
    result1
    (zip (map fst fields) fieldMonos)
    (M.fromList (zip (map fst (entries index)) indexMonos))

export
freezeScheme : Scheme -> PubScheme
freezeScheme s = freezePub s []

export
thawScheme : PubScheme -> Scheme
thawScheme p = (freezePub p.psScheme p.psContext).psScheme

export
mapSlots : (a -> a) -> List (k, List a) -> List (k, List a)
mapSlots f = map (row => (fst row, map f (snd row)))

export
freezeInterface : CrossRun ->
  GraphRun ->
  OrdMap Unit ->
  List (String, PubScheme) ->
  OrdMap Unit ->
  InvocationView ->
  PreludeInterface
freezeInterface cross run externs core standalone invocation = PreludeInterface {
  piMethodDispatchIdx = cross.universeMethodDispatchIdxByIdRef.value,
  piDataCtors = cross.universeDataCtors.value,
  piCtorPop = spMap freezeScheme cross.universeCtorPop.value,
  piRecordPop = spMap zonkRecord cross.universeRecordPop.value,
  piBuiltinClasses = cross.builtinClassesRef.value,
  piFunPredicateSlots =
    mapSlots zonkSlot (funSlotRows cross.crossModuleFunPredicateSlotsRef.value),
  piFunPredicateSlotsQual =
    mapSlots
      zonkSlot
      (qualRows cross.crossModuleFunPredicateSlotsQualRef.value),
  piFunConstraintDeclared = cross.crossModuleFunConstraintDeclaredRef.value,
  piFunConstraintDeclaredQual =
    qualRows cross.crossModuleFunConstraintDeclaredQualRef.value,
  piMethodPredicateSlots =
    mapSlots zonkMethodSlot cross.crossModuleMethodPredicateSlotsRef.value,
  piMethodPredicateSlotsQual =
    mapSlots
      zonkMethodSlot
      (qualRows cross.crossModuleMethodPredicateSlotsQualRef.value),
  piCtorExistentials = run.ctorExistentialsRef.value,
  piAnyExistentials = run.anyExistentialsRef.value,
  piExternNames = externs,
  piTyvarNext = run.tyvarCounter.value,
  piEffvarNext = run.effvarCounter.value,
  piCore = freezeRows core,
  piStandaloneNames = standalone,
  piInvocationView = publishInvocationView invocation,
  piInitOrder = preludeOrderOf cross,
  piStoredReads = storedRowsOf "core" cross.storedReadsRef.value,
}

-- The prelude's initialisation order, which core's drain records before any freeze.
preludeOrderOf : CrossRun -> List String
preludeOrderOf cross =
  optionOrPanic
    "internal error: the core pass recorded no initialisation order"
    (lookupAssoc "core" cross.initOrdersRef.value)

-- The first published row per standalone name, as the drive's own
-- `omFromPairs (reverseL topSchemes)` keeps it: inserting the reversed rows
-- lets the earliest one win.
standaloneRows : OrdMap Unit -> List (String, Scheme) -> OrdMap Scheme
standaloneRows names rows =
  omFromPairs (reverseL (filter (row => omHasKey (fst row) names) rows)) omEmpty

-- Core's own obligation contexts by bare name, the rows of standalone bindings that carry
-- any.  A use of a method poses its goals from the method's declaration.
contextsOf : OrdMap Unit -> List (String, PubScheme) -> OrdMap (List VecObl)
contextsOf standalone rows =
  omFromPairs
    (filter
      (row => omHasKey (fst row) standalone && isNonEmptyL (snd row))
      (map (row => (fst row, (snd row).psContext)) rows))
    omEmpty

-- The graph's detached state from [pi]: fresh `Ref`s over the interface's
-- values, with fresh cells for the schemes, slots and records.
-- `coreSchemeObligationsRef` holds the cached interface's own `VecObl` cells,
-- shared by every drive; readers substitute the quantified ids of those
-- obligations rather than unify into their cells.  [_ctx] is the record the
-- state will join; none of its fields is read.
export
thawInterface : GraphCtx ->
  PreludeInterface ->
  (ModuleBindings, List (String, PubScheme), CrossRun, GraphRunSeed)
thawInterface _ctx pi =
  let live = map (row => (fst row, thawScheme (snd row))) pi.piCore
  let bindings = ModuleBindings {
    mbSchemes = live,
    mbStandaloneSchemes = standaloneRows pi.piStandaloneNames live,
    mbMethodContexts = omEmpty,
  }
  let cross = CrossRun {
    universeMethodRowsRef = Ref emptyMethodRowUniverse,
    universeMethodDispatchIdxByIdRef = Ref pi.piMethodDispatchIdx,
    universeDataCtors = Ref pi.piDataCtors,
    universeCtorPop = Ref (spMap thawScheme pi.piCtorPop),
    universeRecordPop = Ref (spMap zonkRecord pi.piRecordPop),
    builtinClassesRef = Ref pi.piBuiltinClasses,
    crossModuleFunPredicateSlotsRef =
      Ref (funSlotTableOf (mapSlots zonkSlot pi.piFunPredicateSlots)),
    crossModuleFunPredicateSlotsQualRef =
      Ref (qualTableOf (mapSlots zonkSlot pi.piFunPredicateSlotsQual)),
    crossModuleFunConstraintDeclaredRef = Ref pi.piFunConstraintDeclared,
    crossModuleFunConstraintDeclaredQualRef =
      Ref (qualTableOf pi.piFunConstraintDeclaredQual),
    crossModuleMethodPredicateSlotsRef =
      Ref (mapSlots zonkMethodSlot pi.piMethodPredicateSlots),
    crossModuleMethodPredicateSlotsQualRef =
      Ref (qualTableOf (mapSlots zonkMethodSlot pi.piMethodPredicateSlotsQual)),
    coreSchemeObligationsRef = Ref (contextsOf pi.piStandaloneNames pi.piCore),
    crossModuleSchemeOblsQualRef = Ref qualEmpty,
    initOrdersRef = Ref [("core", pi.piInitOrder)],
    storedReadsRef = Ref (addStored pi.piStoredReads emptyStored),
    foreignSymbolsRef = Ref omEmpty,
  }
  let seed = GraphRunSeed {
    grsCtorExistentials = pi.piCtorExistentials,
    grsAnyExistentials = pi.piAnyExistentials,
    grsTyvarNext = pi.piTyvarNext,
    grsEffvarNext = pi.piEffvarNext,
  }
  (bindings, pi.piCore, cross, seed)

-- ── the process cache ───────────────────────────────────────────────────────

-- [pceSections] pairs each interface with the IO joins it was built under; a
-- drive under any other join, or another generation, misses.
public export data PreludeCacheEntry = PreludeCacheEntry {
  pceGeneration : (Int, Int),
  pceSections : List (List (List Atom), PreludeInterface),
}

preludeCacheRef : Ref (Option PreludeCacheEntry)
preludeCacheRef = Ref None

export
seedPreludeInterface : (Int, Int) ->
  List (List (List Atom), PreludeInterface) ->
  Unit
seedPreludeInterface generation sections =
  preludeCacheRef := Some PreludeCacheEntry {
    pceGeneration = generation,
    pceSections = sections,
  }

-- Atoms carry no `Eq`; the identity key and the rendered authority together
-- name an atom of a normalized join.
export
joinKey : List Atom -> String
joinKey atoms = joinWith "," (map (a => "\{atomKey a} \{renderAtom a}") atoms)

export
preludeCacheHit : (Int, Int) -> List Atom -> Option PreludeInterface
preludeCacheHit generation join = do
  entry <- !preludeCacheRef
  if entry.pceGeneration == generation then
    map
      snd
      (find
        (section => any (j => joinKey j == joinKey join) (fst section))
        entry.pceSections)
  else
    None

export
currentPreludeInterface : Unit -> List (List (List Atom), PreludeInterface)
currentPreludeInterface _ = match !preludeCacheRef
  None => []
  Some entry => entry.pceSections

-- ── the key an on-disk copy is validated against ────────────────────────────

-- [ikSources] is `(path, hash)` per source file, the hash being the SHA-256 of
-- the file's bytes; [ikCompiler] names the compiler that built the copy.  The
-- IO join is not part of the key: the sections of one copy are selected by it.
public export data InterfaceKey = InterfaceKey {
  ikFormat : Int,
  ikSources : List (String, String),
  ikCompiler : String,
}

export
interfaceKeyOf : Int -> List (String, String) -> String -> InterfaceKey
interfaceKeyOf format sources compiler = InterfaceKey {
  ikFormat = format,
  ikSources = sources,
  ikCompiler = compiler,
}

-- The first component that differs, or `None` when the keys agree.
export
keysMatch : InterfaceKey -> InterfaceKey -> Option String
keysMatch a b
  | a.ikFormat /= b.ikFormat = Some "format"
  | a.ikSources /= b.ikSources = Some "sources"
  | a.ikCompiler /= b.ikCompiler = Some "compiler"
  | otherwise = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "CrossRun" true) (mem "GraphRun" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "emptyMethodRowUniverse" false) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true) (mem "MethodPredicateSlot" true) (mem "CDeclaredPrefix" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "BuiltinClasses" false) (mem "RecordInfo" true) (mem "InvocationView" false) (mem "PublishedInvocationView" false))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "qualTableOf" false) (mem "qualRows" false) (mem "qualEmpty" false) (mem "funSlotRows" false) (mem "funSlotTableOf" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ModuleBindings" true))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "publishInvocationView" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TabKey" false) (mem "DataVis" false) (mem "Variant" false))))
(DUse false (UseGroup ("list") ((mem "mapAccum" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "atomKey" false) (mem "renderAtom" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "freezePub" false) (mem "freezeRows" false) (mem "emptyZonk" false) (mem "zonkMono" false) (mem "ZState" false))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false) (mem "spMap" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" false) (mem "Scheme" false) (mem "IfaceRef" false) (mem "VecObl" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredRow" false) (mem "addStored" false) (mem "emptyStored" false) (mem "storedRowsOf" false))))
(DData Public "PreludeInterface" () ((variant "PreludeInterface" (ConNamed (field "piMethodDispatchIdx" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "piDataCtors" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant")))))) (field "piCtorPop" (TyApp (TyCon "SpellingPop") (TyCon "PubScheme"))) (field "piRecordPop" (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))) (field "piBuiltinClasses" (TyCon "BuiltinClasses")) (field "piFunPredicateSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "piFunPredicateSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "piFunConstraintDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix")))) (field "piFunConstraintDeclaredQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "CDeclaredPrefix")))) (field "piMethodPredicateSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "piMethodPredicateSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "piCtorExistentials" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "piAnyExistentials" (TyCon "Bool")) (field "piExternNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "piTyvarNext" (TyCon "Int")) (field "piEffvarNext" (TyCon "Int")) (field "piCore" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "piStandaloneNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "piInvocationView" (TyCon "PublishedInvocationView")) (field "piInitOrder" (TyApp (TyCon "List") (TyCon "String"))) (field "piStoredReads" (TyApp (TyCon "List") (TyCon "StoredRow")))))) ())
(DData Public "GraphRunSeed" () ((variant "GraphRunSeed" (ConNamed (field "grsCtorExistentials" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "grsAnyExistentials" (TyCon "Bool")) (field "grsTyvarNext" (TyCon "Int")) (field "grsEffvarNext" (TyCon "Int"))))) ())
(DTypeSig false "zonkMonoList" (TyFun (TyCon "ZState") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyTuple (TyCon "ZState") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "zonkMonoList" () (EApp (EVar "mapAccum") (EVar "zonkMono")))
(DTypeSig true "zonkSlot" (TyFun (TyCon "PredicateSlot") (TyCon "PredicateSlot")))
(DFunDef false "zonkSlot" ((PRec "PredicateSlot" ((rf "psIface" (PVar "iface")) (rf "psArgs" (PCon "PSArgsKnown" (PVar "args"))) (rf "psBoundIds" (PVar "ids"))) false)) (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EApp (EVar "snd") (EApp (EApp (EVar "zonkMonoList") (EVar "emptyZonk")) (EVar "args"))))) (fa "psBoundIds" (EVar "ids")))))
(DFunDef false "zonkSlot" ((PVar "slot")) (EVar "slot"))
(DTypeSig true "zonkMethodSlot" (TyFun (TyCon "MethodPredicateSlot") (TyCon "MethodPredicateSlot")))
(DFunDef false "zonkMethodSlot" ((PVar "slot")) (ERecordUpdate (EVar "slot") ((fa "mpsPredicate" (EApp (EVar "zonkSlot") (EFieldAccess (EVar "slot") "mpsPredicate"))))))
(DTypeSig true "zonkRecord" (TyFun (TyCon "RecordInfo") (TyCon "RecordInfo")))
(DFunDef false "zonkRecord" ((PCon "RecordInfo" (PVar "ids") (PVar "authIds") (PVar "result") (PVar "fields") (PVar "index"))) (EBlock (DoLet false false (PTuple (PVar "z1") (PVar "result1")) (EApp (EApp (EVar "zonkMono") (EVar "emptyZonk")) (EVar "result"))) (DoLet false false (PTuple (PVar "z2") (PVar "fieldMonos")) (EApp (EApp (EVar "zonkMonoList") (EVar "z1")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "fields")))) (DoLet false false (PTuple PWild (PVar "indexMonos")) (EApp (EApp (EVar "zonkMonoList") (EVar "z2")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "entries") (EVar "index"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "RecordInfo") (EVar "ids")) (EVar "authIds")) (EVar "result1")) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "fields"))) (EVar "fieldMonos"))) (EApp (EVar "M.fromList") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "entries") (EVar "index")))) (EVar "indexMonos")))))))
(DTypeSig true "freezeScheme" (TyFun (TyCon "Scheme") (TyCon "PubScheme")))
(DFunDef false "freezeScheme" ((PVar "s")) (EApp (EApp (EVar "freezePub") (EVar "s")) (EListLit)))
(DTypeSig true "thawScheme" (TyFun (TyCon "PubScheme") (TyCon "Scheme")))
(DFunDef false "thawScheme" ((PVar "p")) (EFieldAccess (EApp (EApp (EVar "freezePub") (EFieldAccess (EVar "p") "psScheme")) (EFieldAccess (EVar "p") "psContext")) "psScheme"))
(DTypeSig true "mapSlots" (TyFun (TyFun (TyVar "a") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "mapSlots" ((PVar "f")) (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EVar "map") (EVar "f")) (EApp (EVar "snd") (EVar "row")))))))
(DTypeSig true "freezeInterface" (TyFun (TyCon "CrossRun") (TyFun (TyCon "GraphRun") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InvocationView") (TyCon "PreludeInterface"))))))))
(DFunDef false "freezeInterface" ((PVar "cross") (PVar "run") (PVar "externs") (PVar "core") (PVar "standalone") (PVar "invocation")) (ERecordCreate "PreludeInterface" ((fa "piMethodDispatchIdx" (EFieldAccess (EFieldAccess (EVar "cross") "universeMethodDispatchIdxByIdRef") "value")) (fa "piDataCtors" (EFieldAccess (EFieldAccess (EVar "cross") "universeDataCtors") "value")) (fa "piCtorPop" (EApp (EApp (EVar "spMap") (EVar "freezeScheme")) (EFieldAccess (EFieldAccess (EVar "cross") "universeCtorPop") "value"))) (fa "piRecordPop" (EApp (EApp (EVar "spMap") (EVar "zonkRecord")) (EFieldAccess (EFieldAccess (EVar "cross") "universeRecordPop") "value"))) (fa "piBuiltinClasses" (EFieldAccess (EFieldAccess (EVar "cross") "builtinClassesRef") "value")) (fa "piFunPredicateSlots" (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EApp (EVar "funSlotRows") (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleFunPredicateSlotsRef") "value")))) (fa "piFunPredicateSlotsQual" (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleFunPredicateSlotsQualRef") "value")))) (fa "piFunConstraintDeclared" (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleFunConstraintDeclaredRef") "value")) (fa "piFunConstraintDeclaredQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleFunConstraintDeclaredQualRef") "value"))) (fa "piMethodPredicateSlots" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleMethodPredicateSlotsRef") "value"))) (fa "piMethodPredicateSlotsQual" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleMethodPredicateSlotsQualRef") "value")))) (fa "piCtorExistentials" (EFieldAccess (EFieldAccess (EVar "run") "ctorExistentialsRef") "value")) (fa "piAnyExistentials" (EFieldAccess (EFieldAccess (EVar "run") "anyExistentialsRef") "value")) (fa "piExternNames" (EVar "externs")) (fa "piTyvarNext" (EFieldAccess (EFieldAccess (EVar "run") "tyvarCounter") "value")) (fa "piEffvarNext" (EFieldAccess (EFieldAccess (EVar "run") "effvarCounter") "value")) (fa "piCore" (EApp (EVar "freezeRows") (EVar "core"))) (fa "piStandaloneNames" (EVar "standalone")) (fa "piInvocationView" (EApp (EVar "publishInvocationView") (EVar "invocation"))) (fa "piInitOrder" (EApp (EVar "preludeOrderOf") (EVar "cross"))) (fa "piStoredReads" (EApp (EApp (EVar "storedRowsOf") (ELit (LString "core"))) (EFieldAccess (EFieldAccess (EVar "cross") "storedReadsRef") "value"))))))
(DTypeSig false "preludeOrderOf" (TyFun (TyCon "CrossRun") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludeOrderOf" ((PVar "cross")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "internal error: the core pass recorded no initialisation order"))) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "core"))) (EFieldAccess (EFieldAccess (EVar "cross") "initOrdersRef") "value"))))
(DTypeSig false "standaloneRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "OrdMap") (TyCon "Scheme")))))
(DFunDef false "standaloneRows" ((PVar "names") (PVar "rows")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "names")))) (EVar "rows")))) (EVar "omEmpty")))
(DTypeSig false "contextsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "contextsOf" ((PVar "standalone") (PVar "rows")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "standalone")) (EApp (EVar "isNonEmptyL") (EApp (EVar "snd") (EVar "row")))))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EFieldAccess (EApp (EVar "snd") (EVar "row")) "psContext")))) (EVar "rows")))) (EVar "omEmpty")))
(DTypeSig true "thawInterface" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "PreludeInterface") (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyCon "CrossRun") (TyCon "GraphRunSeed")))))
(DFunDef false "thawInterface" ((PVar "_ctx") (PVar "pi")) (EBlock (DoLet false false (PVar "live") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EVar "thawScheme") (EApp (EVar "snd") (EVar "row")))))) (EFieldAccess (EVar "pi") "piCore"))) (DoLet false false (PVar "bindings") (ERecordCreate "ModuleBindings" ((fa "mbSchemes" (EVar "live")) (fa "mbStandaloneSchemes" (EApp (EApp (EVar "standaloneRows") (EFieldAccess (EVar "pi") "piStandaloneNames")) (EVar "live"))) (fa "mbMethodContexts" (EVar "omEmpty"))))) (DoLet false false (PVar "cross") (ERecordCreate "CrossRun" ((fa "universeMethodRowsRef" (EApp (EVar "Ref") (EVar "emptyMethodRowUniverse"))) (fa "universeMethodDispatchIdxByIdRef" (EApp (EVar "Ref") (EFieldAccess (EVar "pi") "piMethodDispatchIdx"))) (fa "universeDataCtors" (EApp (EVar "Ref") (EFieldAccess (EVar "pi") "piDataCtors"))) (fa "universeCtorPop" (EApp (EVar "Ref") (EApp (EApp (EVar "spMap") (EVar "thawScheme")) (EFieldAccess (EVar "pi") "piCtorPop")))) (fa "universeRecordPop" (EApp (EVar "Ref") (EApp (EApp (EVar "spMap") (EVar "zonkRecord")) (EFieldAccess (EVar "pi") "piRecordPop")))) (fa "builtinClassesRef" (EApp (EVar "Ref") (EFieldAccess (EVar "pi") "piBuiltinClasses"))) (fa "crossModuleFunPredicateSlotsRef" (EApp (EVar "Ref") (EApp (EVar "funSlotTableOf") (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EFieldAccess (EVar "pi") "piFunPredicateSlots"))))) (fa "crossModuleFunPredicateSlotsQualRef" (EApp (EVar "Ref") (EApp (EVar "qualTableOf") (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EFieldAccess (EVar "pi") "piFunPredicateSlotsQual"))))) (fa "crossModuleFunConstraintDeclaredRef" (EApp (EVar "Ref") (EFieldAccess (EVar "pi") "piFunConstraintDeclared"))) (fa "crossModuleFunConstraintDeclaredQualRef" (EApp (EVar "Ref") (EApp (EVar "qualTableOf") (EFieldAccess (EVar "pi") "piFunConstraintDeclaredQual")))) (fa "crossModuleMethodPredicateSlotsRef" (EApp (EVar "Ref") (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EVar "pi") "piMethodPredicateSlots")))) (fa "crossModuleMethodPredicateSlotsQualRef" (EApp (EVar "Ref") (EApp (EVar "qualTableOf") (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EVar "pi") "piMethodPredicateSlotsQual"))))) (fa "coreSchemeObligationsRef" (EApp (EVar "Ref") (EApp (EApp (EVar "contextsOf") (EFieldAccess (EVar "pi") "piStandaloneNames")) (EFieldAccess (EVar "pi") "piCore")))) (fa "crossModuleSchemeOblsQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "initOrdersRef" (EApp (EVar "Ref") (EListLit (ETuple (ELit (LString "core")) (EFieldAccess (EVar "pi") "piInitOrder"))))) (fa "storedReadsRef" (EApp (EVar "Ref") (EApp (EApp (EVar "addStored") (EFieldAccess (EVar "pi") "piStoredReads")) (EVar "emptyStored")))) (fa "foreignSymbolsRef" (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoLet false false (PVar "seed") (ERecordCreate "GraphRunSeed" ((fa "grsCtorExistentials" (EFieldAccess (EVar "pi") "piCtorExistentials")) (fa "grsAnyExistentials" (EFieldAccess (EVar "pi") "piAnyExistentials")) (fa "grsTyvarNext" (EFieldAccess (EVar "pi") "piTyvarNext")) (fa "grsEffvarNext" (EFieldAccess (EVar "pi") "piEffvarNext"))))) (DoExpr (ETuple (EVar "bindings") (EFieldAccess (EVar "pi") "piCore") (EVar "cross") (EVar "seed")))))
(DData Public "PreludeCacheEntry" () ((variant "PreludeCacheEntry" (ConNamed (field "pceGeneration" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "pceSections" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "PreludeInterface"))))))) ())
(DTypeSig false "preludeCacheRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "PreludeCacheEntry"))))
(DFunDef false "preludeCacheRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "seedPreludeInterface" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "PreludeInterface"))) (TyCon "Unit"))))
(DFunDef false "seedPreludeInterface" ((PVar "generation") (PVar "sections")) (EApp (EApp (EVar "$setRef") (EVar "preludeCacheRef")) (EApp (EVar "Some") (ERecordCreate "PreludeCacheEntry" ((fa "pceGeneration" (EVar "generation")) (fa "pceSections" (EVar "sections")))))))
(DTypeSig true "joinKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "joinKey" ((PVar "atoms")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "atomKey") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "renderAtom") (EVar "a")))) (ELit (LString ""))))) (EVar "atoms"))))
(DTypeSig true "preludeCacheHit" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyCon "PreludeInterface")))))
(DFunDef false "preludeCacheHit" ((PVar "generation") (PVar "join")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "preludeCacheRef"))) (ELam ((PVar "entry")) (EIf (EBinOp "==" (EFieldAccess (EVar "entry") "pceGeneration") (EVar "generation")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "find") (ELam ((PVar "section")) (EApp (EApp (EVar "any") (ELam ((PVar "j")) (EBinOp "==" (EApp (EVar "joinKey") (EVar "j")) (EApp (EVar "joinKey") (EVar "join"))))) (EApp (EVar "fst") (EVar "section"))))) (EFieldAccess (EVar "entry") "pceSections"))) (EVar "None")))))
(DTypeSig true "currentPreludeInterface" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "PreludeInterface")))))
(DFunDef false "currentPreludeInterface" (PWild) (EMatch (EUnOp "!" (EVar "preludeCacheRef")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "entry")) () (EFieldAccess (EVar "entry") "pceSections"))))
(DData Public "InterfaceKey" () ((variant "InterfaceKey" (ConNamed (field "ikFormat" (TyCon "Int")) (field "ikSources" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "ikCompiler" (TyCon "String"))))) ())
(DTypeSig true "interfaceKeyOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "InterfaceKey")))))
(DFunDef false "interfaceKeyOf" ((PVar "format") (PVar "sources") (PVar "compiler")) (ERecordCreate "InterfaceKey" ((fa "ikFormat" (EVar "format")) (fa "ikSources" (EVar "sources")) (fa "ikCompiler" (EVar "compiler")))))
(DTypeSig true "keysMatch" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "InterfaceKey") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "keysMatch" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EFieldAccess (EVar "a") "ikFormat") (EFieldAccess (EVar "b") "ikFormat")) (EApp (EVar "Some") (ELit (LString "format"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "a") "ikSources") (EFieldAccess (EVar "b") "ikSources")) (EApp (EVar "Some") (ELit (LString "sources"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "a") "ikCompiler") (EFieldAccess (EVar "b") "ikCompiler")) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "CrossRun" true) (mem "GraphRun" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "emptyMethodRowUniverse" false) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true) (mem "MethodPredicateSlot" true) (mem "CDeclaredPrefix" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "BuiltinClasses" false) (mem "RecordInfo" true) (mem "InvocationView" false) (mem "PublishedInvocationView" false))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "qualTableOf" false) (mem "qualRows" false) (mem "qualEmpty" false) (mem "funSlotRows" false) (mem "funSlotTableOf" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ModuleBindings" true))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "publishInvocationView" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TabKey" false) (mem "DataVis" false) (mem "Variant" false))))
(DUse false (UseGroup ("list") ((mem "mapAccum" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "atomKey" false) (mem "renderAtom" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "freezePub" false) (mem "freezeRows" false) (mem "emptyZonk" false) (mem "zonkMono" false) (mem "ZState" false))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false) (mem "spMap" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" false) (mem "Scheme" false) (mem "IfaceRef" false) (mem "VecObl" false))))
(DUse false (UseGroup ("types" "stored_reads") ((mem "StoredRow" false) (mem "addStored" false) (mem "emptyStored" false) (mem "storedRowsOf" false))))
(DData Public "PreludeInterface" () ((variant "PreludeInterface" (ConNamed (field "piMethodDispatchIdx" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "piDataCtors" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyCon "DataVis") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Variant")))))) (field "piCtorPop" (TyApp (TyCon "SpellingPop") (TyCon "PubScheme"))) (field "piRecordPop" (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))) (field "piBuiltinClasses" (TyCon "BuiltinClasses")) (field "piFunPredicateSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "piFunPredicateSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PredicateSlot"))))) (field "piFunConstraintDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CDeclaredPrefix")))) (field "piFunConstraintDeclaredQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "CDeclaredPrefix")))) (field "piMethodPredicateSlots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "piMethodPredicateSlotsQual" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))) (field "piCtorExistentials" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "piAnyExistentials" (TyCon "Bool")) (field "piExternNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "piTyvarNext" (TyCon "Int")) (field "piEffvarNext" (TyCon "Int")) (field "piCore" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "piStandaloneNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "piInvocationView" (TyCon "PublishedInvocationView")) (field "piInitOrder" (TyApp (TyCon "List") (TyCon "String"))) (field "piStoredReads" (TyApp (TyCon "List") (TyCon "StoredRow")))))) ())
(DData Public "GraphRunSeed" () ((variant "GraphRunSeed" (ConNamed (field "grsCtorExistentials" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "grsAnyExistentials" (TyCon "Bool")) (field "grsTyvarNext" (TyCon "Int")) (field "grsEffvarNext" (TyCon "Int"))))) ())
(DTypeSig false "zonkMonoList" (TyFun (TyCon "ZState") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyTuple (TyCon "ZState") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "zonkMonoList" () (EApp (EVar "mapAccum") (EVar "zonkMono")))
(DTypeSig true "zonkSlot" (TyFun (TyCon "PredicateSlot") (TyCon "PredicateSlot")))
(DFunDef false "zonkSlot" ((PRec "PredicateSlot" ((rf "psIface" (PVar "iface")) (rf "psArgs" (PCon "PSArgsKnown" (PVar "args"))) (rf "psBoundIds" (PVar "ids"))) false)) (ERecordCreate "PredicateSlot" ((fa "psIface" (EVar "iface")) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EApp (EVar "snd") (EApp (EApp (EVar "zonkMonoList") (EVar "emptyZonk")) (EVar "args"))))) (fa "psBoundIds" (EVar "ids")))))
(DFunDef false "zonkSlot" ((PVar "slot")) (EVar "slot"))
(DTypeSig true "zonkMethodSlot" (TyFun (TyCon "MethodPredicateSlot") (TyCon "MethodPredicateSlot")))
(DFunDef false "zonkMethodSlot" ((PVar "slot")) (ERecordUpdate (EVar "slot") ((fa "mpsPredicate" (EApp (EVar "zonkSlot") (EFieldAccess (EVar "slot") "mpsPredicate"))))))
(DTypeSig true "zonkRecord" (TyFun (TyCon "RecordInfo") (TyCon "RecordInfo")))
(DFunDef false "zonkRecord" ((PCon "RecordInfo" (PVar "ids") (PVar "authIds") (PVar "result") (PVar "fields") (PVar "index"))) (EBlock (DoLet false false (PTuple (PVar "z1") (PVar "result1")) (EApp (EApp (EVar "zonkMono") (EVar "emptyZonk")) (EVar "result"))) (DoLet false false (PTuple (PVar "z2") (PVar "fieldMonos")) (EApp (EApp (EVar "zonkMonoList") (EVar "z1")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "fields")))) (DoLet false false (PTuple PWild (PVar "indexMonos")) (EApp (EApp (EVar "zonkMonoList") (EVar "z2")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "entries") (EMethodRef "index"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "RecordInfo") (EVar "ids")) (EVar "authIds")) (EVar "result1")) (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "fields"))) (EVar "fieldMonos"))) (EApp (EVar "M.fromList") (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "entries") (EMethodRef "index")))) (EVar "indexMonos")))))))
(DTypeSig true "freezeScheme" (TyFun (TyCon "Scheme") (TyCon "PubScheme")))
(DFunDef false "freezeScheme" ((PVar "s")) (EApp (EApp (EVar "freezePub") (EVar "s")) (EListLit)))
(DTypeSig true "thawScheme" (TyFun (TyCon "PubScheme") (TyCon "Scheme")))
(DFunDef false "thawScheme" ((PVar "p")) (EFieldAccess (EApp (EApp (EVar "freezePub") (EFieldAccess (EVar "p") "psScheme")) (EFieldAccess (EVar "p") "psContext")) "psScheme"))
(DTypeSig true "mapSlots" (TyFun (TyFun (TyVar "a") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "mapSlots" ((PVar "f")) (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EApp (EVar "snd") (EVar "row")))))))
(DTypeSig true "freezeInterface" (TyFun (TyCon "CrossRun") (TyFun (TyCon "GraphRun") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "InvocationView") (TyCon "PreludeInterface"))))))))
(DFunDef false "freezeInterface" ((PVar "cross") (PVar "run") (PVar "externs") (PVar "core") (PVar "standalone") (PVar "invocation")) (ERecordCreate "PreludeInterface" ((fa "piMethodDispatchIdx" (EFieldAccess (EFieldAccess (EVar "cross") "universeMethodDispatchIdxByIdRef") "value")) (fa "piDataCtors" (EFieldAccess (EFieldAccess (EVar "cross") "universeDataCtors") "value")) (fa "piCtorPop" (EApp (EApp (EVar "spMap") (EVar "freezeScheme")) (EFieldAccess (EFieldAccess (EVar "cross") "universeCtorPop") "value"))) (fa "piRecordPop" (EApp (EApp (EVar "spMap") (EVar "zonkRecord")) (EFieldAccess (EFieldAccess (EVar "cross") "universeRecordPop") "value"))) (fa "piBuiltinClasses" (EFieldAccess (EFieldAccess (EVar "cross") "builtinClassesRef") "value")) (fa "piFunPredicateSlots" (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EApp (EVar "funSlotRows") (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleFunPredicateSlotsRef") "value")))) (fa "piFunPredicateSlotsQual" (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleFunPredicateSlotsQualRef") "value")))) (fa "piFunConstraintDeclared" (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleFunConstraintDeclaredRef") "value")) (fa "piFunConstraintDeclaredQual" (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleFunConstraintDeclaredQualRef") "value"))) (fa "piMethodPredicateSlots" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleMethodPredicateSlotsRef") "value"))) (fa "piMethodPredicateSlotsQual" (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EApp (EVar "qualRows") (EFieldAccess (EFieldAccess (EVar "cross") "crossModuleMethodPredicateSlotsQualRef") "value")))) (fa "piCtorExistentials" (EFieldAccess (EFieldAccess (EVar "run") "ctorExistentialsRef") "value")) (fa "piAnyExistentials" (EFieldAccess (EFieldAccess (EVar "run") "anyExistentialsRef") "value")) (fa "piExternNames" (EVar "externs")) (fa "piTyvarNext" (EFieldAccess (EFieldAccess (EVar "run") "tyvarCounter") "value")) (fa "piEffvarNext" (EFieldAccess (EFieldAccess (EVar "run") "effvarCounter") "value")) (fa "piCore" (EApp (EVar "freezeRows") (EVar "core"))) (fa "piStandaloneNames" (EVar "standalone")) (fa "piInvocationView" (EApp (EVar "publishInvocationView") (EVar "invocation"))) (fa "piInitOrder" (EApp (EVar "preludeOrderOf") (EVar "cross"))) (fa "piStoredReads" (EApp (EApp (EVar "storedRowsOf") (ELit (LString "core"))) (EFieldAccess (EFieldAccess (EVar "cross") "storedReadsRef") "value"))))))
(DTypeSig false "preludeOrderOf" (TyFun (TyCon "CrossRun") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludeOrderOf" ((PVar "cross")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "internal error: the core pass recorded no initialisation order"))) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "core"))) (EFieldAccess (EFieldAccess (EVar "cross") "initOrdersRef") "value"))))
(DTypeSig false "standaloneRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "OrdMap") (TyCon "Scheme")))))
(DFunDef false "standaloneRows" ((PVar "names") (PVar "rows")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "names")))) (EVar "rows")))) (EVar "omEmpty")))
(DTypeSig false "contextsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "contextsOf" ((PVar "standalone") (PVar "rows")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "standalone")) (EApp (EVar "isNonEmptyL") (EApp (EVar "snd") (EVar "row")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EFieldAccess (EApp (EVar "snd") (EVar "row")) "psContext")))) (EVar "rows")))) (EVar "omEmpty")))
(DTypeSig true "thawInterface" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "PreludeInterface") (TyTuple (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyCon "CrossRun") (TyCon "GraphRunSeed")))))
(DFunDef false "thawInterface" ((PVar "_ctx") (PVar "pi")) (EBlock (DoLet false false (PVar "live") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (EApp (EVar "thawScheme") (EApp (EVar "snd") (EVar "row")))))) (EFieldAccess (EVar "pi") "piCore"))) (DoLet false false (PVar "bindings") (ERecordCreate "ModuleBindings" ((fa "mbSchemes" (EVar "live")) (fa "mbStandaloneSchemes" (EApp (EApp (EVar "standaloneRows") (EFieldAccess (EVar "pi") "piStandaloneNames")) (EVar "live"))) (fa "mbMethodContexts" (EVar "omEmpty"))))) (DoLet false false (PVar "cross") (ERecordCreate "CrossRun" ((fa "universeMethodRowsRef" (EApp (EVar "Ref") (EVar "emptyMethodRowUniverse"))) (fa "universeMethodDispatchIdxByIdRef" (EApp (EVar "Ref") (EFieldAccess (EVar "pi") "piMethodDispatchIdx"))) (fa "universeDataCtors" (EApp (EVar "Ref") (EFieldAccess (EVar "pi") "piDataCtors"))) (fa "universeCtorPop" (EApp (EVar "Ref") (EApp (EApp (EVar "spMap") (EVar "thawScheme")) (EFieldAccess (EVar "pi") "piCtorPop")))) (fa "universeRecordPop" (EApp (EVar "Ref") (EApp (EApp (EVar "spMap") (EVar "zonkRecord")) (EFieldAccess (EVar "pi") "piRecordPop")))) (fa "builtinClassesRef" (EApp (EVar "Ref") (EFieldAccess (EVar "pi") "piBuiltinClasses"))) (fa "crossModuleFunPredicateSlotsRef" (EApp (EVar "Ref") (EApp (EVar "funSlotTableOf") (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EFieldAccess (EVar "pi") "piFunPredicateSlots"))))) (fa "crossModuleFunPredicateSlotsQualRef" (EApp (EVar "Ref") (EApp (EVar "qualTableOf") (EApp (EApp (EVar "mapSlots") (EVar "zonkSlot")) (EFieldAccess (EVar "pi") "piFunPredicateSlotsQual"))))) (fa "crossModuleFunConstraintDeclaredRef" (EApp (EVar "Ref") (EFieldAccess (EVar "pi") "piFunConstraintDeclared"))) (fa "crossModuleFunConstraintDeclaredQualRef" (EApp (EVar "Ref") (EApp (EVar "qualTableOf") (EFieldAccess (EVar "pi") "piFunConstraintDeclaredQual")))) (fa "crossModuleMethodPredicateSlotsRef" (EApp (EVar "Ref") (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EVar "pi") "piMethodPredicateSlots")))) (fa "crossModuleMethodPredicateSlotsQualRef" (EApp (EVar "Ref") (EApp (EVar "qualTableOf") (EApp (EApp (EVar "mapSlots") (EVar "zonkMethodSlot")) (EFieldAccess (EVar "pi") "piMethodPredicateSlotsQual"))))) (fa "coreSchemeObligationsRef" (EApp (EVar "Ref") (EApp (EApp (EVar "contextsOf") (EFieldAccess (EVar "pi") "piStandaloneNames")) (EFieldAccess (EVar "pi") "piCore")))) (fa "crossModuleSchemeOblsQualRef" (EApp (EVar "Ref") (EVar "qualEmpty"))) (fa "initOrdersRef" (EApp (EVar "Ref") (EListLit (ETuple (ELit (LString "core")) (EFieldAccess (EVar "pi") "piInitOrder"))))) (fa "storedReadsRef" (EApp (EVar "Ref") (EApp (EApp (EVar "addStored") (EFieldAccess (EVar "pi") "piStoredReads")) (EVar "emptyStored")))) (fa "foreignSymbolsRef" (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoLet false false (PVar "seed") (ERecordCreate "GraphRunSeed" ((fa "grsCtorExistentials" (EFieldAccess (EVar "pi") "piCtorExistentials")) (fa "grsAnyExistentials" (EFieldAccess (EVar "pi") "piAnyExistentials")) (fa "grsTyvarNext" (EFieldAccess (EVar "pi") "piTyvarNext")) (fa "grsEffvarNext" (EFieldAccess (EVar "pi") "piEffvarNext"))))) (DoExpr (ETuple (EVar "bindings") (EFieldAccess (EVar "pi") "piCore") (EVar "cross") (EVar "seed")))))
(DData Public "PreludeCacheEntry" () ((variant "PreludeCacheEntry" (ConNamed (field "pceGeneration" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "pceSections" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "PreludeInterface"))))))) ())
(DTypeSig false "preludeCacheRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "PreludeCacheEntry"))))
(DFunDef false "preludeCacheRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "seedPreludeInterface" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "PreludeInterface"))) (TyCon "Unit"))))
(DFunDef false "seedPreludeInterface" ((PVar "generation") (PVar "sections")) (EApp (EApp (EVar "$setRef") (EVar "preludeCacheRef")) (EApp (EVar "Some") (ERecordCreate "PreludeCacheEntry" ((fa "pceGeneration" (EVar "generation")) (fa "pceSections" (EVar "sections")))))))
(DTypeSig true "joinKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "joinKey" ((PVar "atoms")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "atomKey") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "renderAtom") (EVar "a")))) (ELit (LString ""))))) (EVar "atoms"))))
(DTypeSig true "preludeCacheHit" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyCon "PreludeInterface")))))
(DFunDef false "preludeCacheHit" ((PVar "generation") (PVar "join")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "preludeCacheRef"))) (ELam ((PVar "entry")) (EIf (EBinOp "==" (EFieldAccess (EVar "entry") "pceGeneration") (EVar "generation")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "find") (ELam ((PVar "section")) (EApp (EApp (EDictApp "any") (ELam ((PVar "j")) (EBinOp "==" (EApp (EVar "joinKey") (EVar "j")) (EApp (EVar "joinKey") (EVar "join"))))) (EApp (EVar "fst") (EVar "section"))))) (EFieldAccess (EVar "entry") "pceSections"))) (EVar "None")))))
(DTypeSig true "currentPreludeInterface" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "PreludeInterface")))))
(DFunDef false "currentPreludeInterface" (PWild) (EMatch (EUnOp "!" (EVar "preludeCacheRef")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "entry")) () (EFieldAccess (EVar "entry") "pceSections"))))
(DData Public "InterfaceKey" () ((variant "InterfaceKey" (ConNamed (field "ikFormat" (TyCon "Int")) (field "ikSources" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "ikCompiler" (TyCon "String"))))) ())
(DTypeSig true "interfaceKeyOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "InterfaceKey")))))
(DFunDef false "interfaceKeyOf" ((PVar "format") (PVar "sources") (PVar "compiler")) (ERecordCreate "InterfaceKey" ((fa "ikFormat" (EVar "format")) (fa "ikSources" (EVar "sources")) (fa "ikCompiler" (EVar "compiler")))))
(DTypeSig true "keysMatch" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "InterfaceKey") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "keysMatch" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EFieldAccess (EVar "a") "ikFormat") (EFieldAccess (EVar "b") "ikFormat")) (EApp (EVar "Some") (ELit (LString "format"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "a") "ikSources") (EFieldAccess (EVar "b") "ikSources")) (EApp (EVar "Some") (ELit (LString "sources"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "a") "ikCompiler") (EFieldAccess (EVar "b") "ikCompiler")) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
