# META
source_lines=400
stages=DESUGAR,MARK
# SOURCE
-- tc_drive: the records of a graph's check above one module's: a drive's inputs and
-- outputs, the prelude's preamble, the accumulator folded over the modules in order with the
-- plan that says which are served, and the elaborated result.  `typecheck` is the driver.
--
-- Closure rule: this module sits on `tc_types` and imports none of the modules that check.

import types.tc_mark_sets.{
  ScopeAnswers(..), PreludeAnswer, driveScopeAnswers, PreludeMarkFacts(..),
  MarkSets(..)
}
import types.tc_types.{TraceSink(..), ModuleCtx(..), GraphCtx(..)}
import types.tc_decl_envs.{
  AliasOccurrence, AliasDecl(..), InvocationView(..), DeclEnvAcc(..)
}
import types.tc_bindings.{ExportBinding(..), ModuleBindings(..), ModuleSeed(..)}
import frontend.ast.{
  SiblingPair(..), Route(..), EvVal(..), EvTable, Decl(..), TabKey(..),
  EffParamTy(..)
}
import types.repr.{Scheme(..), VecObl(..)}
import support.ordmap.{OrdMap, omEmpty}
import types.effect_domain.{Param(..)}
import types.publish.{
  TcDiag(..), ModDiags, PubScheme(..), CompletedMains, TcReport, EntryOutcome,
  noEntryOutcome
}
import types.disposition.{DispositionTable}
import types.runtime_types.{BinderTypeTable}
import frontend.exhaust.{OracleAcc}
import types.capability_manifest.{
  EntryKey(..), ManifestSelector, ManifestRequest, CapabilityManifest
}
import types.route_key.{EvIndex}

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
-- [diAliasOccurrences] is, per module, the alias occurrences that the drive's own
-- expansion of its heads, contexts and method types replaced (`stampGraphDecls`).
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
  diAliasOccurrences : OrdMap (List AliasOccurrence),
  diScopeAnswers : Option ScopeAnswers,
}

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

