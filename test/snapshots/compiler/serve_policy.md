# META
source_lines=752
stages=DESUGAR,MARK
# SOURCE
-- Which modules of a keyed drive are served, checked, recorded, and the per-drive
-- state that decides it.
--
-- The policy reaches the drive's drain and its open-variable test through
-- `ServeOps`, which `typecheck.mdk` builds once; this module imports nothing from it.
import list.{drop, span, take}
import map as M
import string.{lines}
import frontend.visibility.{isSubjectIn, useModuleIds}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omInsert, omLookup, omHasKey
}
import support.util.{
  allList, anyList, dedup, initList, filterList, joinNl, listLen, zipL
}
import types.chain_key.{graphKeyOfRows, interfaceRows, moduleRows}
import types.invocation_basis.{readInvocationView}
import types.module_interface_sexp.{observedIdentity, observedInterfaceText}
import types.module_interface.{
  ModuleKey(..),
  ModuleInterface(..),
  ModuleRows,
  applyModuleInterface,
  applyModuleTrees,
  captureModuleRows,
  freezeModuleInterface,
  freezeModuleTrees,
  freshModuleSerial,
  moduleCacheHit,
  graphRowsOf,
  noteGraphRows,
  moduleInterfaceIdentity,
  privateBindingsOf,
  recordModuleInterface,
}
import types.publish.{
  ModDiags, PubScheme, TcDiag, freezeRows, CompletedMains, emptyCompletedMains,
  completedMain
}
import types.repr.{Mono}
import types.tc_mono.{unquantifiedRowIds}
import types.tc_types.{
  ExportBinding(..), GraphCtx(..), InvocationView, ModuleCtx(..),
  ModuleServe(..), ServeStep(..)
}
export import types.tc_types.{StepKeys(..)}
import types.prelude_interface.{joinKey, thawScheme}
import frontend.ast.{
  Decl, ExternBind(..), ExternDecl, SiblingPair, externBindings, externDecls
}
import frontend.decl_heads.{hasHeadBody}

-- What the policy needs from the typechecker: the drain of the queues a module's
-- check left (its findings attached to the rows so far), the unbound variables
-- of a type, and whether a module's C symbols are its own to claim.
public export data ServeOps = ServeOps {
  soDrain : ModuleCtx -> List ModDiags -> List ModDiags,
  soUnboundIds : Mono -> List Int,
  soClaimSymbols : GraphCtx -> String -> List Decl -> Bool,
}

-- The stdlib modules a drive may take as checked libraries and what their files
-- carry: [slIds] the ids seeded from a fresh file, [slDiags] for each of them the
-- raw-tree diagnostics of its own body, as `interface write` recorded them.
public export data ServedLibraries = ServedLibraries {
  slIds : List String,
  slDiags : OrdMap (List TcDiag),
}

-- Serving nothing: every module is checked.
export
noServedLibraries : ServedLibraries
noServedLibraries = ServedLibraries { slIds = [], slDiags = omEmpty }

-- A diagnostics drive's per-module payload (`graphModuleWorker`): the module's
-- marked tree (empty on a drive that keeps none), its published schemes, its
-- errors and warnings, and its invocation view when it is in the capture set.
public export data DiagsPayload = DiagsPayload {
  dpMarked : List Decl,
  dpSchemes : List (String, PubScheme),
  dpErrs : List TcDiag,
  dpWarns : List TcDiag,
  dpView : Option InvocationView,
}

-- A `DiagsPayload` from its five parts, in field order.
export
diagsPayload : List Decl ->
  List (String, PubScheme) ->
  List TcDiag ->
  List TcDiag ->
  Option InvocationView ->
  DiagsPayload
diagsPayload marked schemes errs warns view = DiagsPayload {
  dpMarked = marked,
  dpSchemes = schemes,
  dpErrs = errs,
  dpWarns = warns,
  dpView = view,
}

-- The serve policy's state: whether the drive serves trees, whether it records,
-- the source keys of the modules still to come, the graph key, the interface rows
-- of the modules so far, the identity of each module so far, the modules checked
-- and not recorded, and the counts `ModuleServe` reports.  [ssExpected] is the
-- identity a store's files expect of each module that has none
-- (`StepKeys.RecordingForFiles`).  [ssKeeps] is whether a
-- module checked is recorded, and [ssWithin] the modules still to come of the graph
-- a `ServingWithin` drive is part of, each one it leaves out with its interface rows.
export data ServeState = ServeState {
  ssOps : ServeOps,
  ssTrees : Bool,
  ssRecords : Bool,
  ssForFiles : Bool,
  ssKeeps : Bool,
  ssWithin : List (String, List String),
  ssReplayTrees : Bool,
  ssSeeded : OrdMap String,
  ssContent : OrdMap String,
  ssExpected : OrdMap String,
  ssCompleted : CompletedMains,
  ssCapture : OrdMap Unit,
  ssKeys : List (Option String),
  ssGraph : String,
  ssIfaces : List String,
  ssIdents : OrdMap String,
  ssUnrecorded : OrdMap Unit,
  ssRows : Int,
  ssFrozen : Int,
  ssServed : List String,
}

-- The policy's start for a drive over [modules] whose chain key and source keys are
-- [keyed]: the graph key of a recording drive is the drive's configuration, the
-- chain key's prelude generation (not its entry or roots), and every module's
-- instance heads (`chainGraphKey`). A module's key adds the
-- interface declarations of the modules before it (`graphPart`).  A read-only
-- drive builds no graph key: what it serves was read from interface files, whose
-- content is a function of the module's import closure.
export
serveStateOf : ServeOps ->
  OrdMap Unit ->
  GraphCtx ->
  List (String, List Decl) ->
  (String, StepKeys) ->
  ServeState
serveStateOf ops capture gctx modules (chain, keys) =
  let (records, replayTrees, seeded, steps) = match keys
    Recording ks => (True, True, omEmpty, ks)
    ServingWithin ks files _ => (True, False, files, ks)
    RecordingWithFiles ks files => (True, False, files, ks)
    RecordingWithValues ks _ => (True, False, omEmpty, ks)
    RecordingWithTrees ks files => (True, True, files, ks)
    RecordingForFiles ks files _ _ => (True, True, files, ks)
    ReadOnly ks => (False, False, omEmpty, ks)
    ReadOnlyTrees ks => (False, True, omEmpty, ks)
  let forFiles = match keys
    RecordingForFiles _ _ _ _ => True
    _ => False
  let content = match keys
    RecordingForFiles _ _ ids _ => ids
    _ => omEmpty
  let expected = match keys
    RecordingForFiles _ _ _ idents => idents
    _ => omEmpty
  let whole = match keys
    ServingWithin _ _ order => Some order
    _ => None
  let keyed = records && anyList isSome steps
  let own =
    if keyed then
      map (m => (fst m, (moduleRows m, interfaceRows (fst m) (snd m)))) modules
    else
      []
  let driven = omFromPairs own omEmpty
  let rowsOf mid = match omLookup mid driven
    Some rows => rows
    None => graphRowsOf mid
  -- A drive that records leaves each module's rows for a later drive of part of
  -- its graph.
  if keyed && isNone whole then noteGraphRows own
  let graphRows = match whole
    Some order => map (mid => fst (rowsOf mid)) order
    None => map (m => fst (snd m)) own
  ServeState {
    ssOps = ops,
    ssTrees = False,
    ssRecords = records,
    ssForFiles = forFiles,
    ssKeeps = isNone whole,
    ssWithin = match whole
      Some order =>
        map
          (mid => (mid, if omHasKey mid driven then [] else snd (rowsOf mid)))
          order
      None => [],
    ssReplayTrees = replayTrees,
    ssSeeded = seeded,
    ssContent = content,
    ssExpected = expected,
    ssCompleted = match keys
      RecordingWithValues _ values => values
      _ => emptyCompletedMains,
    ssCapture = capture,
    ssKeys = steps,
    ssGraph =
      if keyed then
        "\{gctx.config.value.tcKey}\n\{generationLine chain}\n\{graphKeyOfRows graphRows}"
      else
        "",
    ssIfaces = [],
    ssIdents = omEmpty,
    ssUnrecorded = omEmpty,
    ssRows = 0,
    ssFrozen = 0,
    ssServed = [],
  }

-- The chain key's first line, the prelude generation.  The entry is read only once the
-- whole graph is checked, and the roots only choose the file an import resolves to,
-- which a module's source key and its imports' identities already carry.
generationLine : String -> String
generationLine chain = match lines chain
  first :: _ => first
  [] => ""

-- A keyed diagnostics drive's serve policy.  A module before the entry whose
-- `ModuleKey` matches its interface's is served from it.  A miss is checked, and it
-- is left unrecorded when its own check leaves a live root or an exported row open,
-- which a later module is to ground (`ownRootsOpen`, `holdsOpenRow`), or when a module
-- it imports is unrecorded: either could not be replayed without a module outside its
-- interface.  Every other miss records, including one after an unrecorded module,
-- which does not import it.  A recording
-- module is drained at its own end before its row is frozen and its interface taken,
-- so an interface brings no queued goal; the drain is scoped to what the module's
-- own check queued (`recordScoped`).  The key carries each direct import's identity,
-- and an import checked and not recorded has a fresh serial no interface carries, so
-- a change anywhere in a module's import closure re-checks it.  A read-only drive
-- serves the same way and leaves every miss unrecorded.
export
diagsServe : ServeState -> ModuleServe DiagsPayload
diagsServe st = ModuleServe {
  msServed = st.ssServed,
  msFrozen = st.ssFrozen,
  msStep = serveStep st,
}

-- A tree drive can replay dependency bodies or link against modules already
-- compiled. Both return the marked tree of each module they check.
export
treeServe : ServeState -> ModuleServe DiagsPayload
treeServe st = diagsServe { st | ssTrees = True }

serveStep : ServeState ->
  String ->
  List Decl ->
  ModuleCtx ->
  ServeStep DiagsPayload
serveStep reached mid prog prev =
  let st = withinAt reached mid
  let next = { st |
    ssKeys = drop 1 st.ssKeys,
    ssIfaces =
      if st.ssRecords then st.ssIfaces ++ interfaceRows mid prog else [],
    ssRows = st.ssRows + 1,
  }
  match completedMain mid st.ssCompleted
    Some (name, scheme) =>
      let binding = ExportBinding (thawScheme scheme) None False False
      let payload = diagsPayload [] [(name, scheme)] [] [] None
      ServeHit
        [(name, binding)]
        []
        payload
        (diagsServe (servedState next mid ("value " ++ mid)))
    None => serveChecked st mid prog prev next

-- The state at [mid] of a drive over part of a graph: the interface rows of the
-- modules left out before [mid] are among those so far, where a drive of the whole
-- graph has them.
withinAt : ServeState -> String -> ServeState
withinAt st mid = match st.ssWithin
  [] => st
  coming =>
    let (before, rest) = span ((m, _) => m /= mid) coming
    { st |
      ssIfaces = st.ssIfaces ++ flatMap snd before,
      ssWithin = drop 1 rest,
    }

serveChecked : ServeState ->
  String ->
  List Decl ->
  ModuleCtx ->
  ServeState ->
  ServeStep DiagsPayload
serveChecked st mid prog prev next =
  let unrecorded done = (done, diagsServe (unrecordedState next mid))
  -- The refusal of a C symbol another module owns names that module, which the key
  -- does not hold: it is neither served nor recorded.
  -- A module handed on as its heads binds no symbol another module binds
  -- (`symbolSharers`), so its claim holds.
  let heads = anyList hasHeadBody prog
  let alone = st.ssOps.soClaimSymbols prev.mcGraph mid prog
  match if alone then stepSource st prev mid else None
    Some source =>
      let (key, hit) =
        lookupStep st heads prev mid source (dedup (useModuleIds prog))
      match hit
        Some mi =>
          let ((_, (schemes, errs, warns)), own) =
            applyModuleInterface prev.mcGraph (fileServed st mi)
          ServeHit
            own
            (if isSubject prev mid then privateBindingsOf mi else [])
            DiagsPayload {
              dpMarked = servedTrees st prev prog mi,
              dpSchemes = schemes,
              dpErrs = errs,
              dpWarns = warns,
              dpView =
                if omHasKey mid st.ssCapture then
                  Some (readInvocationView mi.miInvocationView)
                else
                  None,
            }
            (diagsServe (servedState next mid (moduleInterfaceIdentity mi)))
        None =>
          let before = captureModuleRows prev.mcGraph
          let mark = queueMarkOf prev.mcGraph
          refuseHeads
            mid
            prog
            (ServeCheck (mctx own private done =>
              if not st.ssRecords
                || not st.ssKeeps
                || anyList
                  (m => omHasKey m st.ssUnrecorded)
                  (map fst key.mkImports)
                || ownRootsOpen st.ssOps mctx.mcGraph mid mark
                || anyList (snd >> holdsOpenRow) own then
                unrecorded done
              else
                recordScoped next key before mctx own private done mark))
    None => refuseHeads mid prog (ServeCheck (_ _ _ done => unrecorded done))