-- What one graph drive hands back: [made], what its caller asked it for, beside the
-- report and the outputs of the same drive.
public export data Driven a = Driven {
  made : a,
  report : TcReport,
  outputs : DriveOutputs,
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

-- What the preamble of a drive derives from the prelude alone: the prelude's part of the
-- declaration envelope and its facts for the mark sets.  A long-lived process keeps one
-- (`preludePreambleFor`) and resumes from it, since the prelude is most of what the preamble
-- walks and does not change under a process.
--
-- The key is the generation pair of the desugared prelude (`desugaredPreludeKey`), which a
-- caller hands down: a tree carries cells and has no equality, so nothing can be recovered
-- from the declarations.  A caller with a modified prelude (`autoPrintPinCore`) passes
-- `None`, which neither hits nor stores.
--
-- Every field must be a pure function of the prelude's declarations, for the reasons that
-- `DeclEnvAcc` gives: no declaration, no cell, no read of other state.  A `Scheme` carries
-- live cells, so the externs' schemes are derived at every analysis.
public export data PreludePreamble = PreludePreamble {
  ppEnvAcc : DeclEnvAcc,
  ppMarkFacts : PreludeMarkFacts,
}

-- What a graph drive is asked to produce (`driveGraphK`).  It decides the promotion-eligible
-- seed, how the core pass runs (the trees need core's dictionary-passed declarations back, so
-- it goes on from the prelude interface only when that holds the shipped trees too), and
-- whether the marked trees are dictionary-passed and published.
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

-- What an elaboration produced beside its trees: the manifests, the binders' types, the
-- selected entry's outcome and each module's initialisation order.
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
-- module in load order, with each half of the whole-graph coherence verdict on the
-- module it is in: the same list `driveGraphK GOutDiags` returns, produced by the same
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

-- What one `dictPass` call reads a method occurrence's published entry from: the
-- drive's index, and then, by ordinal, the occurrences the call itself mints
-- (`mintMethodCellWith`) after the index was taken.
public export data PassEvidence = PassEvidence EvIndex (Ref (OrdMap EvVal))

-- What a method occurrence's published entry says: its interface word, dispatch
-- route and dict routes (impl dicts first).
public export data PassMethod = PassMethod String Route (List Route)

-- Whether a fold's worker reads the two accumulators, the data oracle's and the earlier
-- interface declarations.  Under `AccumulateNone` both are passed on unchanged; extending
-- one copies it, which over the modules of a graph is quadratic in allocation.
public export data Accumulate = AccumulateNone | AccumulateBoth

-- Where a module sits in the fold's right-to-left `collect`: the terminal (entry)
-- module, or any earlier one.
public export data ModulePlace = LastModule | NotLastModule

-- What a check of one module hands back: the bindings its importers read, [checked],
-- which is what this pass over the module makes, and the module's record, which the
-- drive continues from.
public export data CheckedModule p = CheckedModule {
  bindings : ModuleBindings,
  checked : p,
  ctx : ModuleCtx,
}

-- What `foldModules` and `workModules` take unchanged for every module: the accumulator
-- policy, the per-module worker, the combiner, the base seed rows, and the prelude's export
-- bindings.
--
-- The fold gives each module the seed its imports make (`baseSeed ++ importSeed`): a flat
-- union of every module's names would let one module's `reverse` answer for another's.  The
-- worker is given the record current before the module, the module's id, its seed, the data
-- oracle, the earlier interface declarations and the module's own, and hands back what
-- its importers read.  The combiner folds from the right, and is told which module is the
-- last, the entry.  The fold mints no graph state: a drive's preamble does.
public export data FoldPlan e acc = FoldPlan {
  fpAccumulate : Accumulate,
  fpWorker : ModuleCtx -> String -> ModuleSeed -> OracleAcc -> List Decl -> List Decl -> CheckedModule e,
  fpCollect : ModulePlace -> String -> e -> acc -> acc,
  fpBaseSeed : List (String, Scheme),
  fpCoreV : List (String, ExportBinding),
}
# DESUGAR
(DUse false (UseGroup ("types" "tc_mark_sets") ((mem "ScopeAnswers" true) (mem "PreludeAnswer" false) (mem "driveScopeAnswers" false) (mem "PreludeMarkFacts" true) (mem "MarkSets" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TraceSink" true) (mem "ModuleCtx" true) (mem "GraphCtx" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasOccurrence" false) (mem "AliasDecl" true) (mem "InvocationView" true) (mem "DeclEnvAcc" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ExportBinding" true) (mem "ModuleBindings" true) (mem "ModuleSeed" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" true) (mem "Route" true) (mem "EvVal" true) (mem "EvTable" false) (mem "Decl" true) (mem "TabKey" true) (mem "EffParamTy" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "ModDiags" false) (mem "PubScheme" true) (mem "CompletedMains" false) (mem "TcReport" false) (mem "EntryOutcome" false) (mem "noEntryOutcome" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderTypeTable" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "OracleAcc" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestSelector" false) (mem "ManifestRequest" false) (mem "CapabilityManifest" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "EvIndex" false))))
(DData Public "DriveInputs" () ((variant "DriveInputs" (ConNamed (field "diExecutedMainDriver" (TyApp (TyCon "Option") (TyCon "EntryKey"))) (field "diManifestRequests" (TyApp (TyCon "List") (TyCon "ManifestSelector"))) (field "diStdlibOwned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "diIncrements" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "diFlatEntryIsStdlib" (TyCon "Bool")) (field "diTrace" (TyApp (TyCon "Option") (TyCon "TraceSink"))) (field "diIoJoinGrants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy")))) (field "diProfileName" (TyCon "String")) (field "diPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "diSibling" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "diRejected" (TyApp (TyCon "List") (TyCon "String"))) (field "diAliasOccurrences" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasOccurrence")))) (field "diScopeAnswers" (TyApp (TyCon "Option") (TyCon "ScopeAnswers")))))) ())
(DTypeSig true "drivePrelude" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeAnswer"))))
(DFunDef false "drivePrelude" ((PVar "inputs") (PVar "core")) (EApp (EFieldAccess (EApp (EVar "driveScopeAnswers") (EFieldAccess (EVar "inputs") "diScopeAnswers")) "saPrelude") (EVar "core")))
(DData Public "StepKeys" () ((variant "Recording" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))) (variant "ServingWithin" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (variant "RecordingWithFiles" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingWithTrees" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingForFiles" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingWithValues" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "CompletedMains"))) (variant "ReadOnly" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))) (variant "ReadOnlyTrees" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "DriveArgs" () ((variant "DriveArgs" (ConNamed (field "daInputs" (TyCon "DriveInputs")) (field "daValueMain" (TyCon "Bool")) (field "daExecutes" (TyApp (TyCon "Option") (TyCon "String"))) (field "daPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "daKeyed" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "StepKeys")))) (field "daRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "daCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "daModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DData Public "DriveOutputs" () ((variant "DriveOutputs" (ConNamed (field "doManifestRequests" (TyApp (TyCon "List") (TyCon "ManifestRequest"))) (field "doManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "doEntryOutcome" (TyCon "EntryOutcome")) (field "doHadTypeErrors" (TyCon "Bool")) (field "doHadMatchWarnings" (TyCon "Bool")) (field "doInvocationView" (TyCon "InvocationView")) (field "doGrantsEnabled" (TyCon "Bool")) (field "doEffectDomains" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))) (field "doStickyDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "doIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "doFfiAliases" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (field "doOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "doEffvarNext" (TyCon "Int")) (field "doServed" (TyApp (TyCon "List") (TyCon "String"))) (field "doInitOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "doCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))))))) ())
(DData Public "Driven" ("a") ((variant "Driven" (ConNamed (field "made" (TyVar "a")) (field "report" (TyCon "TcReport")) (field "outputs" (TyCon "DriveOutputs"))))) ())
(DTypeSig true "emptyDriveOutputs" (TyFun (TyCon "Unit") (TyCon "DriveOutputs")))
(DFunDef false "emptyDriveOutputs" (PWild) (ERecordCreate "DriveOutputs" ((fa "doManifestRequests" (EListLit)) (fa "doManifests" (EListLit)) (fa "doEntryOutcome" (EVar "noEntryOutcome")) (fa "doHadTypeErrors" (EVar "False")) (fa "doHadMatchWarnings" (EVar "False")) (fa "doInvocationView" (EApp (EApp (EApp (EVar "InvocationView") (EListLit)) (EListLit)) (EListLit))) (fa "doGrantsEnabled" (EVar "False")) (fa "doEffectDomains" (EListLit)) (fa "doStickyDiags" (EListLit)) (fa "doIfaceExports" (EVar "omEmpty")) (fa "doFfiAliases" (EListLit)) (fa "doOrdIndex" (EVar "omEmpty")) (fa "doEffvarNext" (ELit (LInt 0))) (fa "doServed" (EListLit)) (fa "doInitOrders" (EListLit)) (fa "doCarried" (EVar "omEmpty")))))
(DTypeSig true "withPublishedManifests" (TyFun (TyApp (TyCon "List") (TyCon "ManifestRequest")) (TyFun (TyApp (TyCon "List") (TyCon "CapabilityManifest")) (TyFun (TyCon "DriveOutputs") (TyCon "DriveOutputs")))))
(DFunDef false "withPublishedManifests" ((PVar "requests") (PVar "manifests") (PVar "outputs")) (ERecordUpdate (EVar "outputs") ((fa "doManifestRequests" (EVar "requests")) (fa "doManifests" (EVar "manifests")))))
(DTypeSig true "manifestDriverFor" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "EntryKey")))))
(DFunDef false "manifestDriverFor" (PWild (PCon "Some" (PVar "name"))) (EApp (EVar "Some") (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (EVar "name"))))))
(DFunDef false "manifestDriverFor" ((PVar "inputs") (PCon "None")) (EFieldAccess (EVar "inputs") "diExecutedMainDriver"))
(DData Public "PreludePreamble" () ((variant "PreludePreamble" (ConNamed (field "ppEnvAcc" (TyCon "DeclEnvAcc")) (field "ppMarkFacts" (TyCon "PreludeMarkFacts"))))) ())
(DData Public "GraphOut" () ((variant "GOutDiags" (ConPos)) (variant "GOutTrees" (ConPos))) ())
(DData Public "ModuleServe" ("e") ((variant "ModuleServe" (ConNamed (field "msServed" (TyApp (TyCon "List") (TyCon "String"))) (field "msFrozen" (TyCon "Int")) (field "msStep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "ServeStep") (TyVar "e"))))))))) ())
(DData Public "ServeStep" ("e") ((variant "ServeHit" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyVar "e") (TyApp (TyCon "ModuleServe") (TyVar "e")))) (variant "ServeCheck" (ConPos (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "e"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "e"))) (TyApp (TyCon "ModuleServe") (TyVar "e")))))))))) ())
(DData Public "GraphDrive" () ((variant "GraphDrive" (ConNamed (field "gdPerMod" (TyApp (TyCon "List") (TyCon "ModDiags"))) (field "gdCoreSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "gdCoreContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))) (field "gdCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "gdModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "gdResidual" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "gdEvTable" (TyCon "EvTable")) (field "gdDispositions" (TyCon "DispositionTable")) (field "gdBinders" (TyCon "BinderTypeTable")) (field "gdReport" (TyCon "TcReport")) (field "gdGraph" (TyCon "GraphCtx")) (field "gdOutputs" (TyCon "DriveOutputs"))))) ())
(DData Public "ElabFacts" () ((variant "ElabFacts" (ConNamed (field "efManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "efBinders" (TyCon "BinderTypeTable")) (field "efEntryOutcome" (TyCon "EntryOutcome")) (field "efInitOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig true "elabFactsOf" (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "BinderTypeTable") (TyCon "ElabFacts"))))
(DFunDef false "elabFactsOf" ((PVar "outputs") (PVar "binders")) (ERecordCreate "ElabFacts" ((fa "efManifests" (EFieldAccess (EVar "outputs") "doManifests")) (fa "efBinders" (EVar "binders")) (fa "efEntryOutcome" (EFieldAccess (EVar "outputs") "doEntryOutcome")) (fa "efInitOrders" (EFieldAccess (EVar "outputs") "doInitOrders")))))
(DData Public "ElabResult" () ((variant "ElabResult" (ConNamed (field "erCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "erModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "erPerModule" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))) (field "erResidual" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "erEvidence" (TyCon "EvTable")) (field "erDispositions" (TyCon "DispositionTable")) (field "erFacts" (TyCon "ElabFacts"))))) ())
(DData Public "GraphPreamble" () ((variant "GraphPreamble" (ConNamed (field "gpRuntimeSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "gpCoreSchemes" (TyCon "ModuleBindings")) (field "gpCorePub" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))) (field "gpCoreContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))) (field "gpCoreTree" (TyApp (TyCon "List") (TyCon "Decl"))) (field "gpMarkSets" (TyCon "MarkSets")) (field "gpCoreCtx" (TyCon "ModuleCtx"))))) ())
(DData Public "PassEvidence" () ((variant "PassEvidence" (ConPos (TyCon "EvIndex") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "EvVal")))))) ())
(DData Public "PassMethod" () ((variant "PassMethod" (ConPos (TyCon "String") (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))) ())
(DData Public "Accumulate" () ((variant "AccumulateNone" (ConPos)) (variant "AccumulateBoth" (ConPos))) ())
(DData Public "ModulePlace" () ((variant "LastModule" (ConPos)) (variant "NotLastModule" (ConPos))) ())
(DData Public "CheckedModule" ("p") ((variant "CheckedModule" (ConNamed (field "bindings" (TyCon "ModuleBindings")) (field "checked" (TyVar "p")) (field "ctx" (TyCon "ModuleCtx"))))) ())
(DData Public "FoldPlan" ("e" "acc") ((variant "FoldPlan" (ConNamed (field "fpAccumulate" (TyCon "Accumulate")) (field "fpWorker" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "CheckedModule") (TyVar "e"))))))))) (field "fpCollect" (TyFun (TyCon "ModulePlace") (TyFun (TyCon "String") (TyFun (TyVar "e") (TyFun (TyVar "acc") (TyVar "acc")))))) (field "fpBaseSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "fpCoreV" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))) ())
# MARK
(DUse false (UseGroup ("types" "tc_mark_sets") ((mem "ScopeAnswers" true) (mem "PreludeAnswer" false) (mem "driveScopeAnswers" false) (mem "PreludeMarkFacts" true) (mem "MarkSets" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TraceSink" true) (mem "ModuleCtx" true) (mem "GraphCtx" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasOccurrence" false) (mem "AliasDecl" true) (mem "InvocationView" true) (mem "DeclEnvAcc" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ExportBinding" true) (mem "ModuleBindings" true) (mem "ModuleSeed" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" true) (mem "Route" true) (mem "EvVal" true) (mem "EvTable" false) (mem "Decl" true) (mem "TabKey" true) (mem "EffParamTy" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "ModDiags" false) (mem "PubScheme" true) (mem "CompletedMains" false) (mem "TcReport" false) (mem "EntryOutcome" false) (mem "noEntryOutcome" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderTypeTable" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "OracleAcc" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestSelector" false) (mem "ManifestRequest" false) (mem "CapabilityManifest" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "EvIndex" false))))
(DData Public "DriveInputs" () ((variant "DriveInputs" (ConNamed (field "diExecutedMainDriver" (TyApp (TyCon "Option") (TyCon "EntryKey"))) (field "diManifestRequests" (TyApp (TyCon "List") (TyCon "ManifestSelector"))) (field "diStdlibOwned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "diIncrements" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "diFlatEntryIsStdlib" (TyCon "Bool")) (field "diTrace" (TyApp (TyCon "Option") (TyCon "TraceSink"))) (field "diIoJoinGrants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy")))) (field "diProfileName" (TyCon "String")) (field "diPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "diSibling" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "diRejected" (TyApp (TyCon "List") (TyCon "String"))) (field "diAliasOccurrences" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasOccurrence")))) (field "diScopeAnswers" (TyApp (TyCon "Option") (TyCon "ScopeAnswers")))))) ())
(DTypeSig true "drivePrelude" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeAnswer"))))
(DFunDef false "drivePrelude" ((PVar "inputs") (PVar "core")) (EApp (EFieldAccess (EApp (EVar "driveScopeAnswers") (EFieldAccess (EVar "inputs") "diScopeAnswers")) "saPrelude") (EVar "core")))
(DData Public "StepKeys" () ((variant "Recording" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))) (variant "ServingWithin" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (variant "RecordingWithFiles" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingWithTrees" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingForFiles" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))) (variant "RecordingWithValues" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "CompletedMains"))) (variant "ReadOnly" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))) (variant "ReadOnlyTrees" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "DriveArgs" () ((variant "DriveArgs" (ConNamed (field "daInputs" (TyCon "DriveInputs")) (field "daValueMain" (TyCon "Bool")) (field "daExecutes" (TyApp (TyCon "Option") (TyCon "String"))) (field "daPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "daKeyed" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "StepKeys")))) (field "daRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "daCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "daModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DData Public "DriveOutputs" () ((variant "DriveOutputs" (ConNamed (field "doManifestRequests" (TyApp (TyCon "List") (TyCon "ManifestRequest"))) (field "doManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "doEntryOutcome" (TyCon "EntryOutcome")) (field "doHadTypeErrors" (TyCon "Bool")) (field "doHadMatchWarnings" (TyCon "Bool")) (field "doInvocationView" (TyCon "InvocationView")) (field "doGrantsEnabled" (TyCon "Bool")) (field "doEffectDomains" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))) (field "doStickyDiags" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "doIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "doFfiAliases" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (field "doOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "doEffvarNext" (TyCon "Int")) (field "doServed" (TyApp (TyCon "List") (TyCon "String"))) (field "doInitOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "doCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))))))) ())
(DData Public "Driven" ("a") ((variant "Driven" (ConNamed (field "made" (TyVar "a")) (field "report" (TyCon "TcReport")) (field "outputs" (TyCon "DriveOutputs"))))) ())
(DTypeSig true "emptyDriveOutputs" (TyFun (TyCon "Unit") (TyCon "DriveOutputs")))
(DFunDef false "emptyDriveOutputs" (PWild) (ERecordCreate "DriveOutputs" ((fa "doManifestRequests" (EListLit)) (fa "doManifests" (EListLit)) (fa "doEntryOutcome" (EVar "noEntryOutcome")) (fa "doHadTypeErrors" (EVar "False")) (fa "doHadMatchWarnings" (EVar "False")) (fa "doInvocationView" (EApp (EApp (EApp (EVar "InvocationView") (EListLit)) (EListLit)) (EListLit))) (fa "doGrantsEnabled" (EVar "False")) (fa "doEffectDomains" (EListLit)) (fa "doStickyDiags" (EListLit)) (fa "doIfaceExports" (EVar "omEmpty")) (fa "doFfiAliases" (EListLit)) (fa "doOrdIndex" (EVar "omEmpty")) (fa "doEffvarNext" (ELit (LInt 0))) (fa "doServed" (EListLit)) (fa "doInitOrders" (EListLit)) (fa "doCarried" (EVar "omEmpty")))))
(DTypeSig true "withPublishedManifests" (TyFun (TyApp (TyCon "List") (TyCon "ManifestRequest")) (TyFun (TyApp (TyCon "List") (TyCon "CapabilityManifest")) (TyFun (TyCon "DriveOutputs") (TyCon "DriveOutputs")))))
(DFunDef false "withPublishedManifests" ((PVar "requests") (PVar "manifests") (PVar "outputs")) (ERecordUpdate (EVar "outputs") ((fa "doManifestRequests" (EVar "requests")) (fa "doManifests" (EVar "manifests")))))
(DTypeSig true "manifestDriverFor" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "EntryKey")))))
(DFunDef false "manifestDriverFor" (PWild (PCon "Some" (PVar "name"))) (EApp (EVar "Some") (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (EVar "name"))))))
(DFunDef false "manifestDriverFor" ((PVar "inputs") (PCon "None")) (EFieldAccess (EVar "inputs") "diExecutedMainDriver"))
(DData Public "PreludePreamble" () ((variant "PreludePreamble" (ConNamed (field "ppEnvAcc" (TyCon "DeclEnvAcc")) (field "ppMarkFacts" (TyCon "PreludeMarkFacts"))))) ())
(DData Public "GraphOut" () ((variant "GOutDiags" (ConPos)) (variant "GOutTrees" (ConPos))) ())
(DData Public "ModuleServe" ("e") ((variant "ModuleServe" (ConNamed (field "msServed" (TyApp (TyCon "List") (TyCon "String"))) (field "msFrozen" (TyCon "Int")) (field "msStep" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "ServeStep") (TyVar "e"))))))))) ())
(DData Public "ServeStep" ("e") ((variant "ServeHit" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyVar "e") (TyApp (TyCon "ModuleServe") (TyVar "e")))) (variant "ServeCheck" (ConPos (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "e"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "e"))) (TyApp (TyCon "ModuleServe") (TyVar "e")))))))))) ())
(DData Public "GraphDrive" () ((variant "GraphDrive" (ConNamed (field "gdPerMod" (TyApp (TyCon "List") (TyCon "ModDiags"))) (field "gdCoreSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "gdCoreContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))) (field "gdCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "gdModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "gdResidual" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "gdEvTable" (TyCon "EvTable")) (field "gdDispositions" (TyCon "DispositionTable")) (field "gdBinders" (TyCon "BinderTypeTable")) (field "gdReport" (TyCon "TcReport")) (field "gdGraph" (TyCon "GraphCtx")) (field "gdOutputs" (TyCon "DriveOutputs"))))) ())
(DData Public "ElabFacts" () ((variant "ElabFacts" (ConNamed (field "efManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "efBinders" (TyCon "BinderTypeTable")) (field "efEntryOutcome" (TyCon "EntryOutcome")) (field "efInitOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig true "elabFactsOf" (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "BinderTypeTable") (TyCon "ElabFacts"))))
(DFunDef false "elabFactsOf" ((PVar "outputs") (PVar "binders")) (ERecordCreate "ElabFacts" ((fa "efManifests" (EFieldAccess (EVar "outputs") "doManifests")) (fa "efBinders" (EVar "binders")) (fa "efEntryOutcome" (EFieldAccess (EVar "outputs") "doEntryOutcome")) (fa "efInitOrders" (EFieldAccess (EVar "outputs") "doInitOrders")))))
(DData Public "ElabResult" () ((variant "ElabResult" (ConNamed (field "erCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "erModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "erPerModule" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))) (field "erResidual" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (field "erEvidence" (TyCon "EvTable")) (field "erDispositions" (TyCon "DispositionTable")) (field "erFacts" (TyCon "ElabFacts"))))) ())
(DData Public "GraphPreamble" () ((variant "GraphPreamble" (ConNamed (field "gpRuntimeSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "gpCoreSchemes" (TyCon "ModuleBindings")) (field "gpCorePub" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))) (field "gpCoreContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl")))) (field "gpCoreTree" (TyApp (TyCon "List") (TyCon "Decl"))) (field "gpMarkSets" (TyCon "MarkSets")) (field "gpCoreCtx" (TyCon "ModuleCtx"))))) ())
(DData Public "PassEvidence" () ((variant "PassEvidence" (ConPos (TyCon "EvIndex") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "EvVal")))))) ())
(DData Public "PassMethod" () ((variant "PassMethod" (ConPos (TyCon "String") (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route"))))) ())
(DData Public "Accumulate" () ((variant "AccumulateNone" (ConPos)) (variant "AccumulateBoth" (ConPos))) ())
(DData Public "ModulePlace" () ((variant "LastModule" (ConPos)) (variant "NotLastModule" (ConPos))) ())
(DData Public "CheckedModule" ("p") ((variant "CheckedModule" (ConNamed (field "bindings" (TyCon "ModuleBindings")) (field "checked" (TyVar "p")) (field "ctx" (TyCon "ModuleCtx"))))) ())
(DData Public "FoldPlan" ("e" "acc") ((variant "FoldPlan" (ConNamed (field "fpAccumulate" (TyCon "Accumulate")) (field "fpWorker" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "OracleAcc") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "CheckedModule") (TyVar "e"))))))))) (field "fpCollect" (TyFun (TyCon "ModulePlace") (TyFun (TyCon "String") (TyFun (TyVar "e") (TyFun (TyVar "acc") (TyVar "acc")))))) (field "fpBaseSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "fpCoreV" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))) ())