-- Relocated files use their import closure and IO join. Any module the drive
-- checks is recorded under the full graph key, including a subject or capture
-- whose private bindings or invocation view a file cannot supply.
lookupStep : ServeState ->
  Bool ->
  ModuleCtx ->
  String ->
  String ->
  List String ->
  (ModuleKey, Option ModuleInterface)
lookupStep st heads prev mid source imports =
  let lookup =
    policy =>
      let key = ModuleKey {
        mkModule = mid,
        mkSource = source,
        mkImports = importIdentities policy imports,
        mkGraph = graphPart policy prev mid,
      }
      (key, servable st heads (moduleCacheHit key))
  match omLookup mid st.ssSeeded
    Some serial if fileEligible
      st
      prev
      mid => match lookup { st | ssRecords = False }
      (key, Some mi) if moduleInterfaceIdentity mi == serial => (key, Some mi)
      _ => lookup st
    _ => lookup st

-- Each of [imports] with the identity the drive gave it.  A recording drive
-- names every import, the prelude with no identity; a read-only drive names only
-- the modules it stepped before, as an interface file's reader does
-- (`interface_files.seedModuleFiles`): the prelude an interface file was checked
-- against is in the file's key, and whether desugaring names it here is not.
importIdentities : ServeState -> List String -> List (String, String)
importIdentities st imports
  | st.ssRecords = map (m => (m, optionOr "" (omLookup m st.ssIdents))) imports
  | otherwise =
    filterMap (m => map (ident => (m, ident)) (omLookup m st.ssIdents)) imports

-- The source key the next module is looked up under, if any.  A read-only drive
-- serves what interface files hold, which is neither a module's private bindings
-- nor its invocation view: the subject of a test sibling and a module in the
-- capture set are checked.
stepSource : ServeState -> ModuleCtx -> String -> Option String
stepSource st prev mid = match st.ssKeys
  (Some source) :: _ =>
    if st.ssRecords || fileEligible st prev mid then Some source else None
  _ => None

fileEligible : ServeState -> ModuleCtx -> String -> Bool
fileEligible st prev mid =
  fileServable prev.mcGraph.config.value.tcSibling st.ssCapture mid

-- Whether a read-only drive over a graph whose test sibling pairs are [sibling]
-- and whose capture set is [capture] may serve [mid] from the interface file
-- seeded for it: a necessary condition.  A sibling's subject and a module in the
-- capture set are checked, a file holding neither private bindings nor an
-- invocation view; `headedModules` adds the condition on the module's imports.
export
fileServable : List SiblingPair -> OrdMap Unit -> String -> Bool
fileServable sibling capture mid =
  not (isSubjectIn sibling mid || omHasKey mid capture)

-- The modules of [mods] that bind a C symbol another of them binds.  When the
-- other owns the symbol at another signature such a module is checked, for the
-- refusal to be reported (`serveChecked`), so no door hands one on as its
-- heads: a module's heads have nothing to check.
export
symbolSharers : List (String, List Decl) -> OrdMap Unit
symbolSharers mods =
  let bound =
    filterMap
      ((mid, decls) => match flatMap cSymbolsOf (externDecls decls)
        [] => None
        syms => Some (mid, dedup syms))
      mods
  let binders =
    fold
      (seen (_, syms) =>
        fold
          (acc sym => omInsert sym (1 + optionOr 0 (omLookup sym acc)) acc)
          seen
          syms)
      omEmpty
      bound
  omFromNames
    (filterMap
      ((mid, syms) =>
        if anyList (sym => optionOr 0 (omLookup sym binders) > 1) syms then
          Some mid
        else
          None)
      bound)
    omEmpty

cSymbolsOf : ExternDecl -> List String
cSymbolsOf d =
  filterMap
    (b => if b.ebHost == "c" then Some b.ebSymbol else None)
    (externBindings d)

-- The modules of [order] (each module with the modules it imports, imports
-- before importers, the entry last) the drive serves from their files, given
-- [eligible], the modules `fileServable` admits that a file was seeded for.  A
-- module the drive checks gets a fresh identity, which every module importing it
-- carries in its key, so an eligible module is served only when each module of
-- [order] it imports is served.  The entry is checked without consulting this
-- policy and is never in the result.  The door that hands a seeded module on as
-- its declaration heads reads this answer (`driver/interface_files.servedHeads`).
export
headedModules : (String -> Bool) -> List (String, List String) -> OrdMap Unit
headedModules eligible order =
  let loaded = omFromNames (map fst order) omEmpty
  fold
    (done (mid, imports) =>
      if eligible mid
        && allList
          (m => not (omHasKey m loaded) || omHasKey m done)
          imports then
        omInsert mid () done
      else
        done)
    omEmpty
    (initList order)

-- [step], the check of [mid], unless [prog] holds a declaration head
-- (`frontend.decl_heads`): a module handed on without its bodies is one the
-- drive was to serve, and a check of it would judge the replacement bodies.
refuseHeads : String ->
  List Decl ->
  ServeStep DiagsPayload ->
  ServeStep DiagsPayload
refuseHeads mid prog step
  | anyList hasHeadBody prog =
    panic
      "internal error: module `\{mid}` was handed on as its declaration heads, but the drive checks it instead of serving it from its interface file"
  | otherwise = step

-- Whether [mid] is a test subject of the graph [prev] belongs to: a module its
-- sibling sees in the full view, so one whose private bindings the drive keeps.
export
isSubject : ModuleCtx -> String -> Bool
isSubject prev mid = isSubjectIn prev.mcGraph.config.value.tcSibling mid

-- The key's graph part for the module [prev] precedes: the graph key and the
-- interface declarations of the modules before it, whose method names it reads by
-- bare name whether or not it imports their declarer.  A read-only drive's is the
-- drive's IO join alone, rendered as the interface file's section it was read
-- from was stamped (`interface_files.seedModuleFiles`): a module's file content is
-- a function of its import closure and the join it was checked under.  A module
-- compiled at once says so, since its numeric roots were defaulted at its own end.
graphPart : ServeState -> ModuleCtx -> String -> String
graphPart st prev mid
  | not st.ssRecords = joinKey prev.mcGraph.config.value.tcIoJoin
  | st.ssForFiles = "files"
  | otherwise =
    let graph = joinNl (st.ssGraph :: st.ssIfaces)
    let kept = if st.ssTrees then "\{graph}\ntrees" else graph
    if omHasKey mid prev.mcGraph.config.value.tcCompiled then
      "\{kept}\ncompiled"
    else
      kept

-- A drive that replays a body needs its recording to carry the marked tree,
-- unless the module was handed on as its heads ([heads]): it has no body to
-- replay.
servable : ServeState ->
  Bool ->
  Option ModuleInterface ->
  Option ModuleInterface
servable st heads (Some mi)
  | st.ssTrees && st.ssReplayTrees && isNone mi.miTrees && not heads = None
servable _ _ hit = hit

-- A linked dependency contributes no body to lower. Its binder ordinals can
-- belong to another writer and must stay out of the new input's binder table.
-- So do those of a module a drive over trees serves with no tree.
fileServed : ServeState -> ModuleInterface -> ModuleInterface
fileServed st mi
  | st.ssTrees && (not st.ssReplayTrees || isNone mi.miTrees) =
    { mi | miBinders = [] }
  | otherwise = mi

-- The tree a replaying drive hands on for a served module: the stored one, or
-- for a module handed on as its heads with no stored tree those heads, [prog].
-- A head holds what a later stage reads of a module it lowers no body of: its
-- types, its interfaces and its names.
servedTrees : ServeState ->
  ModuleCtx ->
  List Decl ->
  ModuleInterface ->
  List Decl
servedTrees st prev prog mi = match mi.miTrees
  Some trees if st.ssTrees && st.ssReplayTrees =>
    applyModuleTrees prev.mcGraph trees
  None if st.ssTrees && st.ssReplayTrees && anyList hasHeadBody prog => prog
  _ => []

-- A served row extends the frozen prefix when every row before it is frozen.
servedState : ServeState -> String -> String -> ServeState
servedState st mid ident =
  { rowFrozen st mid ident | ssServed = mid :: st.ssServed }

-- [st] with [mid]'s interface identity recorded and its row frozen when every row
-- before it is.
rowFrozen : ServeState -> String -> String -> ServeState
rowFrozen st mid ident = { st |
  ssIdents = omInsert mid ident st.ssIdents,
  ssFrozen = if st.ssFrozen + 1 == st.ssRows then st.ssRows else st.ssFrozen,
}

unrecordedState : ServeState -> String -> ServeState
unrecordedState st mid = { st |
  ssIdents = omInsert mid (intToString (freshModuleSerial ())) st.ssIdents,
  ssUnrecorded = omInsert mid () st.ssUnrecorded,
}

-- The identity the rest of the drive knows the module of [mi] by, [mi] being
-- its interface as its check under [key] left it.  It is the interface's own,
-- unless the check gave errors and the interface without them is the one the
-- store's files were recorded against (`ssExpected`): then it is that one's,
-- so a module that read the same of this one before the errors is served, not
-- checked under them.  What a module checked after an error does otherwise is
-- report less of what follows from one (`tc_diag.typeErrorsArmed`), and a module
-- the store holds was checked over imports with no error, so what its files say
-- follows from none of theirs and a check of it here would say the same.  A
-- drive that knows a module by such an identity ends in that module's errors,
-- and a store keeps no module above one.
knownIdentity : ServeState -> ModuleKey -> ModuleInterface -> String
knownIdentity st key mi =
  let mid = key.mkModule
  match (mi.miSticky, omLookup mid st.ssExpected, omLookup mid st.ssContent)
    (_ :: _, Some expected, Some decls) if observedIdentity
        decls
        (observedInterfaceText { mi | miSticky = [] })
        key.mkImports
      == expected => expected
    _ => moduleInterfaceIdentity mi

-- How much each queue the drain reads held before a module's check, and the next
-- evidence ordinal: what that check queued is the head of each queue (newest first)
-- beyond these lengths.
data QueueMark = QueueMark {
  qmCtxs : Int,
  qmRoots : Int,
  qmNumRoots : Int,
  qmNumGoals : Int,
  qmBinders : Int,
  qmEvidence : Int,
}

queueMarkOf : GraphCtx -> QueueMark
queueMarkOf gctx =
  let g = gctx.graphRun
  QueueMark {
    qmCtxs = listLen g.stampCtxs.value,
    qmRoots = listLen g.liveRoots.value,
    qmNumRoots = listLen g.liveNumRoots.value,
    qmNumGoals = listLen g.liveNumGoals.value,
    qmBinders = listLen g.binderPending.value,
    qmEvidence = g.evCounter.value,
  }

-- Some live root the module's own check queued still has a variable a later module
-- could ground.  In a module compiled at once (`DriveInputs.diCompiled`) a numeric
-- root is not one: the drain that records the module defaults it.
ownRootsOpen : ServeOps -> GraphCtx -> String -> QueueMark -> Bool
ownRootsOpen ops gctx mid mark =
  let g = gctx.graphRun
  let settled =
    if omHasKey mid gctx.config.value.tcCompiled then
      flatMap ops.soUnboundIds (queueNewer mark.qmNumRoots g.liveNumRoots.value)
    else
      []
  anyList
    (m => anyList (i => not (elem i settled)) (ops.soUnboundIds m))
    (queueNewer mark.qmRoots g.liveRoots.value)

-- [binding]'s type holds an effect row no quantifier binds.  The first importer
-- whose uses constrain it solves it for the whole graph
-- (`EffectSolver.closeRootRows`), so its cell must be the one every importer reads.
holdsOpenRow : ExportBinding -> Bool
holdsOpenRow binding =
  anyList
    (scheme => not (M.isEmpty (unquantifiedRowIds scheme)))
    (binding.xbScheme :: toList binding.xbStandalone)

-- The queue's entries from before [n] entries were held, and the [n] newest.
queueOlder : Int -> List a -> List a
queueOlder n xs = drop (listLen xs - n) xs

queueNewer : Int -> List a -> List a
queueNewer n xs = take (listLen xs - n) xs

-- `recordChecked` with the drain scoped to the module's own queue: the entries queued
-- before its check are set aside for the drive's later drains and restored after, and
-- the evidence it minted is judged now and skipped by the later drain, so those
-- drains see what they would have seen had the module not recorded.
recordScoped : ServeState ->
  ModuleKey ->
  ModuleRows ->
  ModuleCtx ->
  List (String, ExportBinding) ->
  List (String, ExportBinding) ->
  List (String, DiagsPayload) ->
  QueueMark ->
  (List (String, DiagsPayload), ModuleServe DiagsPayload)
recordScoped st key before mctx own private done mark =
  let g = mctx.mcGraph.graphRun
  let mid = key.mkModule
  let ctxs = queueOlder mark.qmCtxs g.stampCtxs.value
  let roots = queueOlder mark.qmRoots g.liveRoots.value
  let numRoots = queueOlder mark.qmNumRoots g.liveNumRoots.value
  let numGoals = queueOlder mark.qmNumGoals g.liveNumGoals.value
  let binders = queueOlder mark.qmBinders g.binderPending.value
  let goals = filterList (lg => lg.lgModule /= mid) g.liveGoals.value
  let judged = g.evJudged.value
  let from = max judged mark.qmEvidence
  g.stampCtxs := queueNewer mark.qmCtxs g.stampCtxs.value
  g.liveRoots := queueNewer mark.qmRoots g.liveRoots.value
  g.liveNumRoots := queueNewer mark.qmNumRoots g.liveNumRoots.value
  g.liveNumGoals := queueNewer mark.qmNumGoals g.liveNumGoals.value
  g.binderPending := queueNewer mark.qmBinders g.binderPending.value
  g.liveGoals := filterList (lg => lg.lgModule == mid) g.liveGoals.value
  g.evJudged := from
  let result = recordChecked st key before mctx own private done
  g.evScopedJudged := (from, g.evCounter.value) :: g.evScopedJudged.value
  g.evJudged := judged
  g.stampCtxs := g.stampCtxs.value ++ ctxs
  g.liveRoots := g.liveRoots.value ++ roots
  g.liveNumRoots := g.liveNumRoots.value ++ numRoots
  g.liveNumGoals := g.liveNumGoals.value ++ numGoals
  g.binderPending := g.binderPending.value ++ binders
  g.liveGoals := g.liveGoals.value ++ goals
  result

-- A checked module's record: drain what it queued, attach the drain's findings to
-- the rows so far (whose errors decide which live findings stay), freeze its row and
-- record its interface.  [done] is the payloads so far, this module's first.
recordChecked : ServeState ->
  ModuleKey ->
  ModuleRows ->
  ModuleCtx ->
  List (String, ExportBinding) ->
  List (String, ExportBinding) ->
  List (String, DiagsPayload) ->
  (List (String, DiagsPayload), ModuleServe DiagsPayload)
recordChecked st key before mctx own private done =
  let drained = withModDiags (st.ssOps.soDrain mctx) done
  match drained
    [] => (drained, diagsServe st)
    (mid, payload) :: older =>
      let published = freezeRows payload.dpSchemes
      let trees =
        if st.ssTrees && st.ssReplayTrees then
          Some (freezeModuleTrees mid payload.dpMarked published before mctx)
        else
          None
      let frozen =
        freezeModuleInterface
          key
          (freshModuleSerial ())
          (mid, (published, payload.dpErrs, payload.dpWarns))
          own
          private
          before
          mctx
          trees
          (not st.ssForFiles || omHasKey mid st.ssCapture)
      let mi = { frozen |
        miContent = match omLookup mid st.ssContent
          Some decls =>
            observedIdentity decls (observedInterfaceText frozen) key.mkImports
          None => "",
      }
      recordModuleInterface mi
      (
        (
            mid,
            { payload |
              dpSchemes = published,
              dpView =
                if omHasKey mid st.ssCapture then
                  Some (readInvocationView mi.miInvocationView)
                else
                  None,
            },
          )
          :: older,
        diagsServe (rowFrozen st mid (knownIdentity st key mi)),
      )

-- [f] over the diagnostics rows of [done], each payload keeping its marked tree.
-- [f] keeps every row in place.
withModDiags : (List ModDiags -> List ModDiags) ->
  List (String, DiagsPayload) ->
  List (String, DiagsPayload)
withModDiags f done = map withMarked (zipL done (f (map payloadRow done)))

payloadRow : (String, DiagsPayload) -> ModDiags
payloadRow (mid, p) = (mid, (p.dpSchemes, p.dpErrs, p.dpWarns))

withMarked : ((String, DiagsPayload), ModDiags) -> (String, DiagsPayload)
withMarked ((mid, p), (_, (schemes, errs, warns))) =
  (mid, { p | dpSchemes = schemes, dpErrs = errs, dpWarns = warns })
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "span" false) (mem "take" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "isSubjectIn" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedup" false) (mem "initList" false) (mem "filterList" false) (mem "joinNl" false) (mem "listLen" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "chain_key") ((mem "graphKeyOfRows" false) (mem "interfaceRows" false) (mem "moduleRows" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "readInvocationView" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "observedIdentity" false) (mem "observedInterfaceText" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "ModuleKey" true) (mem "ModuleInterface" true) (mem "ModuleRows" false) (mem "applyModuleInterface" false) (mem "applyModuleTrees" false) (mem "captureModuleRows" false) (mem "freezeModuleInterface" false) (mem "freezeModuleTrees" false) (mem "freshModuleSerial" false) (mem "moduleCacheHit" false) (mem "graphRowsOf" false) (mem "noteGraphRows" false) (mem "moduleInterfaceIdentity" false) (mem "privateBindingsOf" false) (mem "recordModuleInterface" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" false) (mem "PubScheme" false) (mem "TcDiag" false) (mem "freezeRows" false) (mem "CompletedMains" false) (mem "emptyCompletedMains" false) (mem "completedMain" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "unquantifiedRowIds" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ExportBinding" true) (mem "GraphCtx" true) (mem "InvocationView" false) (mem "ModuleCtx" true) (mem "ModuleServe" true) (mem "ServeStep" true))))
(DUse true (UseGroup ("types" "tc_types") ((mem "StepKeys" true))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "joinKey" false) (mem "thawScheme" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "ExternBind" true) (mem "ExternDecl" false) (mem "SiblingPair" false) (mem "externBindings" false) (mem "externDecls" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DData Public "ServeOps" () ((variant "ServeOps" (ConNamed (field "soDrain" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ModDiags")) (TyApp (TyCon "List") (TyCon "ModDiags"))))) (field "soUnboundIds" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))) (field "soClaimSymbols" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))))))) ())
(DData Public "ServedLibraries" () ((variant "ServedLibraries" (ConNamed (field "slIds" (TyApp (TyCon "List") (TyCon "String"))) (field "slDiags" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))))))) ())
(DTypeSig true "noServedLibraries" (TyCon "ServedLibraries"))
(DFunDef false "noServedLibraries" () (ERecordCreate "ServedLibraries" ((fa "slIds" (EListLit)) (fa "slDiags" (EVar "omEmpty")))))
(DData Public "DiagsPayload" () ((variant "DiagsPayload" (ConNamed (field "dpMarked" (TyApp (TyCon "List") (TyCon "Decl"))) (field "dpSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "dpErrs" (TyApp (TyCon "List") (TyCon "TcDiag"))) (field "dpWarns" (TyApp (TyCon "List") (TyCon "TcDiag"))) (field "dpView" (TyApp (TyCon "Option") (TyCon "InvocationView")))))) ())
(DTypeSig true "diagsPayload" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "Option") (TyCon "InvocationView")) (TyCon "DiagsPayload")))))))
(DFunDef false "diagsPayload" ((PVar "marked") (PVar "schemes") (PVar "errs") (PVar "warns") (PVar "view")) (ERecordCreate "DiagsPayload" ((fa "dpMarked" (EVar "marked")) (fa "dpSchemes" (EVar "schemes")) (fa "dpErrs" (EVar "errs")) (fa "dpWarns" (EVar "warns")) (fa "dpView" (EVar "view")))))
(DData Abstract "ServeState" () ((variant "ServeState" (ConNamed (field "ssOps" (TyCon "ServeOps")) (field "ssTrees" (TyCon "Bool")) (field "ssRecords" (TyCon "Bool")) (field "ssForFiles" (TyCon "Bool")) (field "ssKeeps" (TyCon "Bool")) (field "ssWithin" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "ssReplayTrees" (TyCon "Bool")) (field "ssSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "ssContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "ssExpected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "ssCompleted" (TyCon "CompletedMains")) (field "ssCapture" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ssKeys" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))) (field "ssGraph" (TyCon "String")) (field "ssIfaces" (TyApp (TyCon "List") (TyCon "String"))) (field "ssIdents" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "ssUnrecorded" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ssRows" (TyCon "Int")) (field "ssFrozen" (TyCon "Int")) (field "ssServed" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "serveStateOf" (TyFun (TyCon "ServeOps") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyTuple (TyCon "String") (TyCon "StepKeys")) (TyCon "ServeState")))))))
(DFunDef false "serveStateOf" ((PVar "ops") (PVar "capture") (PVar "gctx") (PVar "modules") (PTuple (PVar "chain") (PVar "keys"))) (EBlock (DoLet false false (PTuple (PVar "records") (PVar "replayTrees") (PVar "seeded") (PVar "steps")) (EMatch (EVar "keys") (arm (PCon "Recording" (PVar "ks")) () (ETuple (EVar "True") (EVar "True") (EVar "omEmpty") (EVar "ks"))) (arm (PCon "ServingWithin" (PVar "ks") (PVar "files") PWild) () (ETuple (EVar "True") (EVar "False") (EVar "files") (EVar "ks"))) (arm (PCon "RecordingWithFiles" (PVar "ks") (PVar "files")) () (ETuple (EVar "True") (EVar "False") (EVar "files") (EVar "ks"))) (arm (PCon "RecordingWithValues" (PVar "ks") PWild) () (ETuple (EVar "True") (EVar "False") (EVar "omEmpty") (EVar "ks"))) (arm (PCon "RecordingWithTrees" (PVar "ks") (PVar "files")) () (ETuple (EVar "True") (EVar "True") (EVar "files") (EVar "ks"))) (arm (PCon "RecordingForFiles" (PVar "ks") (PVar "files") PWild PWild) () (ETuple (EVar "True") (EVar "True") (EVar "files") (EVar "ks"))) (arm (PCon "ReadOnly" (PVar "ks")) () (ETuple (EVar "False") (EVar "False") (EVar "omEmpty") (EVar "ks"))) (arm (PCon "ReadOnlyTrees" (PVar "ks")) () (ETuple (EVar "False") (EVar "True") (EVar "omEmpty") (EVar "ks"))))) (DoLet false false (PVar "forFiles") (EMatch (EVar "keys") (arm (PCon "RecordingForFiles" PWild PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False")))) (DoLet false false (PVar "content") (EMatch (EVar "keys") (arm (PCon "RecordingForFiles" PWild PWild (PVar "ids") PWild) () (EVar "ids")) (arm PWild () (EVar "omEmpty")))) (DoLet false false (PVar "expected") (EMatch (EVar "keys") (arm (PCon "RecordingForFiles" PWild PWild PWild (PVar "idents")) () (EVar "idents")) (arm PWild () (EVar "omEmpty")))) (DoLet false false (PVar "whole") (EMatch (EVar "keys") (arm (PCon "ServingWithin" PWild PWild (PVar "order")) () (EApp (EVar "Some") (EVar "order"))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "keyed") (EBinOp "&&" (EVar "records") (EApp (EApp (EVar "anyList") (EVar "isSome")) (EVar "steps")))) (DoLet false false (PVar "own") (EIf (EVar "keyed") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "fst") (EVar "m")) (ETuple (EApp (EVar "moduleRows") (EVar "m")) (EApp (EApp (EVar "interfaceRows") (EApp (EVar "fst") (EVar "m"))) (EApp (EVar "snd") (EVar "m"))))))) (EVar "modules")) (EListLit))) (DoLet false false (PVar "driven") (EApp (EApp (EVar "omFromPairs") (EVar "own")) (EVar "omEmpty"))) (DoLet false true (PVar "rowsOf") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "driven")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EApp (EVar "graphRowsOf") (EVar "mid")))))) (DoExpr (EIf (EBinOp "&&" (EVar "keyed") (EApp (EVar "isNone") (EVar "whole"))) (EApp (EVar "noteGraphRows") (EVar "own")) (ELit LUnit))) (DoLet false false (PVar "graphRows") (EMatch (EVar "whole") (arm (PCon "Some" (PVar "order")) () (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (EApp (EVar "fst") (EApp (EVar "rowsOf") (EVar "mid"))))) (EVar "order"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "m"))))) (EVar "own"))))) (DoExpr (ERecordCreate "ServeState" ((fa "ssOps" (EVar "ops")) (fa "ssTrees" (EVar "False")) (fa "ssRecords" (EVar "records")) (fa "ssForFiles" (EVar "forFiles")) (fa "ssKeeps" (EApp (EVar "isNone") (EVar "whole"))) (fa "ssWithin" (EMatch (EVar "whole") (arm (PCon "Some" (PVar "order")) () (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (ETuple (EVar "mid") (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "driven")) (EListLit) (EApp (EVar "snd") (EApp (EVar "rowsOf") (EVar "mid"))))))) (EVar "order"))) (arm (PCon "None") () (EListLit)))) (fa "ssReplayTrees" (EVar "replayTrees")) (fa "ssSeeded" (EVar "seeded")) (fa "ssContent" (EVar "content")) (fa "ssExpected" (EVar "expected")) (fa "ssCompleted" (EMatch (EVar "keys") (arm (PCon "RecordingWithValues" PWild (PVar "values")) () (EVar "values")) (arm PWild () (EVar "emptyCompletedMains")))) (fa "ssCapture" (EVar "capture")) (fa "ssKeys" (EVar "steps")) (fa "ssGraph" (EIf (EVar "keyed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcKey"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "generationLine") (EVar "chain")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "graphKeyOfRows") (EVar "graphRows")))) (ELit (LString ""))) (ELit (LString "")))) (fa "ssIfaces" (EListLit)) (fa "ssIdents" (EVar "omEmpty")) (fa "ssUnrecorded" (EVar "omEmpty")) (fa "ssRows" (ELit (LInt 0))) (fa "ssFrozen" (ELit (LInt 0))) (fa "ssServed" (EListLit)))))))
(DTypeSig false "generationLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "generationLine" ((PVar "chain")) (EMatch (EApp (EVar "lines") (EVar "chain")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
(DTypeSig true "diagsServe" (TyFun (TyCon "ServeState") (TyApp (TyCon "ModuleServe") (TyCon "DiagsPayload"))))
(DFunDef false "diagsServe" ((PVar "st")) (ERecordCreate "ModuleServe" ((fa "msServed" (EFieldAccess (EVar "st") "ssServed")) (fa "msFrozen" (EFieldAccess (EVar "st") "ssFrozen")) (fa "msStep" (EApp (EVar "serveStep") (EVar "st"))))))
(DTypeSig true "treeServe" (TyFun (TyCon "ServeState") (TyApp (TyCon "ModuleServe") (TyCon "DiagsPayload"))))
(DFunDef false "treeServe" ((PVar "st")) (EApp (EVar "diagsServe") (ERecordUpdate (EVar "st") ((fa "ssTrees" (EVar "True"))))))
(DTypeSig false "serveStep" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "ServeStep") (TyCon "DiagsPayload")))))))
(DFunDef false "serveStep" ((PVar "reached") (PVar "mid") (PVar "prog") (PVar "prev")) (EBlock (DoLet false false (PVar "st") (EApp (EApp (EVar "withinAt") (EVar "reached")) (EVar "mid"))) (DoLet false false (PVar "next") (ERecordUpdate (EVar "st") ((fa "ssKeys" (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EFieldAccess (EVar "st") "ssKeys"))) (fa "ssIfaces" (EIf (EFieldAccess (EVar "st") "ssRecords") (EBinOp "++" (EFieldAccess (EVar "st") "ssIfaces") (EApp (EApp (EVar "interfaceRows") (EVar "mid")) (EVar "prog"))) (EListLit))) (fa "ssRows" (EBinOp "+" (EFieldAccess (EVar "st") "ssRows") (ELit (LInt 1))))))) (DoExpr (EMatch (EApp (EApp (EVar "completedMain") (EVar "mid")) (EFieldAccess (EVar "st") "ssCompleted")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "scheme"))) () (EBlock (DoLet false false (PVar "binding") (EApp (EApp (EApp (EApp (EVar "ExportBinding") (EApp (EVar "thawScheme") (EVar "scheme"))) (EVar "None")) (EVar "False")) (EVar "False"))) (DoLet false false (PVar "payload") (EApp (EApp (EApp (EApp (EApp (EVar "diagsPayload") (EListLit)) (EListLit (ETuple (EVar "name") (EVar "scheme")))) (EListLit)) (EListLit)) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ServeHit") (EListLit (ETuple (EVar "name") (EVar "binding")))) (EListLit)) (EVar "payload")) (EApp (EVar "diagsServe") (EApp (EApp (EApp (EVar "servedState") (EVar "next")) (EVar "mid")) (EBinOp "++" (ELit (LString "value ")) (EVar "mid")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "serveChecked") (EVar "st")) (EVar "mid")) (EVar "prog")) (EVar "prev")) (EVar "next")))))))
(DTypeSig false "withinAt" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyCon "ServeState"))))
(DFunDef false "withinAt" ((PVar "st") (PVar "mid")) (EMatch (EFieldAccess (EVar "st") "ssWithin") (arm (PList) () (EVar "st")) (arm (PVar "coming") () (EBlock (DoLet false false (PTuple (PVar "before") (PVar "rest")) (EApp (EApp (EVar "span") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "/=" (EVar "m") (EVar "mid")))) (EVar "coming"))) (DoExpr (ERecordUpdate (EVar "st") ((fa "ssIfaces" (EBinOp "++" (EFieldAccess (EVar "st") "ssIfaces") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "before")))) (fa "ssWithin" (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "rest"))))))))))
(DTypeSig false "serveChecked" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ServeState") (TyApp (TyCon "ServeStep") (TyCon "DiagsPayload"))))))))
(DFunDef false "serveChecked" ((PVar "st") (PVar "mid") (PVar "prog") (PVar "prev") (PVar "next")) (EBlock (DoLet false true (PVar "unrecorded") (ELam ((PVar "done")) (ETuple (EVar "done") (EApp (EVar "diagsServe") (EApp (EApp (EVar "unrecordedState") (EVar "next")) (EVar "mid")))))) (DoLet false false (PVar "heads") (EApp (EApp (EVar "anyList") (EVar "hasHeadBody")) (EVar "prog"))) (DoLet false false (PVar "alone") (EApp (EApp (EApp (EFieldAccess (EFieldAccess (EVar "st") "ssOps") "soClaimSymbols") (EFieldAccess (EVar "prev") "mcGraph")) (EVar "mid")) (EVar "prog"))) (DoExpr (EMatch (EIf (EVar "alone") (EApp (EApp (EApp (EVar "stepSource") (EVar "st")) (EVar "prev")) (EVar "mid")) (EVar "None")) (arm (PCon "Some" (PVar "source")) () (EBlock (DoLet false false (PTuple (PVar "key") (PVar "hit")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lookupStep") (EVar "st")) (EVar "heads")) (EVar "prev")) (EVar "mid")) (EVar "source")) (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "prog"))))) (DoExpr (EMatch (EVar "hit") (arm (PCon "Some" (PVar "mi")) () (EBlock (DoLet false false (PTuple (PTuple PWild (PTuple (PVar "schemes") (PVar "errs") (PVar "warns"))) (PVar "own")) (EApp (EApp (EVar "applyModuleInterface") (EFieldAccess (EVar "prev") "mcGraph")) (EApp (EApp (EVar "fileServed") (EVar "st")) (EVar "mi")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ServeHit") (EVar "own")) (EIf (EApp (EApp (EVar "isSubject") (EVar "prev")) (EVar "mid")) (EApp (EVar "privateBindingsOf") (EVar "mi")) (EListLit))) (ERecordCreate "DiagsPayload" ((fa "dpMarked" (EApp (EApp (EApp (EApp (EVar "servedTrees") (EVar "st")) (EVar "prev")) (EVar "prog")) (EVar "mi"))) (fa "dpSchemes" (EVar "schemes")) (fa "dpErrs" (EVar "errs")) (fa "dpWarns" (EVar "warns")) (fa "dpView" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "st") "ssCapture")) (EApp (EVar "Some") (EApp (EVar "readInvocationView") (EFieldAccess (EVar "mi") "miInvocationView"))) (EVar "None")))))) (EApp (EVar "diagsServe") (EApp (EApp (EApp (EVar "servedState") (EVar "next")) (EVar "mid")) (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "before") (EApp (EVar "captureModuleRows") (EFieldAccess (EVar "prev") "mcGraph"))) (DoLet false false (PVar "mark") (EApp (EVar "queueMarkOf") (EFieldAccess (EVar "prev") "mcGraph"))) (DoExpr (EApp (EApp (EApp (EVar "refuseHeads") (EVar "mid")) (EVar "prog")) (EApp (EVar "ServeCheck") (ELam ((PVar "mctx") (PVar "own") (PVar "private") (PVar "done")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "st") "ssRecords")) (EApp (EVar "not") (EFieldAccess (EVar "st") "ssKeeps"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EVar "st") "ssUnrecorded")))) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "key") "mkImports")))) (EApp (EApp (EApp (EApp (EVar "ownRootsOpen") (EFieldAccess (EVar "st") "ssOps")) (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")) (EVar "mark"))) (EApp (EApp (EVar "anyList") (EBinOp ">>" (EVar "snd") (EVar "holdsOpenRow"))) (EVar "own"))) (EApp (EVar "unrecorded") (EVar "done")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordScoped") (EVar "next")) (EVar "key")) (EVar "before")) (EVar "mctx")) (EVar "own")) (EVar "private")) (EVar "done")) (EVar "mark"))))))))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuseHeads") (EVar "mid")) (EVar "prog")) (EApp (EVar "ServeCheck") (ELam (PWild PWild PWild (PVar "done")) (EApp (EVar "unrecorded") (EVar "done"))))))))))
(DTypeSig false "lookupStep" (TyFun (TyCon "ServeState") (TyFun (TyCon "Bool") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "ModuleKey") (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))))))))
(DFunDef false "lookupStep" ((PVar "st") (PVar "heads") (PVar "prev") (PVar "mid") (PVar "source") (PVar "imports")) (EBlock (DoLet false false (PVar "lookup") (ELam ((PVar "policy")) (EBlock (DoLet false false (PVar "key") (ERecordCreate "ModuleKey" ((fa "mkModule" (EVar "mid")) (fa "mkSource" (EVar "source")) (fa "mkImports" (EApp (EApp (EVar "importIdentities") (EVar "policy")) (EVar "imports"))) (fa "mkGraph" (EApp (EApp (EApp (EVar "graphPart") (EVar "policy")) (EVar "prev")) (EVar "mid")))))) (DoExpr (ETuple (EVar "key") (EApp (EApp (EApp (EVar "servable") (EVar "st")) (EVar "heads")) (EApp (EVar "moduleCacheHit") (EVar "key")))))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "st") "ssSeeded")) (arm (PCon "Some" (PVar "serial")) ((GBool (EApp (EApp (EApp (EVar "fileEligible") (EVar "st")) (EVar "prev")) (EVar "mid")))) (EMatch (EApp (EVar "lookup") (ERecordUpdate (EVar "st") ((fa "ssRecords" (EVar "False"))))) (arm (PTuple (PVar "key") (PCon "Some" (PVar "mi"))) ((GBool (EBinOp "==" (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")) (EVar "serial")))) (ETuple (EVar "key") (EApp (EVar "Some") (EVar "mi")))) (arm PWild () (EApp (EVar "lookup") (EVar "st"))))) (arm PWild () (EApp (EVar "lookup") (EVar "st")))))))
(DTypeSig false "importIdentities" (TyFun (TyCon "ServeState") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "importIdentities" ((PVar "st") (PVar "imports")) (EIf (EFieldAccess (EVar "st") "ssRecords") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EVar "st") "ssIdents")))))) (EVar "imports")) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "ident")) (ETuple (EVar "m") (EVar "ident")))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EVar "st") "ssIdents"))))) (EVar "imports")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "stepSource" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "stepSource" ((PVar "st") (PVar "prev") (PVar "mid")) (EMatch (EFieldAccess (EVar "st") "ssKeys") (arm (PCons (PCon "Some" (PVar "source")) PWild) () (EIf (EBinOp "||" (EFieldAccess (EVar "st") "ssRecords") (EApp (EApp (EApp (EVar "fileEligible") (EVar "st")) (EVar "prev")) (EVar "mid"))) (EApp (EVar "Some") (EVar "source")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "fileEligible" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fileEligible" ((PVar "st") (PVar "prev") (PVar "mid")) (EApp (EApp (EApp (EVar "fileServable") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcSibling")) (EFieldAccess (EVar "st") "ssCapture")) (EVar "mid")))
(DTypeSig true "fileServable" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fileServable" ((PVar "sibling") (PVar "capture") (PVar "mid")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "isSubjectIn") (EVar "sibling")) (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "capture")))))
(DTypeSig true "symbolSharers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "symbolSharers" ((PVar "mods")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EMatch (EApp (EApp (EVar "flatMap") (EVar "cSymbolsOf")) (EApp (EVar "externDecls") (EVar "decls"))) (arm (PList) () (EVar "None")) (arm (PVar "syms") () (EApp (EVar "Some") (ETuple (EVar "mid") (EApp (EVar "dedup") (EVar "syms")))))))) (EVar "mods"))) (DoLet false false (PVar "binders") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "seen") (PTuple PWild (PVar "syms"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "sym")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "sym")) (EVar "acc"))))) (EVar "acc")))) (EVar "seen")) (EVar "syms")))) (EVar "omEmpty")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "syms"))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "sym")) (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "sym")) (EVar "binders"))) (ELit (LInt 1))))) (EVar "syms")) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "bound"))) (EVar "omEmpty")))))
(DTypeSig false "cSymbolsOf" (TyFun (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cSymbolsOf" ((PVar "d")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "ebHost") (ELit (LString "c"))) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebSymbol")) (EVar "None")))) (EApp (EVar "externBindings") (EVar "d"))))
(DTypeSig true "headedModules" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "headedModules" ((PVar "eligible") (PVar "order")) (EBlock (DoLet false false (PVar "loaded") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "order"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "done") (PTuple (PVar "mid") (PVar "imports"))) (EIf (EBinOp "&&" (EApp (EVar "eligible") (EVar "mid")) (EApp (EApp (EVar "allList") (ELam ((PVar "m")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "loaded"))) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "done"))))) (EVar "imports"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "done")) (EVar "done")))) (EVar "omEmpty")) (EApp (EVar "initList") (EVar "order"))))))
(DTypeSig false "refuseHeads" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "ServeStep") (TyCon "DiagsPayload")) (TyApp (TyCon "ServeStep") (TyCon "DiagsPayload"))))))
(DFunDef false "refuseHeads" ((PVar "mid") (PVar "prog") (PVar "step")) (EIf (EApp (EApp (EVar "anyList") (EVar "hasHeadBody")) (EVar "prog")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: module `")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` was handed on as its declaration heads, but the drive checks it instead of serving it from its interface file")))) (EIf (EVar "otherwise") (EVar "step") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "isSubject" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isSubject" ((PVar "prev") (PVar "mid")) (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcSibling")) (EVar "mid")))
(DTypeSig false "graphPart" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "graphPart" ((PVar "st") (PVar "prev") (PVar "mid")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "st") "ssRecords")) (EApp (EVar "joinKey") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcIoJoin")) (EIf (EFieldAccess (EVar "st") "ssForFiles") (ELit (LString "files")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "graph") (EApp (EVar "joinNl") (EBinOp "::" (EFieldAccess (EVar "st") "ssGraph") (EFieldAccess (EVar "st") "ssIfaces")))) (DoLet false false (PVar "kept") (EIf (EFieldAccess (EVar "st") "ssTrees") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "graph"))) (ELit (LString "\ntrees"))) (EVar "graph"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcCompiled")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kept"))) (ELit (LString "\ncompiled"))) (EVar "kept")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "servable" (TyFun (TyCon "ServeState") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "ModuleInterface")) (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))))
(DFunDef false "servable" ((PVar "st") (PVar "heads") (PCon "Some" (PVar "mi"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EFieldAccess (EVar "st") "ssReplayTrees")) (EApp (EVar "isNone") (EFieldAccess (EVar "mi") "miTrees"))) (EApp (EVar "not") (EVar "heads"))) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "servable" (PWild PWild (PVar "hit")) (EVar "hit"))
(DTypeSig false "fileServed" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleInterface") (TyCon "ModuleInterface"))))
(DFunDef false "fileServed" ((PVar "st") (PVar "mi")) (EIf (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "st") "ssReplayTrees")) (EApp (EVar "isNone") (EFieldAccess (EVar "mi") "miTrees")))) (ERecordUpdate (EVar "mi") ((fa "miBinders" (EListLit)))) (EIf (EVar "otherwise") (EVar "mi") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "servedTrees" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "servedTrees" ((PVar "st") (PVar "prev") (PVar "prog") (PVar "mi")) (EMatch (EFieldAccess (EVar "mi") "miTrees") (arm (PCon "Some" (PVar "trees")) ((GBool (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EFieldAccess (EVar "st") "ssReplayTrees")))) (EApp (EApp (EVar "applyModuleTrees") (EFieldAccess (EVar "prev") "mcGraph")) (EVar "trees"))) (arm (PCon "None") ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EFieldAccess (EVar "st") "ssReplayTrees")) (EApp (EApp (EVar "anyList") (EVar "hasHeadBody")) (EVar "prog"))))) (EVar "prog")) (arm PWild () (EListLit))))
(DTypeSig false "servedState" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ServeState")))))
(DFunDef false "servedState" ((PVar "st") (PVar "mid") (PVar "ident")) (ERecordUpdate (EApp (EApp (EApp (EVar "rowFrozen") (EVar "st")) (EVar "mid")) (EVar "ident")) ((fa "ssServed" (EBinOp "::" (EVar "mid") (EFieldAccess (EVar "st") "ssServed"))))))
(DTypeSig false "rowFrozen" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ServeState")))))
(DFunDef false "rowFrozen" ((PVar "st") (PVar "mid") (PVar "ident")) (ERecordUpdate (EVar "st") ((fa "ssIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "ident")) (EFieldAccess (EVar "st") "ssIdents"))) (fa "ssFrozen" (EIf (EBinOp "==" (EBinOp "+" (EFieldAccess (EVar "st") "ssFrozen") (ELit (LInt 1))) (EFieldAccess (EVar "st") "ssRows")) (EFieldAccess (EVar "st") "ssRows") (EFieldAccess (EVar "st") "ssFrozen"))))))
(DTypeSig false "unrecordedState" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyCon "ServeState"))))
(DFunDef false "unrecordedState" ((PVar "st") (PVar "mid")) (ERecordUpdate (EVar "st") ((fa "ssIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit)))) (EFieldAccess (EVar "st") "ssIdents"))) (fa "ssUnrecorded" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EFieldAccess (EVar "st") "ssUnrecorded"))))))
(DTypeSig false "knownIdentity" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleKey") (TyFun (TyCon "ModuleInterface") (TyCon "String")))))
(DFunDef false "knownIdentity" ((PVar "st") (PVar "key") (PVar "mi")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EVar "key") "mkModule")) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "mi") "miSticky") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "st") "ssExpected")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "st") "ssContent"))) (arm (PTuple (PCons PWild PWild) (PCon "Some" (PVar "expected")) (PCon "Some" (PVar "decls"))) ((GBool (EBinOp "==" (EApp (EApp (EApp (EVar "observedIdentity") (EVar "decls")) (EApp (EVar "observedInterfaceText") (ERecordUpdate (EVar "mi") ((fa "miSticky" (EListLit)))))) (EFieldAccess (EVar "key") "mkImports")) (EVar "expected")))) (EVar "expected")) (arm PWild () (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))))))
(DData Private "QueueMark" () ((variant "QueueMark" (ConNamed (field "qmCtxs" (TyCon "Int")) (field "qmRoots" (TyCon "Int")) (field "qmNumRoots" (TyCon "Int")) (field "qmNumGoals" (TyCon "Int")) (field "qmBinders" (TyCon "Int")) (field "qmEvidence" (TyCon "Int"))))) ())
(DTypeSig false "queueMarkOf" (TyFun (TyCon "GraphCtx") (TyCon "QueueMark")))
(DFunDef false "queueMarkOf" ((PVar "gctx")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (ERecordCreate "QueueMark" ((fa "qmCtxs" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "stampCtxs") "value"))) (fa "qmRoots" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value"))) (fa "qmNumRoots" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value"))) (fa "qmNumGoals" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value"))) (fa "qmBinders" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value"))) (fa "qmEvidence" (EFieldAccess (EFieldAccess (EVar "g") "evCounter") "value")))))))
(DTypeSig false "ownRootsOpen" (TyFun (TyCon "ServeOps") (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "QueueMark") (TyCon "Bool"))))))
(DFunDef false "ownRootsOpen" ((PVar "ops") (PVar "gctx") (PVar "mid") (PVar "mark")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoLet false false (PVar "settled") (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcCompiled")) (EApp (EApp (EVar "flatMap") (EFieldAccess (EVar "ops") "soUnboundIds")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmNumRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value"))) (EListLit))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "i")) (EVar "settled"))))) (EApp (EFieldAccess (EVar "ops") "soUnboundIds") (EVar "m"))))) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value"))))))
(DTypeSig false "holdsOpenRow" (TyFun (TyCon "ExportBinding") (TyCon "Bool")))
(DFunDef false "holdsOpenRow" ((PVar "binding")) (EApp (EApp (EVar "anyList") (ELam ((PVar "scheme")) (EApp (EVar "not") (EApp (EVar "M.isEmpty") (EApp (EVar "unquantifiedRowIds") (EVar "scheme")))))) (EBinOp "::" (EFieldAccess (EVar "binding") "xbScheme") (EApp (EVar "toList") (EFieldAccess (EVar "binding") "xbStandalone")))))
(DTypeSig false "queueOlder" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "queueOlder" ((PVar "n") (PVar "xs")) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "listLen") (EVar "xs")) (EVar "n"))) (EVar "xs")))
(DTypeSig false "queueNewer" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "queueNewer" ((PVar "n") (PVar "xs")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "xs")) (EVar "n"))) (EVar "xs")))
(DTypeSig false "recordScoped" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleKey") (TyFun (TyCon "ModuleRows") (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyFun (TyCon "QueueMark") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyApp (TyCon "ModuleServe") (TyCon "DiagsPayload"))))))))))))
(DFunDef false "recordScoped" ((PVar "st") (PVar "key") (PVar "before") (PVar "mctx") (PVar "own") (PVar "private") (PVar "done") (PVar "mark")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "mid") (EFieldAccess (EVar "key") "mkModule")) (DoLet false false (PVar "ctxs") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmCtxs")) (EFieldAccess (EFieldAccess (EVar "g") "stampCtxs") "value"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value"))) (DoLet false false (PVar "numRoots") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmNumRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value"))) (DoLet false false (PVar "numGoals") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmNumGoals")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value"))) (DoLet false false (PVar "binders") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmBinders")) (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value"))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "filterList") (ELam ((PVar "lg")) (EBinOp "/=" (EFieldAccess (EVar "lg") "lgModule") (EVar "mid")))) (EFieldAccess (EFieldAccess (EVar "g") "liveGoals") "value"))) (DoLet false false (PVar "judged") (EFieldAccess (EFieldAccess (EVar "g") "evJudged") "value")) (DoLet false false (PVar "from") (EApp (EApp (EVar "max") (EVar "judged")) (EFieldAccess (EVar "mark") "qmEvidence"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "stampCtxs")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmCtxs")) (EFieldAccess (EFieldAccess (EVar "g") "stampCtxs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveRoots")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumRoots")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmNumRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumGoals")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmNumGoals")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "binderPending")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmBinders")) (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveGoals")) (EApp (EApp (EVar "filterList") (ELam ((PVar "lg")) (EBinOp "==" (EFieldAccess (EVar "lg") "lgModule") (EVar "mid")))) (EFieldAccess (EFieldAccess (EVar "g") "liveGoals") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "evJudged")) (EVar "from"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordChecked") (EVar "st")) (EVar "key")) (EVar "before")) (EVar "mctx")) (EVar "own")) (EVar "private")) (EVar "done"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "evScopedJudged")) (EBinOp "::" (ETuple (EVar "from") (EFieldAccess (EFieldAccess (EVar "g") "evCounter") "value")) (EFieldAccess (EFieldAccess (EVar "g") "evScopedJudged") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "evJudged")) (EVar "judged"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "stampCtxs")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "stampCtxs") "value") (EVar "ctxs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveRoots")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value") (EVar "roots")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumRoots")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value") (EVar "numRoots")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumGoals")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value") (EVar "numGoals")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "binderPending")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value") (EVar "binders")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveGoals")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "liveGoals") "value") (EVar "goals")))) (DoExpr (EVar "result"))))
(DTypeSig false "recordChecked" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleKey") (TyFun (TyCon "ModuleRows") (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyApp (TyCon "ModuleServe") (TyCon "DiagsPayload")))))))))))
(DFunDef false "recordChecked" ((PVar "st") (PVar "key") (PVar "before") (PVar "mctx") (PVar "own") (PVar "private") (PVar "done")) (EBlock (DoLet false false (PVar "drained") (EApp (EApp (EVar "withModDiags") (EApp (EFieldAccess (EFieldAccess (EVar "st") "ssOps") "soDrain") (EVar "mctx"))) (EVar "done"))) (DoExpr (EMatch (EVar "drained") (arm (PList) () (ETuple (EVar "drained") (EApp (EVar "diagsServe") (EVar "st")))) (arm (PCons (PTuple (PVar "mid") (PVar "payload")) (PVar "older")) () (EBlock (DoLet false false (PVar "published") (EApp (EVar "freezeRows") (EFieldAccess (EVar "payload") "dpSchemes"))) (DoLet false false (PVar "trees") (EIf (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EFieldAccess (EVar "st") "ssReplayTrees")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "freezeModuleTrees") (EVar "mid")) (EFieldAccess (EVar "payload") "dpMarked")) (EVar "published")) (EVar "before")) (EVar "mctx"))) (EVar "None"))) (DoLet false false (PVar "frozen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "freezeModuleInterface") (EVar "key")) (EApp (EVar "freshModuleSerial") (ELit LUnit))) (ETuple (EVar "mid") (ETuple (EVar "published") (EFieldAccess (EVar "payload") "dpErrs") (EFieldAccess (EVar "payload") "dpWarns")))) (EVar "own")) (EVar "private")) (EVar "before")) (EVar "mctx")) (EVar "trees")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "st") "ssForFiles")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "st") "ssCapture"))))) (DoLet false false (PVar "mi") (ERecordUpdate (EVar "frozen") ((fa "miContent" (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "st") "ssContent")) (arm (PCon "Some" (PVar "decls")) () (EApp (EApp (EApp (EVar "observedIdentity") (EVar "decls")) (EApp (EVar "observedInterfaceText") (EVar "frozen"))) (EFieldAccess (EVar "key") "mkImports"))) (arm (PCon "None") () (ELit (LString "")))))))) (DoExpr (EApp (EVar "recordModuleInterface") (EVar "mi"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "mid") (ERecordUpdate (EVar "payload") ((fa "dpSchemes" (EVar "published")) (fa "dpView" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "st") "ssCapture")) (EApp (EVar "Some") (EApp (EVar "readInvocationView") (EFieldAccess (EVar "mi") "miInvocationView"))) (EVar "None")))))) (EVar "older")) (EApp (EVar "diagsServe") (EApp (EApp (EApp (EVar "rowFrozen") (EVar "st")) (EVar "mid")) (EApp (EApp (EApp (EVar "knownIdentity") (EVar "st")) (EVar "key")) (EVar "mi"))))))))))))
(DTypeSig false "withModDiags" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "ModDiags")) (TyApp (TyCon "List") (TyCon "ModDiags"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))))))
(DFunDef false "withModDiags" ((PVar "f") (PVar "done")) (EApp (EApp (EVar "map") (EVar "withMarked")) (EApp (EApp (EVar "zipL") (EVar "done")) (EApp (EVar "f") (EApp (EApp (EVar "map") (EVar "payloadRow")) (EVar "done"))))))
(DTypeSig false "payloadRow" (TyFun (TyTuple (TyCon "String") (TyCon "DiagsPayload")) (TyCon "ModDiags")))
(DFunDef false "payloadRow" ((PTuple (PVar "mid") (PVar "p"))) (ETuple (EVar "mid") (ETuple (EFieldAccess (EVar "p") "dpSchemes") (EFieldAccess (EVar "p") "dpErrs") (EFieldAccess (EVar "p") "dpWarns"))))
(DTypeSig false "withMarked" (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "DiagsPayload")) (TyCon "ModDiags")) (TyTuple (TyCon "String") (TyCon "DiagsPayload"))))
(DFunDef false "withMarked" ((PTuple (PTuple (PVar "mid") (PVar "p")) (PTuple PWild (PTuple (PVar "schemes") (PVar "errs") (PVar "warns"))))) (ETuple (EVar "mid") (ERecordUpdate (EVar "p") ((fa "dpSchemes" (EVar "schemes")) (fa "dpErrs" (EVar "errs")) (fa "dpWarns" (EVar "warns"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "span" false) (mem "take" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "isSubjectIn" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "dedup" false) (mem "initList" false) (mem "filterList" false) (mem "joinNl" false) (mem "listLen" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "chain_key") ((mem "graphKeyOfRows" false) (mem "interfaceRows" false) (mem "moduleRows" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "readInvocationView" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "observedIdentity" false) (mem "observedInterfaceText" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "ModuleKey" true) (mem "ModuleInterface" true) (mem "ModuleRows" false) (mem "applyModuleInterface" false) (mem "applyModuleTrees" false) (mem "captureModuleRows" false) (mem "freezeModuleInterface" false) (mem "freezeModuleTrees" false) (mem "freshModuleSerial" false) (mem "moduleCacheHit" false) (mem "graphRowsOf" false) (mem "noteGraphRows" false) (mem "moduleInterfaceIdentity" false) (mem "privateBindingsOf" false) (mem "recordModuleInterface" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" false) (mem "PubScheme" false) (mem "TcDiag" false) (mem "freezeRows" false) (mem "CompletedMains" false) (mem "emptyCompletedMains" false) (mem "completedMain" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "unquantifiedRowIds" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ExportBinding" true) (mem "GraphCtx" true) (mem "InvocationView" false) (mem "ModuleCtx" true) (mem "ModuleServe" true) (mem "ServeStep" true))))
(DUse true (UseGroup ("types" "tc_types") ((mem "StepKeys" true))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "joinKey" false) (mem "thawScheme" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "ExternBind" true) (mem "ExternDecl" false) (mem "SiblingPair" false) (mem "externBindings" false) (mem "externDecls" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DData Public "ServeOps" () ((variant "ServeOps" (ConNamed (field "soDrain" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ModDiags")) (TyApp (TyCon "List") (TyCon "ModDiags"))))) (field "soUnboundIds" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))) (field "soClaimSymbols" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))))))) ())
(DData Public "ServedLibraries" () ((variant "ServedLibraries" (ConNamed (field "slIds" (TyApp (TyCon "List") (TyCon "String"))) (field "slDiags" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag"))))))) ())
(DTypeSig true "noServedLibraries" (TyCon "ServedLibraries"))
(DFunDef false "noServedLibraries" () (ERecordCreate "ServedLibraries" ((fa "slIds" (EListLit)) (fa "slDiags" (EVar "omEmpty")))))
(DData Public "DiagsPayload" () ((variant "DiagsPayload" (ConNamed (field "dpMarked" (TyApp (TyCon "List") (TyCon "Decl"))) (field "dpSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "dpErrs" (TyApp (TyCon "List") (TyCon "TcDiag"))) (field "dpWarns" (TyApp (TyCon "List") (TyCon "TcDiag"))) (field "dpView" (TyApp (TyCon "Option") (TyCon "InvocationView")))))) ())
(DTypeSig true "diagsPayload" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "Option") (TyCon "InvocationView")) (TyCon "DiagsPayload")))))))
(DFunDef false "diagsPayload" ((PVar "marked") (PVar "schemes") (PVar "errs") (PVar "warns") (PVar "view")) (ERecordCreate "DiagsPayload" ((fa "dpMarked" (EVar "marked")) (fa "dpSchemes" (EVar "schemes")) (fa "dpErrs" (EVar "errs")) (fa "dpWarns" (EVar "warns")) (fa "dpView" (EVar "view")))))
(DData Abstract "ServeState" () ((variant "ServeState" (ConNamed (field "ssOps" (TyCon "ServeOps")) (field "ssTrees" (TyCon "Bool")) (field "ssRecords" (TyCon "Bool")) (field "ssForFiles" (TyCon "Bool")) (field "ssKeeps" (TyCon "Bool")) (field "ssWithin" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "ssReplayTrees" (TyCon "Bool")) (field "ssSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "ssContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "ssExpected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "ssCompleted" (TyCon "CompletedMains")) (field "ssCapture" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ssKeys" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))) (field "ssGraph" (TyCon "String")) (field "ssIfaces" (TyApp (TyCon "List") (TyCon "String"))) (field "ssIdents" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "ssUnrecorded" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ssRows" (TyCon "Int")) (field "ssFrozen" (TyCon "Int")) (field "ssServed" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "serveStateOf" (TyFun (TyCon "ServeOps") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyTuple (TyCon "String") (TyCon "StepKeys")) (TyCon "ServeState")))))))
(DFunDef false "serveStateOf" ((PVar "ops") (PVar "capture") (PVar "gctx") (PVar "modules") (PTuple (PVar "chain") (PVar "keys"))) (EBlock (DoLet false false (PTuple (PVar "records") (PVar "replayTrees") (PVar "seeded") (PVar "steps")) (EMatch (EVar "keys") (arm (PCon "Recording" (PVar "ks")) () (ETuple (EVar "True") (EVar "True") (EVar "omEmpty") (EVar "ks"))) (arm (PCon "ServingWithin" (PVar "ks") (PVar "files") PWild) () (ETuple (EVar "True") (EVar "False") (EVar "files") (EVar "ks"))) (arm (PCon "RecordingWithFiles" (PVar "ks") (PVar "files")) () (ETuple (EVar "True") (EVar "False") (EVar "files") (EVar "ks"))) (arm (PCon "RecordingWithValues" (PVar "ks") PWild) () (ETuple (EVar "True") (EVar "False") (EVar "omEmpty") (EVar "ks"))) (arm (PCon "RecordingWithTrees" (PVar "ks") (PVar "files")) () (ETuple (EVar "True") (EVar "True") (EVar "files") (EVar "ks"))) (arm (PCon "RecordingForFiles" (PVar "ks") (PVar "files") PWild PWild) () (ETuple (EVar "True") (EVar "True") (EVar "files") (EVar "ks"))) (arm (PCon "ReadOnly" (PVar "ks")) () (ETuple (EVar "False") (EVar "False") (EVar "omEmpty") (EVar "ks"))) (arm (PCon "ReadOnlyTrees" (PVar "ks")) () (ETuple (EVar "False") (EVar "True") (EVar "omEmpty") (EVar "ks"))))) (DoLet false false (PVar "forFiles") (EMatch (EVar "keys") (arm (PCon "RecordingForFiles" PWild PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False")))) (DoLet false false (PVar "content") (EMatch (EVar "keys") (arm (PCon "RecordingForFiles" PWild PWild (PVar "ids") PWild) () (EVar "ids")) (arm PWild () (EVar "omEmpty")))) (DoLet false false (PVar "expected") (EMatch (EVar "keys") (arm (PCon "RecordingForFiles" PWild PWild PWild (PVar "idents")) () (EVar "idents")) (arm PWild () (EVar "omEmpty")))) (DoLet false false (PVar "whole") (EMatch (EVar "keys") (arm (PCon "ServingWithin" PWild PWild (PVar "order")) () (EApp (EVar "Some") (EVar "order"))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "keyed") (EBinOp "&&" (EVar "records") (EApp (EApp (EVar "anyList") (EVar "isSome")) (EVar "steps")))) (DoLet false false (PVar "own") (EIf (EVar "keyed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "fst") (EVar "m")) (ETuple (EApp (EVar "moduleRows") (EVar "m")) (EApp (EApp (EVar "interfaceRows") (EApp (EVar "fst") (EVar "m"))) (EApp (EVar "snd") (EVar "m"))))))) (EVar "modules")) (EListLit))) (DoLet false false (PVar "driven") (EApp (EApp (EVar "omFromPairs") (EVar "own")) (EVar "omEmpty"))) (DoLet false true (PVar "rowsOf") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "driven")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EApp (EVar "graphRowsOf") (EVar "mid")))))) (DoExpr (EIf (EBinOp "&&" (EVar "keyed") (EApp (EVar "isNone") (EVar "whole"))) (EApp (EVar "noteGraphRows") (EVar "own")) (ELit LUnit))) (DoLet false false (PVar "graphRows") (EMatch (EVar "whole") (arm (PCon "Some" (PVar "order")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (EApp (EVar "fst") (EApp (EVar "rowsOf") (EVar "mid"))))) (EVar "order"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "m"))))) (EVar "own"))))) (DoExpr (ERecordCreate "ServeState" ((fa "ssOps" (EVar "ops")) (fa "ssTrees" (EVar "False")) (fa "ssRecords" (EVar "records")) (fa "ssForFiles" (EVar "forFiles")) (fa "ssKeeps" (EApp (EVar "isNone") (EVar "whole"))) (fa "ssWithin" (EMatch (EVar "whole") (arm (PCon "Some" (PVar "order")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (ETuple (EVar "mid") (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "driven")) (EListLit) (EApp (EVar "snd") (EApp (EVar "rowsOf") (EVar "mid"))))))) (EVar "order"))) (arm (PCon "None") () (EListLit)))) (fa "ssReplayTrees" (EVar "replayTrees")) (fa "ssSeeded" (EVar "seeded")) (fa "ssContent" (EVar "content")) (fa "ssExpected" (EVar "expected")) (fa "ssCompleted" (EMatch (EVar "keys") (arm (PCon "RecordingWithValues" PWild (PVar "values")) () (EVar "values")) (arm PWild () (EVar "emptyCompletedMains")))) (fa "ssCapture" (EVar "capture")) (fa "ssKeys" (EVar "steps")) (fa "ssGraph" (EIf (EVar "keyed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcKey"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "generationLine") (EVar "chain")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "graphKeyOfRows") (EVar "graphRows")))) (ELit (LString ""))) (ELit (LString "")))) (fa "ssIfaces" (EListLit)) (fa "ssIdents" (EVar "omEmpty")) (fa "ssUnrecorded" (EVar "omEmpty")) (fa "ssRows" (ELit (LInt 0))) (fa "ssFrozen" (ELit (LInt 0))) (fa "ssServed" (EListLit)))))))
(DTypeSig false "generationLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "generationLine" ((PVar "chain")) (EMatch (EApp (EVar "lines") (EVar "chain")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
(DTypeSig true "diagsServe" (TyFun (TyCon "ServeState") (TyApp (TyCon "ModuleServe") (TyCon "DiagsPayload"))))
(DFunDef false "diagsServe" ((PVar "st")) (ERecordCreate "ModuleServe" ((fa "msServed" (EFieldAccess (EVar "st") "ssServed")) (fa "msFrozen" (EFieldAccess (EVar "st") "ssFrozen")) (fa "msStep" (EApp (EVar "serveStep") (EVar "st"))))))
(DTypeSig true "treeServe" (TyFun (TyCon "ServeState") (TyApp (TyCon "ModuleServe") (TyCon "DiagsPayload"))))
(DFunDef false "treeServe" ((PVar "st")) (EApp (EVar "diagsServe") (ERecordUpdate (EVar "st") ((fa "ssTrees" (EVar "True"))))))
(DTypeSig false "serveStep" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "ServeStep") (TyCon "DiagsPayload")))))))
(DFunDef false "serveStep" ((PVar "reached") (PVar "mid") (PVar "prog") (PVar "prev")) (EBlock (DoLet false false (PVar "st") (EApp (EApp (EVar "withinAt") (EVar "reached")) (EVar "mid"))) (DoLet false false (PVar "next") (ERecordUpdate (EVar "st") ((fa "ssKeys" (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EFieldAccess (EVar "st") "ssKeys"))) (fa "ssIfaces" (EIf (EFieldAccess (EVar "st") "ssRecords") (EBinOp "++" (EFieldAccess (EVar "st") "ssIfaces") (EApp (EApp (EVar "interfaceRows") (EVar "mid")) (EVar "prog"))) (EListLit))) (fa "ssRows" (EBinOp "+" (EFieldAccess (EVar "st") "ssRows") (ELit (LInt 1))))))) (DoExpr (EMatch (EApp (EApp (EVar "completedMain") (EVar "mid")) (EFieldAccess (EVar "st") "ssCompleted")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "scheme"))) () (EBlock (DoLet false false (PVar "binding") (EApp (EApp (EApp (EApp (EVar "ExportBinding") (EApp (EVar "thawScheme") (EVar "scheme"))) (EVar "None")) (EVar "False")) (EVar "False"))) (DoLet false false (PVar "payload") (EApp (EApp (EApp (EApp (EApp (EVar "diagsPayload") (EListLit)) (EListLit (ETuple (EVar "name") (EVar "scheme")))) (EListLit)) (EListLit)) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ServeHit") (EListLit (ETuple (EVar "name") (EVar "binding")))) (EListLit)) (EVar "payload")) (EApp (EVar "diagsServe") (EApp (EApp (EApp (EVar "servedState") (EVar "next")) (EVar "mid")) (EBinOp "++" (ELit (LString "value ")) (EVar "mid")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "serveChecked") (EVar "st")) (EVar "mid")) (EVar "prog")) (EVar "prev")) (EVar "next")))))))
(DTypeSig false "withinAt" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyCon "ServeState"))))
(DFunDef false "withinAt" ((PVar "st") (PVar "mid")) (EMatch (EFieldAccess (EVar "st") "ssWithin") (arm (PList) () (EVar "st")) (arm (PVar "coming") () (EBlock (DoLet false false (PTuple (PVar "before") (PVar "rest")) (EApp (EApp (EVar "span") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "/=" (EVar "m") (EVar "mid")))) (EVar "coming"))) (DoExpr (ERecordUpdate (EVar "st") ((fa "ssIfaces" (EBinOp "++" (EFieldAccess (EVar "st") "ssIfaces") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "before")))) (fa "ssWithin" (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "rest"))))))))))
(DTypeSig false "serveChecked" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ServeState") (TyApp (TyCon "ServeStep") (TyCon "DiagsPayload"))))))))
(DFunDef false "serveChecked" ((PVar "st") (PVar "mid") (PVar "prog") (PVar "prev") (PVar "next")) (EBlock (DoLet false true (PVar "unrecorded") (ELam ((PVar "done")) (ETuple (EVar "done") (EApp (EVar "diagsServe") (EApp (EApp (EVar "unrecordedState") (EVar "next")) (EVar "mid")))))) (DoLet false false (PVar "heads") (EApp (EApp (EVar "anyList") (EVar "hasHeadBody")) (EVar "prog"))) (DoLet false false (PVar "alone") (EApp (EApp (EApp (EFieldAccess (EFieldAccess (EVar "st") "ssOps") "soClaimSymbols") (EFieldAccess (EVar "prev") "mcGraph")) (EVar "mid")) (EVar "prog"))) (DoExpr (EMatch (EIf (EVar "alone") (EApp (EApp (EApp (EVar "stepSource") (EVar "st")) (EVar "prev")) (EVar "mid")) (EVar "None")) (arm (PCon "Some" (PVar "source")) () (EBlock (DoLet false false (PTuple (PVar "key") (PVar "hit")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lookupStep") (EVar "st")) (EVar "heads")) (EVar "prev")) (EVar "mid")) (EVar "source")) (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "prog"))))) (DoExpr (EMatch (EVar "hit") (arm (PCon "Some" (PVar "mi")) () (EBlock (DoLet false false (PTuple (PTuple PWild (PTuple (PVar "schemes") (PVar "errs") (PVar "warns"))) (PVar "own")) (EApp (EApp (EVar "applyModuleInterface") (EFieldAccess (EVar "prev") "mcGraph")) (EApp (EApp (EVar "fileServed") (EVar "st")) (EVar "mi")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ServeHit") (EVar "own")) (EIf (EApp (EApp (EVar "isSubject") (EVar "prev")) (EVar "mid")) (EApp (EVar "privateBindingsOf") (EVar "mi")) (EListLit))) (ERecordCreate "DiagsPayload" ((fa "dpMarked" (EApp (EApp (EApp (EApp (EVar "servedTrees") (EVar "st")) (EVar "prev")) (EVar "prog")) (EVar "mi"))) (fa "dpSchemes" (EVar "schemes")) (fa "dpErrs" (EVar "errs")) (fa "dpWarns" (EVar "warns")) (fa "dpView" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "st") "ssCapture")) (EApp (EVar "Some") (EApp (EVar "readInvocationView") (EFieldAccess (EVar "mi") "miInvocationView"))) (EVar "None")))))) (EApp (EVar "diagsServe") (EApp (EApp (EApp (EVar "servedState") (EVar "next")) (EVar "mid")) (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "before") (EApp (EVar "captureModuleRows") (EFieldAccess (EVar "prev") "mcGraph"))) (DoLet false false (PVar "mark") (EApp (EVar "queueMarkOf") (EFieldAccess (EVar "prev") "mcGraph"))) (DoExpr (EApp (EApp (EApp (EVar "refuseHeads") (EVar "mid")) (EVar "prog")) (EApp (EVar "ServeCheck") (ELam ((PVar "mctx") (PVar "own") (PVar "private") (PVar "done")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "st") "ssRecords")) (EApp (EVar "not") (EFieldAccess (EVar "st") "ssKeeps"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EVar "st") "ssUnrecorded")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "key") "mkImports")))) (EApp (EApp (EApp (EApp (EVar "ownRootsOpen") (EFieldAccess (EVar "st") "ssOps")) (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")) (EVar "mark"))) (EApp (EApp (EVar "anyList") (EBinOp ">>" (EVar "snd") (EVar "holdsOpenRow"))) (EVar "own"))) (EApp (EVar "unrecorded") (EVar "done")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordScoped") (EVar "next")) (EVar "key")) (EVar "before")) (EVar "mctx")) (EVar "own")) (EVar "private")) (EVar "done")) (EVar "mark"))))))))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuseHeads") (EVar "mid")) (EVar "prog")) (EApp (EVar "ServeCheck") (ELam (PWild PWild PWild (PVar "done")) (EApp (EVar "unrecorded") (EVar "done"))))))))))
(DTypeSig false "lookupStep" (TyFun (TyCon "ServeState") (TyFun (TyCon "Bool") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "ModuleKey") (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))))))))
(DFunDef false "lookupStep" ((PVar "st") (PVar "heads") (PVar "prev") (PVar "mid") (PVar "source") (PVar "imports")) (EBlock (DoLet false false (PVar "lookup") (ELam ((PVar "policy")) (EBlock (DoLet false false (PVar "key") (ERecordCreate "ModuleKey" ((fa "mkModule" (EVar "mid")) (fa "mkSource" (EVar "source")) (fa "mkImports" (EApp (EApp (EVar "importIdentities") (EVar "policy")) (EVar "imports"))) (fa "mkGraph" (EApp (EApp (EApp (EVar "graphPart") (EVar "policy")) (EVar "prev")) (EVar "mid")))))) (DoExpr (ETuple (EVar "key") (EApp (EApp (EApp (EVar "servable") (EVar "st")) (EVar "heads")) (EApp (EVar "moduleCacheHit") (EVar "key")))))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "st") "ssSeeded")) (arm (PCon "Some" (PVar "serial")) ((GBool (EApp (EApp (EApp (EVar "fileEligible") (EVar "st")) (EVar "prev")) (EVar "mid")))) (EMatch (EApp (EVar "lookup") (ERecordUpdate (EVar "st") ((fa "ssRecords" (EVar "False"))))) (arm (PTuple (PVar "key") (PCon "Some" (PVar "mi"))) ((GBool (EBinOp "==" (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")) (EVar "serial")))) (ETuple (EVar "key") (EApp (EVar "Some") (EVar "mi")))) (arm PWild () (EApp (EVar "lookup") (EVar "st"))))) (arm PWild () (EApp (EVar "lookup") (EVar "st")))))))
(DTypeSig false "importIdentities" (TyFun (TyCon "ServeState") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "importIdentities" ((PVar "st") (PVar "imports")) (EIf (EFieldAccess (EVar "st") "ssRecords") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EVar "st") "ssIdents")))))) (EVar "imports")) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ident")) (ETuple (EVar "m") (EVar "ident")))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EVar "st") "ssIdents"))))) (EVar "imports")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "stepSource" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "stepSource" ((PVar "st") (PVar "prev") (PVar "mid")) (EMatch (EFieldAccess (EVar "st") "ssKeys") (arm (PCons (PCon "Some" (PVar "source")) PWild) () (EIf (EBinOp "||" (EFieldAccess (EVar "st") "ssRecords") (EApp (EApp (EApp (EVar "fileEligible") (EVar "st")) (EVar "prev")) (EVar "mid"))) (EApp (EVar "Some") (EVar "source")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "fileEligible" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fileEligible" ((PVar "st") (PVar "prev") (PVar "mid")) (EApp (EApp (EApp (EVar "fileServable") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcSibling")) (EFieldAccess (EVar "st") "ssCapture")) (EVar "mid")))
(DTypeSig true "fileServable" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "fileServable" ((PVar "sibling") (PVar "capture") (PVar "mid")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "isSubjectIn") (EVar "sibling")) (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "capture")))))
(DTypeSig true "symbolSharers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "symbolSharers" ((PVar "mods")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "cSymbolsOf")) (EApp (EVar "externDecls") (EVar "decls"))) (arm (PList) () (EVar "None")) (arm (PVar "syms") () (EApp (EVar "Some") (ETuple (EVar "mid") (EApp (EVar "dedup") (EVar "syms")))))))) (EVar "mods"))) (DoLet false false (PVar "binders") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "seen") (PTuple PWild (PVar "syms"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "sym")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "sym")) (EVar "acc"))))) (EVar "acc")))) (EVar "seen")) (EVar "syms")))) (EVar "omEmpty")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "syms"))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "sym")) (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "sym")) (EVar "binders"))) (ELit (LInt 1))))) (EVar "syms")) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "bound"))) (EVar "omEmpty")))))
(DTypeSig false "cSymbolsOf" (TyFun (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cSymbolsOf" ((PVar "d")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "ebHost") (ELit (LString "c"))) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebSymbol")) (EVar "None")))) (EApp (EVar "externBindings") (EVar "d"))))
(DTypeSig true "headedModules" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "headedModules" ((PVar "eligible") (PVar "order")) (EBlock (DoLet false false (PVar "loaded") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "order"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "done") (PTuple (PVar "mid") (PVar "imports"))) (EIf (EBinOp "&&" (EApp (EVar "eligible") (EVar "mid")) (EApp (EApp (EVar "allList") (ELam ((PVar "m")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "loaded"))) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "done"))))) (EVar "imports"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "done")) (EVar "done")))) (EVar "omEmpty")) (EApp (EVar "initList") (EVar "order"))))))
(DTypeSig false "refuseHeads" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "ServeStep") (TyCon "DiagsPayload")) (TyApp (TyCon "ServeStep") (TyCon "DiagsPayload"))))))
(DFunDef false "refuseHeads" ((PVar "mid") (PVar "prog") (PVar "step")) (EIf (EApp (EApp (EVar "anyList") (EVar "hasHeadBody")) (EVar "prog")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: module `")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` was handed on as its declaration heads, but the drive checks it instead of serving it from its interface file")))) (EIf (EVar "otherwise") (EVar "step") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "isSubject" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isSubject" ((PVar "prev") (PVar "mid")) (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcSibling")) (EVar "mid")))
(DTypeSig false "graphPart" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "graphPart" ((PVar "st") (PVar "prev") (PVar "mid")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "st") "ssRecords")) (EApp (EVar "joinKey") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcIoJoin")) (EIf (EFieldAccess (EVar "st") "ssForFiles") (ELit (LString "files")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "graph") (EApp (EVar "joinNl") (EBinOp "::" (EFieldAccess (EVar "st") "ssGraph") (EFieldAccess (EVar "st") "ssIfaces")))) (DoLet false false (PVar "kept") (EIf (EFieldAccess (EVar "st") "ssTrees") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "graph"))) (ELit (LString "\ntrees"))) (EVar "graph"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcCompiled")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kept"))) (ELit (LString "\ncompiled"))) (EVar "kept")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "servable" (TyFun (TyCon "ServeState") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "ModuleInterface")) (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))))
(DFunDef false "servable" ((PVar "st") (PVar "heads") (PCon "Some" (PVar "mi"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EFieldAccess (EVar "st") "ssReplayTrees")) (EApp (EVar "isNone") (EFieldAccess (EVar "mi") "miTrees"))) (EApp (EVar "not") (EVar "heads"))) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "servable" (PWild PWild (PVar "hit")) (EVar "hit"))
(DTypeSig false "fileServed" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleInterface") (TyCon "ModuleInterface"))))
(DFunDef false "fileServed" ((PVar "st") (PVar "mi")) (EIf (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "st") "ssReplayTrees")) (EApp (EVar "isNone") (EFieldAccess (EVar "mi") "miTrees")))) (ERecordUpdate (EVar "mi") ((fa "miBinders" (EListLit)))) (EIf (EVar "otherwise") (EVar "mi") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "servedTrees" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "servedTrees" ((PVar "st") (PVar "prev") (PVar "prog") (PVar "mi")) (EMatch (EFieldAccess (EVar "mi") "miTrees") (arm (PCon "Some" (PVar "trees")) ((GBool (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EFieldAccess (EVar "st") "ssReplayTrees")))) (EApp (EApp (EVar "applyModuleTrees") (EFieldAccess (EVar "prev") "mcGraph")) (EVar "trees"))) (arm (PCon "None") ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EFieldAccess (EVar "st") "ssReplayTrees")) (EApp (EApp (EVar "anyList") (EVar "hasHeadBody")) (EVar "prog"))))) (EVar "prog")) (arm PWild () (EListLit))))
(DTypeSig false "servedState" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ServeState")))))
(DFunDef false "servedState" ((PVar "st") (PVar "mid") (PVar "ident")) (ERecordUpdate (EApp (EApp (EApp (EVar "rowFrozen") (EVar "st")) (EVar "mid")) (EVar "ident")) ((fa "ssServed" (EBinOp "::" (EVar "mid") (EFieldAccess (EVar "st") "ssServed"))))))
(DTypeSig false "rowFrozen" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ServeState")))))
(DFunDef false "rowFrozen" ((PVar "st") (PVar "mid") (PVar "ident")) (ERecordUpdate (EVar "st") ((fa "ssIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "ident")) (EFieldAccess (EVar "st") "ssIdents"))) (fa "ssFrozen" (EIf (EBinOp "==" (EBinOp "+" (EFieldAccess (EVar "st") "ssFrozen") (ELit (LInt 1))) (EFieldAccess (EVar "st") "ssRows")) (EFieldAccess (EVar "st") "ssRows") (EFieldAccess (EVar "st") "ssFrozen"))))))
(DTypeSig false "unrecordedState" (TyFun (TyCon "ServeState") (TyFun (TyCon "String") (TyCon "ServeState"))))
(DFunDef false "unrecordedState" ((PVar "st") (PVar "mid")) (ERecordUpdate (EVar "st") ((fa "ssIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit)))) (EFieldAccess (EVar "st") "ssIdents"))) (fa "ssUnrecorded" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EFieldAccess (EVar "st") "ssUnrecorded"))))))
(DTypeSig false "knownIdentity" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleKey") (TyFun (TyCon "ModuleInterface") (TyCon "String")))))
(DFunDef false "knownIdentity" ((PVar "st") (PVar "key") (PVar "mi")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EVar "key") "mkModule")) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "mi") "miSticky") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "st") "ssExpected")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "st") "ssContent"))) (arm (PTuple (PCons PWild PWild) (PCon "Some" (PVar "expected")) (PCon "Some" (PVar "decls"))) ((GBool (EBinOp "==" (EApp (EApp (EApp (EVar "observedIdentity") (EVar "decls")) (EApp (EVar "observedInterfaceText") (ERecordUpdate (EVar "mi") ((fa "miSticky" (EListLit)))))) (EFieldAccess (EVar "key") "mkImports")) (EVar "expected")))) (EVar "expected")) (arm PWild () (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))))))
(DData Private "QueueMark" () ((variant "QueueMark" (ConNamed (field "qmCtxs" (TyCon "Int")) (field "qmRoots" (TyCon "Int")) (field "qmNumRoots" (TyCon "Int")) (field "qmNumGoals" (TyCon "Int")) (field "qmBinders" (TyCon "Int")) (field "qmEvidence" (TyCon "Int"))))) ())
(DTypeSig false "queueMarkOf" (TyFun (TyCon "GraphCtx") (TyCon "QueueMark")))
(DFunDef false "queueMarkOf" ((PVar "gctx")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (ERecordCreate "QueueMark" ((fa "qmCtxs" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "stampCtxs") "value"))) (fa "qmRoots" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value"))) (fa "qmNumRoots" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value"))) (fa "qmNumGoals" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value"))) (fa "qmBinders" (EApp (EVar "listLen") (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value"))) (fa "qmEvidence" (EFieldAccess (EFieldAccess (EVar "g") "evCounter") "value")))))))
(DTypeSig false "ownRootsOpen" (TyFun (TyCon "ServeOps") (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "QueueMark") (TyCon "Bool"))))))
(DFunDef false "ownRootsOpen" ((PVar "ops") (PVar "gctx") (PVar "mid") (PVar "mark")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoLet false false (PVar "settled") (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcCompiled")) (EApp (EApp (EDictApp "flatMap") (EFieldAccess (EVar "ops") "soUnboundIds")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmNumRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value"))) (EListLit))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "settled"))))) (EApp (EFieldAccess (EVar "ops") "soUnboundIds") (EVar "m"))))) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value"))))))
(DTypeSig false "holdsOpenRow" (TyFun (TyCon "ExportBinding") (TyCon "Bool")))
(DFunDef false "holdsOpenRow" ((PVar "binding")) (EApp (EApp (EVar "anyList") (ELam ((PVar "scheme")) (EApp (EVar "not") (EApp (EVar "M.isEmpty") (EApp (EVar "unquantifiedRowIds") (EVar "scheme")))))) (EBinOp "::" (EFieldAccess (EVar "binding") "xbScheme") (EApp (EMethodRef "toList") (EFieldAccess (EVar "binding") "xbStandalone")))))
(DTypeSig false "queueOlder" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "queueOlder" ((PVar "n") (PVar "xs")) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "listLen") (EVar "xs")) (EVar "n"))) (EVar "xs")))
(DTypeSig false "queueNewer" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "queueNewer" ((PVar "n") (PVar "xs")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "listLen") (EVar "xs")) (EVar "n"))) (EVar "xs")))
(DTypeSig false "recordScoped" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleKey") (TyFun (TyCon "ModuleRows") (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyFun (TyCon "QueueMark") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyApp (TyCon "ModuleServe") (TyCon "DiagsPayload"))))))))))))
(DFunDef false "recordScoped" ((PVar "st") (PVar "key") (PVar "before") (PVar "mctx") (PVar "own") (PVar "private") (PVar "done") (PVar "mark")) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "mid") (EFieldAccess (EVar "key") "mkModule")) (DoLet false false (PVar "ctxs") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmCtxs")) (EFieldAccess (EFieldAccess (EVar "g") "stampCtxs") "value"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value"))) (DoLet false false (PVar "numRoots") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmNumRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value"))) (DoLet false false (PVar "numGoals") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmNumGoals")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value"))) (DoLet false false (PVar "binders") (EApp (EApp (EVar "queueOlder") (EFieldAccess (EVar "mark") "qmBinders")) (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value"))) (DoLet false false (PVar "goals") (EApp (EApp (EVar "filterList") (ELam ((PVar "lg")) (EBinOp "/=" (EFieldAccess (EVar "lg") "lgModule") (EVar "mid")))) (EFieldAccess (EFieldAccess (EVar "g") "liveGoals") "value"))) (DoLet false false (PVar "judged") (EFieldAccess (EFieldAccess (EVar "g") "evJudged") "value")) (DoLet false false (PVar "from") (EApp (EApp (EMethodRef "max") (EVar "judged")) (EFieldAccess (EVar "mark") "qmEvidence"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "stampCtxs")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmCtxs")) (EFieldAccess (EFieldAccess (EVar "g") "stampCtxs") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveRoots")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumRoots")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmNumRoots")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumGoals")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmNumGoals")) (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "binderPending")) (EApp (EApp (EVar "queueNewer") (EFieldAccess (EVar "mark") "qmBinders")) (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveGoals")) (EApp (EApp (EVar "filterList") (ELam ((PVar "lg")) (EBinOp "==" (EFieldAccess (EVar "lg") "lgModule") (EVar "mid")))) (EFieldAccess (EFieldAccess (EVar "g") "liveGoals") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "evJudged")) (EVar "from"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordChecked") (EVar "st")) (EVar "key")) (EVar "before")) (EVar "mctx")) (EVar "own")) (EVar "private")) (EVar "done"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "evScopedJudged")) (EBinOp "::" (ETuple (EVar "from") (EFieldAccess (EFieldAccess (EVar "g") "evCounter") "value")) (EFieldAccess (EFieldAccess (EVar "g") "evScopedJudged") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "evJudged")) (EVar "judged"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "stampCtxs")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "stampCtxs") "value") (EVar "ctxs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveRoots")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "liveRoots") "value") (EVar "roots")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumRoots")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "liveNumRoots") "value") (EVar "numRoots")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveNumGoals")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "liveNumGoals") "value") (EVar "numGoals")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "binderPending")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value") (EVar "binders")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "liveGoals")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "g") "liveGoals") "value") (EVar "goals")))) (DoExpr (EVar "result"))))
(DTypeSig false "recordChecked" (TyFun (TyCon "ServeState") (TyFun (TyCon "ModuleKey") (TyFun (TyCon "ModuleRows") (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyApp (TyCon "ModuleServe") (TyCon "DiagsPayload")))))))))))
(DFunDef false "recordChecked" ((PVar "st") (PVar "key") (PVar "before") (PVar "mctx") (PVar "own") (PVar "private") (PVar "done")) (EBlock (DoLet false false (PVar "drained") (EApp (EApp (EVar "withModDiags") (EApp (EFieldAccess (EFieldAccess (EVar "st") "ssOps") "soDrain") (EVar "mctx"))) (EVar "done"))) (DoExpr (EMatch (EVar "drained") (arm (PList) () (ETuple (EVar "drained") (EApp (EVar "diagsServe") (EVar "st")))) (arm (PCons (PTuple (PVar "mid") (PVar "payload")) (PVar "older")) () (EBlock (DoLet false false (PVar "published") (EApp (EVar "freezeRows") (EFieldAccess (EVar "payload") "dpSchemes"))) (DoLet false false (PVar "trees") (EIf (EBinOp "&&" (EFieldAccess (EVar "st") "ssTrees") (EFieldAccess (EVar "st") "ssReplayTrees")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "freezeModuleTrees") (EVar "mid")) (EFieldAccess (EVar "payload") "dpMarked")) (EVar "published")) (EVar "before")) (EVar "mctx"))) (EVar "None"))) (DoLet false false (PVar "frozen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "freezeModuleInterface") (EVar "key")) (EApp (EVar "freshModuleSerial") (ELit LUnit))) (ETuple (EVar "mid") (ETuple (EVar "published") (EFieldAccess (EVar "payload") "dpErrs") (EFieldAccess (EVar "payload") "dpWarns")))) (EVar "own")) (EVar "private")) (EVar "before")) (EVar "mctx")) (EVar "trees")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "st") "ssForFiles")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "st") "ssCapture"))))) (DoLet false false (PVar "mi") (ERecordUpdate (EVar "frozen") ((fa "miContent" (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "st") "ssContent")) (arm (PCon "Some" (PVar "decls")) () (EApp (EApp (EApp (EVar "observedIdentity") (EVar "decls")) (EApp (EVar "observedInterfaceText") (EVar "frozen"))) (EFieldAccess (EVar "key") "mkImports"))) (arm (PCon "None") () (ELit (LString "")))))))) (DoExpr (EApp (EVar "recordModuleInterface") (EVar "mi"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "mid") (ERecordUpdate (EVar "payload") ((fa "dpSchemes" (EVar "published")) (fa "dpView" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "st") "ssCapture")) (EApp (EVar "Some") (EApp (EVar "readInvocationView") (EFieldAccess (EVar "mi") "miInvocationView"))) (EVar "None")))))) (EVar "older")) (EApp (EVar "diagsServe") (EApp (EApp (EApp (EVar "rowFrozen") (EVar "st")) (EVar "mid")) (EApp (EApp (EApp (EVar "knownIdentity") (EVar "st")) (EVar "key")) (EVar "mi"))))))))))))
(DTypeSig false "withModDiags" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "ModDiags")) (TyApp (TyCon "List") (TyCon "ModDiags"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "DiagsPayload"))))))
(DFunDef false "withModDiags" ((PVar "f") (PVar "done")) (EApp (EApp (EMethodRef "map") (EVar "withMarked")) (EApp (EApp (EVar "zipL") (EVar "done")) (EApp (EVar "f") (EApp (EApp (EMethodRef "map") (EVar "payloadRow")) (EVar "done"))))))
(DTypeSig false "payloadRow" (TyFun (TyTuple (TyCon "String") (TyCon "DiagsPayload")) (TyCon "ModDiags")))
(DFunDef false "payloadRow" ((PTuple (PVar "mid") (PVar "p"))) (ETuple (EVar "mid") (ETuple (EFieldAccess (EVar "p") "dpSchemes") (EFieldAccess (EVar "p") "dpErrs") (EFieldAccess (EVar "p") "dpWarns"))))
(DTypeSig false "withMarked" (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "DiagsPayload")) (TyCon "ModDiags")) (TyTuple (TyCon "String") (TyCon "DiagsPayload"))))
(DFunDef false "withMarked" ((PTuple (PTuple (PVar "mid") (PVar "p")) (PTuple PWild (PTuple (PVar "schemes") (PVar "errs") (PVar "warns"))))) (ETuple (EVar "mid") (ERecordUpdate (EVar "p") ((fa "dpSchemes" (EVar "schemes")) (fa "dpErrs" (EVar "errs")) (fa "dpWarns" (EVar "warns"))))))
