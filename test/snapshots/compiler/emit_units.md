# META
source_lines=1044
stages=DESUGAR,MARK
# SOURCE
-- Unit emission: each module of a program lowered on its own, against what the
-- modules it imports hand on, as GHC compiles a module against the interfaces
-- of its imports.  A unit sees its import closure and nothing else: its
-- declarations are its module's whole and, of each module of the closure, only
-- the declarations that have no body (`bodiless`); a reference to another
-- module's function, value or instance resolves against that module's rows
-- (`ir.core_ir.LinkedRows`).  So what a unit emits is a function of its own
-- module, of what its closure handed on (`UnitOut`) and of the ids the program
-- gives the closure's types and files (`UnitRun.runIdentity`).
--
-- That is what a unit store keys a unit by (`unitKey`): under
-- `MEDAKA_UNIT_STORE` a unit whose key the store holds is not lowered again.
-- Its IR is the stored file, and what it hands on is read back only when a unit
-- that sees it has to be lowered.  The key holds a digest of what each unit of
-- the closure hands on, not of its source, so an edit that changes no row and
-- no exposed body of a module leaves every unit that sees it stored.
--
-- Modules arrive dependency-first, so everything a unit reads exists when the
-- unit is lowered.

import map as BM
import backend.emit_plan.{EmitPlan, buildEmitPlanWithIdentity}
import backend.emit_target.{Backend(..)}
import backend.extern_catalog.{RuntimeExternDomain}
import backend.package_identity.{
  IdentityPlan, PackageIdentity, planNamedIdentity, sitePackable
}
import backend.package_interface.{linkedInstancesOf}
import backend.package_plan.{
  PackageBinding, PackageBindingKind(..), PackagePlan, planPackage
}
import driver.emit_diagnostics.{refuseLlvmSymbolDefects}
import driver.loader.{loadedSourceDigest, loadedSourceOf}
import driver.prelude_write.{writeAllAtomically}
import frontend.ast.{BinderId(..), Decl(..), Loc(..), noDeclLoc}
import frontend.observed_decls.{observedDecls}
import frontend.desugar.{freshBinderId}
import frontend.visibility.{useModuleIds}
import ir.core_ir.{
  CBind(..),
  CClause(..),
  CImplBody(..),
  CImplEntry(..),
  CProgram(..),
  entryKey,
  entryMethod,
  exposeBodies,
  LinkedBinding(..),
  LinkedRows,
  LinkedUnfolding(..),
  linkedRowsOf,
  siteRef,
  siteRefOf,
  UnfoldTarget(..),
  unitRows,
}
import ir.core_ir_lower.{ctorFieldTypeNames, lowerUnit, noInlineFnNames}
import ir.core_opt_num_sites.{numTestClash}
import ir.core_locs.{mapBindLocs, mapEntryLocs, mapUnfoldingLocs}
import ir.core_opt_inline.{inlineBudget}
import ir.core_opt_unfold.{unfoldingRows}
import ir.core_pass.{LintWhen(..), PassConfig}
import ir.core_walk.{nodeCount}
import ir.unit_rows.{
  UnitRows(..),
  bodyBinderIds,
  decodeUnitRows,
  encodeUnitRows,
  renumberUnitRows,
}
import backend.llvm_emit.{
  UnitFacts,
  addUnitFacts,
  decodeUnitFacts,
  emitUnit,
  encodeUnitFacts,
  makeEmitInput,
  noUnitFacts,
  unitImplHeads,
  withNoInlineFns,
  withSelfChecks,
  withUnit,
}
import hash_map.{HashMap, new, get, insertInPlace}
import list.{range, reverse, sort, sortOn}
import string.{join, startsWith}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys, omLookup, omSize
}
import support.sexp_value.{SExp(..)}
import support.stage_count.{stageExit}
import support.util.{joinNl, listLen}
import types.capability_manifest.{ManifestRequirement(..)}
import types.dispatch_keys.{buildCtorToType}
import types.interface_frame.{sha256Hex}
import types.program_facts.{ProgramFacts}
import types.runtime_types.{BinderRow, addBinderRows, binderRowIn}
import types.target_profile.{targetProfileEnv}

-- ── the declarations a unit is lowered from ──────────────────────────────────

-- The declarations the unit of module [mid] is lowered from, when [units] are
-- the modules it sees.
unitDeclarations : String -> List (String, List Decl) -> List Decl
unitDeclarations mid units =
  flatMap
    ((other, decls) => if other == mid then decls else filter bodiless decls)
    units

-- Whether a declaration has no function or method body a unit would lower.
bodiless : Decl -> Bool
bodiless (DAttrib _ inner) = bodiless inner
bodiless (DData { ... }) = True
bodiless (DNewtype { ... }) = True
bodiless (DInterface { ... }) = True
bodiless (DExtern _) = True
bodiless (DTypeAlias { ... }) = True
bodiless (DEffect _ _ _ _ _ _) = True
-- lint-disable-next-line rule-walker-wildcard
bodiless _ = False

-- Each module of [units] with the modules it sees: itself and every module it
-- imports, directly or not, and `core`.  The [entry] module sees them all: its
-- `main` runs every unit's initialiser.
importClosures : String -> List (String, List Decl) -> OrdMap (OrdMap Unit)
importClosures entry units =
  let every = omFromNames (map fst units) omEmpty
  fold
    (acc (mid, decls) =>
      let seen =
        if mid == entry then
          every
        else
          fold
            (set dep => match omLookup dep acc
              Some more => omFromNames (omKeys more) set
              None => set)
            (omFromNames [mid, "core"] omEmpty)
            (useModuleIds decls)
      omInsert mid seen acc)
    omEmpty
    units

-- ── what a unit hands on ─────────────────────────────────────────────────────

-- What a unit hands on to the units that see it: its rows and exposed bodies,
-- and what the emitter learned of it.
data UnitOut = UnitOut { outRows : UnitRows, outFacts : UnitFacts }

-- The rows a unit that sees the units of [outs], in order, is lowered against.
rowsOver : List UnitOut -> LinkedRows
rowsOver outs =
  let rows = map (out => (out : UnitOut).outRows) outs
  exposeBodies
    (linkedRowsOf
      (flatMap (r => (r : UnitRows).urBindings) rows)
      (flatMap (r => (r : UnitRows).urInstances) rows)
      (flatMap (r => (r : UnitRows).urUnfoldings) rows))
    (flatMap (r => (r : UnitRows).urBinds) rows)
    (flatMap (r => (r : UnitRows).urEntries) rows)

planBindings : PackagePlan -> List LinkedBinding
planBindings described =
  map
    ((b : PackageBinding) => LinkedBinding {
      lbName = b.coreName,
      lbOwner = b.owner,
      lbArity = match b.kind
        PackageFunction n => n
        PackageGlobal => 0,
      lbDicts = b.dicts,
    })
    described.bindings

-- The bodies the optimised unit [program] exposes: every function that takes a
-- parameter and that nothing marks `@noinline`, and every impl entry, of at
-- most `UnitRun.runBodyLimit` nodes.  `MEDAKA_UNIT_BODIES=0` exposes none.
exposed : UnitRun -> List Decl -> CProgram -> <IO> (List CBind, List CImplEntry)
exposed run declarations (CProgram binds _ _ impls _ _) =
  if getEnv "MEDAKA_UNIT_BODIES" == Some "0" then
    ([], [])
  else
    let kept =
      omFromNames
        (noInlineFnNames declarations ++ run.runConfig.noInline)
        omEmpty
    let within =
      nodes => match run.runBodyLimit
        None => True
        Some limit => nodes <= limit
    (
      filter
        (b => match b
          CBind name (clauses@((CClause (_ :: _) _) :: _)) _ _ =>
            not (omHasKey name kept)
              && within
                (fold (n (CClause _ body) => n + nodeCount body) 0 clauses)
          _ => False)
        binds,
      filter
        (entry => match entry
          CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ body) =>
            within (nodeCount body)
          CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ body) =>
            within (nodeCount body))
        impls,
    )

-- What a unit hands on with its locations made independent of its lines.
data Sited = Sited {
  sitedBinds : List CBind,
  sitedEntries : List CImplEntry,
  sitedUnfoldings : List LinkedUnfolding,
  -- each site table the unit defines, with the sites it holds in order
  sitedTables : List (String, List Loc),
}

-- [binds], [entries] and [unfoldings] as the unit of module [mid] hands them
-- on.  Each location a trap can report becomes a reference into a site table
-- of the unit (`ir.core_ir.siteRef`), one table for each function, and the
-- unit's IR defines the tables.  The text handed on then holds no line of the
-- module, so an edit that only moves lines changes the unit's own IR and no
-- key of a unit that sees it.  `MEDAKA_UNIT_SITES=0` leaves the locations.
sited : String ->
  List CBind ->
  List CImplEntry ->
  List LinkedUnfolding ->
  <IO> Sited
sited mid binds entries unfoldings =
  if getEnv "MEDAKA_UNIT_SITES" == Some "0" then
    Sited {
      sitedBinds = binds,
      sitedEntries = entries,
      sitedUnfoldings = unfoldings,
      sitedTables = [],
    }
  else
    let known = new ()
    let tables = Ref omEmpty
    let at = table => siteIn known tables "\{mid}\n\{table}"
    let sitedBinds =
      map ((b@(CBind name _ _ _)) => mapBindLocs (at name) b) binds
    let sitedEntries =
      map
        (entry =>
          mapEntryLocs (at "\{entryMethod entry}\n\{entryKey entry}") entry)
        entries
    let sitedUnfoldings =
      map
        (row => match row.luTarget
          TopLevel name => mapUnfoldingLocs (at name) row
          ImplEntry method word =>
            mapUnfoldingLocs (at "\{method}\n\{word}") row)
        unfoldings
    let held = !tables
    Sited {
      sitedBinds = sitedBinds,
      sitedEntries = sitedEntries,
      sitedUnfoldings = sitedUnfoldings,
      sitedTables =
        map
          (table => (table, reverse (optionOr [] (omLookup table held))))
          (omKeys held),
    }

-- The reference that stands for [loc] in the site table [table], which takes a
-- new entry when no location of the same file, line and column holds one: a
-- packed site holds no more than those.  A reference (of a body another unit
-- handed on) stays, and a location no trap can report, such as a pattern
-- binder's, which names no file, becomes `noDeclLoc`.
siteIn : HashMap String Int -> Ref (OrdMap (List Loc)) -> String -> Loc -> Loc
siteIn known tables table (loc@(Loc file line col _ _)) =
  if isSome (siteRefOf loc) then
    loc
  else if not (sitePackable loc) then
    noDeclLoc
  else
    let key = "\{table}\n\{file}\n\{intToString line} \{intToString col}"
    match get key known
      Some index => siteRef table index
      None =>
        let sites = optionOr [] (omLookup table !tables)
        let index = listLen sites
        insertInPlace key index known
        tables := omInsert table (loc :: sites) !tables
        siteRef table index

-- [rows] as a later process reads them back: every binder takes an id this
-- process has not given out, since the ordinals a stored body carries are
-- those of the process that wrote it.
freshened : UnitRows -> UnitRows
freshened rows =
  let ids =
    map (r => (r : BinderRow).brId) rows.urBinders
      ++ bodyBinderIds rows.urBinds rows.urEntries
  let table =
    fold
      (acc (BinderId m n) =>
        if n < 0 || isSome (BM.get n acc) then
          acc
        else
          BM.insert n (freshBinderId m) acc)
      BM.empty
      ids
  renumberUnitRows
    (bid => match bid
      BinderId _ n => optionOr bid (BM.get n table))
    rows

-- [rows] as the store holds them: binder n of the unit, counted as the rows
-- and bodies meet them, has the ordinal n.  The ordinals a lowered unit carries
-- are those of the process that lowered it, and a stored unit's text has to be
-- the same whichever process wrote it (`interfaceDigest`).
canonical : UnitRows -> UnitRows
canonical rows =
  let ids =
    map (r => (r : BinderRow).brId) rows.urBinders
      ++ bodyBinderIds rows.urBinds rows.urEntries
  let (table, _) =
    fold
      ((acc, next) (BinderId _ n) =>
        if n < 0 || isSome (BM.get n acc) then
          (acc, next)
        else
          (BM.insert n next acc, next + 1))
      (BM.empty, 0)
      ids
  renumberUnitRows
    (bid => match bid
      BinderId m n => match BM.get n table
        Some ordinal => BinderId m ordinal
        None => bid)
    rows

-- The most nodes an exposed body has: the inliner's budget
-- (`ir.core_opt_inline.inlineBudget`).  A body a unit does not expose can change
-- without the units that see it being lowered again, and the compiler built
-- from units ran no slower with this limit than with none: 62.78 G instructions
-- for a `check` of the CLI both ways (2026-12-23).
-- `MEDAKA_UNIT_BODY_LIMIT` names another, and no limit when it is not a number.
exposedBodyLimit : Int
exposedBodyLimit = inlineBudget

bodyLimitOfEnv : Unit -> <IO> Option Int
bodyLimitOfEnv () = match getEnv "MEDAKA_UNIT_BODY_LIMIT"
  Some text => stringToInt text
  None => Some exposedBodyLimit

-- ── the unit store ───────────────────────────────────────────────────────────

-- A unit store: its directory, the identity of the compiler writing to it and
-- the digest of the source each module was loaded from, `core` standing for
-- the two prelude texts.
public export data UnitStore = UnitStore {
  storeDir : String,
  storeCompiler : String,
  storeSources : OrdMap String,
}

export
unitStoreEnv : String
unitStoreEnv = "MEDAKA_UNIT_STORE"

-- The store the environment names for the modules [mods] the loader handed
-- over and the prelude texts [prelude]: none when the variable is unset or not
-- an absolute directory, and none for a binary with no build fingerprint, whose
-- units could not be told from another unstamped compiler's.
-- `MEDAKA_UNIT_COMPILER` is the fingerprint when it is set: the build script
-- knows which sources an emitter that carries none was built from.
export
unitStoreOfEnv : Option (String, String) ->
  List (String, String, List Decl) ->
  <IO> Option UnitStore
unitStoreOfEnv prelude mods =
  let compiler = match getEnv "MEDAKA_UNIT_COMPILER"
    Some named if named /= "" => named
    _ => buildFingerprint ()
  match (getEnv unitStoreEnv, prelude)
    (Some dir, Some texts) if startsWith "/" dir && compiler /= "" =>
      let (runtimeText, coreText) = texts
      Some UnitStore {
        storeDir = dir,
        storeCompiler = compiler,
        storeSources =
          fold
            (acc (mid, path, _) => match loadedSourceOf path
              Some text => omInsert mid (loadedSourceDigest path text) acc
              None => acc)
            (omInsert
              "core"
              (sha256Hex (sha256Hex runtimeText ++ sha256Hex coreText))
              omEmpty)
            mods,
      }
    _ => None

-- The key of the unit [mid], when the store may hold it: a digest of everything
-- its IR and what it hands on are a function of.  That is the compiler, the
-- run's configuration, the module's source, the ids the program gives its types
-- and its file, and the interface digest of every other unit it sees, in the
-- order it sees them.  The entry has none: it sees every unit and holds the
-- program's requirement.  A module with no source digest, or one that sees a
-- unit with no interface digest, has none.
unitKey : UnitRun -> UnitState -> String -> List Decl -> Option String
unitKey run state mid decls = match run.runStore
  Some store if mid /= run.runEntry =>
    let others = filter (/= mid) (map fst (visibleTo run mid))
    let seen =
      filterMap
        (other =>
          map (digest => "\{other}=\{digest}") (omLookup other state.stIfaces))
        others
    match omLookup mid store.storeSources
      Some source if length seen == length others =>
        Some
          (sha256Hex
            (joinNl
              ([
                  "mdk-unit-6",
                  store.storeCompiler,
                  run.runKeyConfig,
                  mid,
                  source,
                ]
                ++ identityRows run.runIdentity run.runFiles mid decls
                ++ seen)))
      _ => None
  _ => None

-- The digest of everything a unit that sees the unit [mid] is lowered from:
-- its rows and its emitter facts as the store holds them, the ids the program
-- gives its types and its file, and its declarations as another module reads
-- them (`frontend.observed_decls.observedDecls`).
interfaceDigest : UnitRun -> String -> List Decl -> String -> String -> String
interfaceDigest run mid decls rowsText factsText =
  sha256Hex
    (joinNl
      (identityRows run.runIdentity run.runFiles mid decls
        ++ [
          sha256Hex rowsText,
          sha256Hex factsText,
          sha256Hex (observedDecls mid decls),
        ]))

-- The ids [identity] gives the types module [mid] declares and its file.
identityRows : PackageIdentity ->
  OrdMap String ->
  String ->
  List Decl ->
  List String
identityRows identity files mid decls =
  let numbered =
    table name => "\{name}=\{debug (optionOr 0 (omLookup name table))}"
  map
      (numbered identity.types)
      (sort (omKeys (omFromNames (map snd (buildCtorToType decls)) omEmpty)))
    ++ (match omLookup mid files
      Some file => [numbered identity.files file]
      None => [])

-- What of a run's configuration a unit's IR depends on, as text.  The entry's
-- path is not in it: the emitter names it in its own errors alone, and a key
-- with a path in it would be one tree's.
configText : PassConfig -> <IO> String
configText config = joinNl [
  debug config.interpreted,
  debug config.jitted,
  join "," config.noInline,
  join "," config.dumpAfter,
  optionOr "" (getEnv "MEDAKA_UNIT_BODIES"),
  optionOr "" (getEnv "MEDAKA_UNIT_BODY_LIMIT"),
  optionOr "" (getEnv "MEDAKA_UNIT_SITES"),
  optionOr "" (getEnv targetProfileEnv),
  optionOr "" (getEnv "MEDAKA_EMISSION_DESTINATION"),
  optionOr "" (getEnv "MEDAKA_MANIFEST_MATRIX_DIR"),
  optionOr "" (getEnv "MEDAKA_MANIFEST_VICTIM"),
]

-- The files of the unit keyed [key]: its IR, its rows, its emitter facts and
-- its interface digest.
storedFiles : UnitStore -> String -> (String, String, String, String)
storedFiles store key =
  let stem = "\{store.storeDir}/\{key}"
  ("\{stem}.ll", "\{stem}.rows", "\{stem}.facts", "\{stem}.iface")

-- The IR file and the interface digest of the unit keyed [key], when the store
-- holds all of the unit.
storedUnit : UnitRun -> Option String -> <IO> Option (String, String)
storedUnit run key = match (run.runStore, key)
  (Some store, Some k) =>
    let (ll, rows, facts, iface) = storedFiles store k
    if fileExists ll
      && fileExists rows
      && fileExists facts then match readFile iface
      Ok digest => Some (ll, digest)
      Err _ => None
    else
      None
  _ => None

-- What the stored unit keyed [key] hands on.
readStored : UnitStore -> String -> <IO> Result String UnitOut
readStored store key =
  let (_, rowsPath, factsPath, _) = storedFiles store key
  match (readFile rowsPath, readFile factsPath)
    (Ok rowsText, Ok factsText) => match (
      decodeUnitRows rowsText,
      decodeUnitFacts factsText,
    )
      (Ok rows, Ok facts) => Ok UnitOut {
        outRows = freshened rows,
        outFacts = facts,
      }
      (Err why, _) => Err "\{rowsPath}: \{why}"
      (_, Err why) => Err "\{factsPath}: \{why}"
    _ => Err "\{rowsPath}: unreadable"

-- ── the run ──────────────────────────────────────────────────────────────────

-- What every unit of one emission is emitted against.
data UnitRun = UnitRun {
  runDir : String,
  runRequirement : ManifestRequirement,
  runConfig : PassConfig,
  runDomain : RuntimeExternDomain,
  runSource : String,
  runUnits : List (String, List Decl),
  runEntry : String,
  runIdentity : PackageIdentity,
  runClosures : OrdMap (OrdMap Unit),
  -- The units by the size of their closure and then by id, which puts a module
  -- after everything it imports.
  runSorted : List (String, List Decl),
  runStore : Option UnitStore,
  runKeyConfig : String,
  runFiles : OrdMap String,
  runBodyLimit : Option Int,
}

-- Where a run stands: what each unit lowered or read back hands on, the key of
-- each unit the store served, the interface digest of each unit the store
-- holds, the program's facts with the binder rows of the units read back, and
-- the IR file of each unit but the entry's, last first.
data UnitState = UnitState {
  stOuts : OrdMap UnitOut,
  stStored : OrdMap String,
  stIfaces : OrdMap String,
  stFacts : ProgramFacts,
  stFiles : List String,
}

-- Emit the program [units] a unit at a time: the entry's unit, the last, on
-- stdout, and every other as a file that `<dir>/manifest` lists, a path a
-- line, in the order given.  Without a [store] the files are `<dir>/u<n>.ll`.
-- [requirement] is the entry's manifest requirement, [srcName] its source path
-- and [files] the path the trap sites of each module carry.
export
emitUnits : String ->
  Option UnitStore ->
  ManifestRequirement ->
  PassConfig ->
  RuntimeExternDomain ->
  ProgramFacts ->
  String ->
  List (String, String) ->
  List (String, List Decl) ->
  <IO, FFI "c"> Unit
emitUnits dir store requirement config domain facts srcName files units =
  let entry = match reverse units
    (mid, _) :: _ => mid
    [] => ""
  let typeNames = map snd (buildCtorToType (flatMap snd units))
  let keyConfig = configText config
  let bodyLimit = bodyLimitOfEnv ()
  match planNamedIdentity typeNames (map snd files)
    None => refuse "units: the program has more types or files than ids"
    Some identity =>
      let closures = importClosures entry units
      let run = UnitRun {
        runDir = dir,
        runRequirement = requirement,
        -- The pass lint does not read linked rows, so it would refuse every
        -- reference to another unit.
        runConfig = { config | wholeProgram = False, lint = LintNever },
        runDomain = domain,
        runSource = srcName,
        runUnits = units,
        runEntry = entry,
        runIdentity = identity,
        runClosures = closures,
        runSorted =
          sortOn
            ((mid, _) =>
              (omSize (optionOr omEmpty (omLookup mid closures)), mid))
            units,
        runStore = store,
        runKeyConfig = keyConfig,
        runFiles =
          fold (acc (mid, file) => omInsert mid file acc) omEmpty files,
        runBodyLimit = bodyLimit,
      }
      let start = UnitState {
        stOuts = omEmpty,
        stStored = omEmpty,
        stIfaces = omEmpty,
        stFacts = facts,
        stFiles = [],
      }
      let jobs = unitJobs ()
      let filled =
        if jobs > 1 && isSome store && not (isRoundTrip ()) then
          fillStore run jobs (filter ((mid, _) => mid /= entry) units) start
        else
          start
      emitFrom run 0 units filled

-- ── lowering in several processes ────────────────────────────────────────────

-- The runtime's process primitives for the driver (`runtime/medaka_rt.c`): a
-- fork that keeps the collector sound; whether a process this one made has
-- failed or, in a made process, its maker is gone, asked without waiting and
-- after waiting for every made process; and an exit that runs no handler.
extern medakaUnitFork : Unit -> <FFI "c"> Int
extern medakaUnitFailed : Unit -> <FFI "c"> Int
extern medakaUnitJoin : Unit -> <FFI "c"> Int
extern medakaUnitExit : Int -> <FFI "c"> Unit

-- How many processes lower units at once: `MEDAKA_UNIT_JOBS`, one unless set.
unitJobs : Unit -> <IO> Int
unitJobs () = match getEnv "MEDAKA_UNIT_JOBS"
  Some text => max 1 (optionOr 1 (stringToInt text))
  None => 1

-- [state] once the store holds every unit of [pending] that can have a key,
-- each recorded as stored or lowered here.  The process forks [jobs] - 1
-- workers once, after the front end, and each of the [jobs] processes then
-- takes units the same way (`work`): a unit is ready when the process knows the
-- interface digest of every other unit it sees, and the process that makes its
-- claim directory under `<dir>/claims` lowers it into the store.  The others
-- find it there.  What a unit's files hold does not depend on the process that
-- wrote them, so the store ends as one process would have left it, and
-- `emitFrom` then finds every unit there.
fillStore : UnitRun ->
  Int ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> UnitState
fillStore run jobs pending state =
  let claims = "\{run.runDir}/claims.\{processIdRaw ()}"
  match makeDir claims
    -- with nowhere to claim a unit, `emitFrom` lowers them all
    Err _ => state
    Ok _ =>
      let started =
        map (_ => startWorker run claims pending state) (range 1 jobs)
      let worked = work run claims pending state
      if any (< 0) started || medakaUnitJoin () /= 0 then
        refuse "units: a lowering process failed"
        worked
      else
        each
          (claim => attempted (removeDir "\{claims}/\{claim}"))
          (resultOr [] (listDir claims))
        attempted (removeDir claims)
        -- `emitFrom` lists every unit's file as it finds it in the store
        { worked | stFiles = [] }

-- A removal in the claim directory, whose failure the run survives: what is
-- left behind is named by a pid, and no later run reads it.
attempted : Result String Unit -> Unit
attempted _ = ()

-- Start a process that takes units of [pending] as `work` does and leaves;
-- answers its pid, or a negative number when none started.
startWorker : UnitRun ->
  String ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> Int
startWorker run claims pending state =
  let pid = medakaUnitFork ()
  if pid == 0 then
    let _ = work run claims pending state
    medakaUnitExit 0
    0
  else
    pid

-- One pass over [pending], then again over what it left, until nothing is
-- left that this process or another can still store.  When a pass gets nowhere,
-- the process sleeps until the store holds a unit another process claimed.
work : UnitRun ->
  String ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> UnitState
work run claims pending0 state0 = go pending0 state0
  where
    go [] state = state
    go pending state =
      let pass = fold (attempt run claims) (Pass state [] [] False) pending
      if pass.passMoved then
        go (reverse pass.passLeft) pass.passState
      else match pass.passWaiting
        [] => pass.passState
        waiting =>
          awaitStored run waiting
          go (reverse pass.passLeft) pass.passState

-- What one pass over the pending units made of them.
data Pass = Pass {
  passState : UnitState,
  -- the units the pass could not settle, last first
  passLeft : List (String, List Decl),
  -- those of them another process claimed, with their keys
  passWaiting : List (String, String),
  -- whether the pass stored, lowered or dropped a unit
  passMoved : Bool,
}

attempt : UnitRun -> String -> Pass -> (String, List Decl) -> <IO> Pass
attempt run claims pass (mid, decls) =
  let state = pass.passState
  let others =
    filter (/= mid) (omKeys (optionOr omEmpty (omLookup mid run.runClosures)))
  if not (all (other => omHasKey other state.stIfaces) others) then
    { pass | passLeft = (mid, decls) :: pass.passLeft }
  else
    let key = unitKey run state mid decls
    match (storedUnit run key, key)
      (_, None) => { pass | passMoved = True }
      (Some (_, digest), Some k) => { pass |
        passMoved = True,
        passState = { state |
          stStored = omInsert mid k state.stStored,
          stIfaces = omInsert mid digest state.stIfaces,
        },
      }
      (None, Some k) => match makeDir "\{claims}/\{k}"
        Err _ => { pass |
          passLeft = (mid, decls) :: pass.passLeft,
          passWaiting = (mid, k) :: pass.passWaiting,
        }
        Ok _ =>
          let visible = visibleTo run mid
          match readBack run (filter (/= mid) (map fst visible)) state
            Err why =>
              refuse "unit \{mid}: \{why}"
              pass
            Ok ready =>
              let after = Ref ready
              lowerOne
                run
                0
                (mid, decls)
                visible
                key
                (lowered => after := lowered)
                ready
              { pass | passMoved = True, passState = after.value }

-- Sleep until the store holds one of the [waiting] units, each claimed by
-- another process.  A process leaves when one it made has failed or the one
-- that made it is gone, since the claim it waits on may never be stored; the
-- one that made the others is the one that says so.
awaitStored : UnitRun -> List (String, String) -> <IO, FFI "c"> Unit
awaitStored run waiting = poll ()
  where
    poll () =
      if any ((_, key) => isSome (storedUnit run (Some key))) waiting then
        ()
      else match medakaUnitFailed ()
        0 =>
          sleepMs 5
          poll ()
        2 => medakaUnitExit 1
        _ => refuse "units: a lowering process failed"

refuse : String -> <IO> Unit
refuse message =
  ePutStrLn message
  stageExit 2

emitFrom : UnitRun -> Int -> List (String, List Decl) -> UnitState -> <IO> Unit
emitFrom run _ [] state =
  let listed = joinNl (reverse state.stFiles) ++ "\n"
  match writeFile "\{run.runDir}/manifest" listed
    Err reason => refuse "units: no manifest written: \{debug reason}"
    Ok _ => ()
emitFrom run n ((mid, decls) :: rest) state =
  let key = unitKey run state mid decls
  match (storedUnit run key, key)
    (Some (file, digest), Some k) => emitFrom run (n + 1) rest { state |
      stStored = omInsert mid k state.stStored,
      stIfaces = omInsert mid digest state.stIfaces,
      stFiles = file :: state.stFiles,
    }
    _ =>
      let visible = visibleTo run mid
      match readBack run (filter (/= mid) (map fst visible)) state
        Err why => refuse "unit \{mid}: \{why}"
        Ok ready =>
          lowerOne
            run
            n
            (mid, decls)
            visible
            key
            (emitFrom run (n + 1) rest)
            ready

-- The modules the unit [mid] sees, itself last.  Their order is a function of
-- the closure alone (`UnitRun.runSorted`): the order the program loaded them
-- in would let an import added elsewhere reorder what a stored unit was
-- lowered from.  The entry takes the load order, which is the order the
-- initialisers run in.
visibleTo : UnitRun -> String -> List (String, List Decl)
visibleTo run mid =
  let seen = optionOr omEmpty (omLookup mid run.runClosures)
  filter
    ((other, _) => omHasKey other seen)
    (if mid == run.runEntry then run.runUnits else run.runSorted)

-- [state] with what each of the units [mids] hands on, read from the store
-- where the run has not lowered or read it yet.
readBack : UnitRun -> List String -> UnitState -> <IO> Result String UnitState
readBack _ [] state = Ok state
readBack run (mid :: rest) state = match (
  run.runStore,
  omLookup mid state.stStored,
)
  (Some store, Some key) if not
    (omHasKey mid state.stOuts) => match readStored store key
    Err why => Err why
    Ok out => readBack run rest (withOut mid out state)
  _ => readBack run rest state

-- [state] with the unit [mid] handing on [out], whose binders the program's
-- facts did not hold.
withOut : String -> UnitOut -> UnitState -> UnitState
withOut mid out state =
  let facts = state.stFacts
  { state |
    stOuts = omInsert mid out state.stOuts,
    stFacts = { facts |
      pfBinders = map (addBinderRows out.outRows.urBinders) facts.pfBinders,
    },
  }

-- Lower and emit the unit [mid], which sees [visible], and go on with [next]
-- from the state that holds what it hands on.
-- lint-disable-next-line rule-threaded-invariant
lowerOne : UnitRun ->
  Int ->
  (String, List Decl) ->
  List (String, List Decl) ->
  Option String ->
  (UnitState -> <IO> Unit) ->
  UnitState ->
  <IO> Unit
lowerOne run n (mid, decls) visible key next state =
  let imported =
    flatMap
      ((other, _) => match omLookup other state.stOuts
        Some out if other /= mid => [out]
        _ => [])
      visible
  let foreign =
    fold
      (acc (out : UnitOut) => addUnitFacts acc out.outFacts)
      noUnitFacts
      imported
  let declarations = unitDeclarations mid visible
  let (lowered, optimised) =
    lowerUnit
      (unitRows mid (rowsOver imported))
      run.runConfig
      state.stFacts
      declarations
  let (CProgram binds ctorArities ctorTypes impls contexts declFacts) = lowered
  let program =
    CProgram
      binds
      ctorArities
      ctorTypes
      (impls ++ unitImplHeads foreign)
      contexts
      declFacts
  let isEntry = mid == run.runEntry
  let (exposedBinds, exposedEntries) = exposed run declarations optimised
  let handed =
    sited
      mid
      exposedBinds
      exposedEntries
      (unfoldingRows
        (noInlineFnNames declarations ++ run.runConfig.noInline)
        lowered)
  let input =
    withUnit
      isEntry
      foreign
      handed.sitedTables
      (withSelfChecks
        False
        (withNoInlineFns
          (noInlineFnNames declarations)
          (makeEmitInput
            (if isEntry then run.runRequirement else RawUnchecked)
            run.runDomain
            (ctorFieldTypeNames declarations)
            0
            []
            []
            run.runSource)))
  let plan =
    buildEmitPlanWithIdentity LlvmBackend run.runDomain run.runIdentity program
  let clash = numTestClash (map entryKey (impls ++ unitImplHeads foreign))
  match (clash, strangers run plan)
    (Some instance, _) =>
      refuse
        "unit \{mid}: the instance \{instance} has the dictionary header of `Num Int`, which units tell apart by it; build the program whole"
    (_, names@(_ :: _)) =>
      refuse "unit \{mid}: no program-wide id for \{join ", " names}"
    _ => match emitUnit input plan program
      Err defects => refuseLlvmSymbolDefects "" defects
      Ok (text, told) =>
        let ownPlan =
          buildEmitPlanWithIdentity
            LlvmBackend
            run.runDomain
            run.runIdentity
            lowered
        match planPackage ownPlan lowered
          Err defects => refuse "unit \{mid}: \{join "; " defects}"
          Ok described =>
            let rows = UnitRows {
              urBindings = planBindings described,
              urInstances =
                linkedInstancesOf described.instances described.methods,
              urUnfoldings = handed.sitedUnfoldings,
              urBinds = handed.sitedBinds,
              urEntries = handed.sitedEntries,
              urBinders =
                filterMap
                  (binderRowIn state.stFacts.pfBinders)
                  (bodyBinderIds exposedBinds exposedEntries),
            }
            let isStored = isSome key || isRoundTrip ()
            let rowsText =
              if isStored then encodeUnitRows (canonical rows) else ""
            let factsText = if isStored then encodeUnitFacts told else ""
            let digest = interfaceDigest run mid decls rowsText factsText
            let files =
              if isEntry then
                putStr text
                Ok []
              else
                written run n key [text, rowsText, factsText, digest]
            match files
              Err why => refuse "unit \{mid}: \{why}"
              Ok file => match handedOn rows told rowsText factsText
                Err why => refuse "unit \{mid}: \{why}"
                Ok out =>
                  let after = withOut mid out state
                  next { after |
                    stFiles = file ++ after.stFiles,
                    stIfaces =
                      if isSome key then
                        omInsert mid digest after.stIfaces
                      else
                        after.stIfaces,
                  }

-- Write a lowered unit that is not the entry's: a keyed unit's [texts], which
-- are its IR, its rows, its emitter facts and its interface digest, to the
-- store, any other's IR beside the manifest.  Answers the IR file the manifest
-- lists.
written : UnitRun ->
  Int ->
  Option String ->
  List String ->
  <IO> Result String (List String)
written run n key texts = match (run.runStore, key, texts)
  (Some store, Some k, [text, rowsText, factsText, digest]) =>
    let (ll, rowsPath, factsPath, ifacePath) = storedFiles store k
    map
      (_ => [ll])
      (writeAllAtomically [
        (ll, text),
        (rowsPath, rowsText),
        (factsPath, factsText),
        (ifacePath, digest),
      ])
  (_, _, text :: _) =>
    let file = "\{run.runDir}/u\{debug n}.ll"
    match writeFile file text
      Ok _ => Ok [file]
      Err reason => Err "not written: \{debug reason}"
  _ => Err "not written: no text"

-- Whether every lowered unit goes through its stored form
-- (`MEDAKA_UNIT_ROUNDTRIP=1`), so that a run with no store hands on what a
-- later run would read back.
isRoundTrip : Unit -> <IO> Bool
isRoundTrip () = getEnv "MEDAKA_UNIT_ROUNDTRIP" == Some "1"

-- What a lowered unit hands on: what a later process would read back of it,
-- every binder under an id of its own.  A body that another unit inlined
-- carries its binders' ids into that unit's bodies, and a unit that sees both
-- would otherwise meet one id where a process that read the two back meets
-- two, and number its own stored binders differently (`canonical`).  A round
-- trip (`isRoundTrip`) decodes [rowsText] and [factsText] for it as well.
handedOn : UnitRows ->
  UnitFacts ->
  String ->
  String ->
  <IO> Result String UnitOut
handedOn rows told rowsText factsText =
  if isRoundTrip () then match (
    decodeUnitRows rowsText,
    decodeUnitFacts factsText,
  )
    (Ok back, Ok facts) =>
      Ok UnitOut { outRows = freshened back, outFacts = facts }
    (Err why, _) => Err "rows do not read back: \{why}"
    (_, Err why) => Err "facts do not read back: \{why}"
  else
    Ok UnitOut { outRows = freshened rows, outFacts = told }

-- The types and files [plan] numbers that the program-wide identity of [run]
-- does not: another unit would give such a name another id.
strangers : UnitRun -> EmitPlan -> List String
strangers run plan = match plan.identity
  Err _ => []
  Ok planned =>
    let found : IdentityPlan = planned
    let known = run.runIdentity
    if omSize found.types == omSize known.types
      && omSize found.files == omSize known.files then
      []
    else
      filter (name => not (omHasKey name known.types)) (omKeys found.types)
        ++ filter (name => not (omHasKey name known.files)) (omKeys found.files)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "PackageIdentity" false) (mem "planNamedIdentity" false) (mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackageBindingKind" true) (mem "PackagePlan" false) (mem "planPackage" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("driver" "prelude_write") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "observedDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "entryKey" false) (mem "entryMethod" false) (mem "exposeBodies" false) (mem "LinkedBinding" true) (mem "LinkedRows" false) (mem "LinkedUnfolding" true) (mem "linkedRowsOf" false) (mem "siteRef" false) (mem "siteRefOf" false) (mem "UnfoldTarget" true) (mem "unitRows" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "ctorFieldTypeNames" false) (mem "lowerUnit" false) (mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "numTestClash" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindLocs" false) (mem "mapEntryLocs" false) (mem "mapUnfoldingLocs" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "inlineBudget" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "unfoldingRows" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "LintWhen" true) (mem "PassConfig" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "nodeCount" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false) (mem "decodeUnitRows" false) (mem "encodeUnitRows" false) (mem "renumberUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "UnitFacts" false) (mem "addUnitFacts" false) (mem "decodeUnitFacts" false) (mem "emitUnit" false) (mem "encodeUnitFacts" false) (mem "makeEmitInput" false) (mem "noUnitFacts" false) (mem "unitImplHeads" false) (mem "withNoInlineFns" false) (mem "withSelfChecks" false) (mem "withUnit" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "addBinderRows" false) (mem "binderRowIn" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DTypeSig false "unitDeclarations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "unitDeclarations" ((PVar "mid") (PVar "units")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "==" (EVar "other") (EVar "mid")) (EVar "decls") (EApp (EApp (EVar "filter") (EVar "bodiless")) (EVar "decls"))))) (EVar "units")))
(DTypeSig false "bodiless" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bodiless" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bodiless") (EVar "inner")))
(DFunDef false "bodiless" ((PRec "DData" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DNewtype" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DExtern" PWild)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "bodiless" (PWild) (EVar "False"))
(DTypeSig false "importClosures" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "importClosures" ((PVar "entry") (PVar "units")) (EBlock (DoLet false false (PVar "every") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "units"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EIf (EBinOp "==" (EVar "mid") (EVar "entry")) (EVar "every") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "set") (PVar "dep")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "acc")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "more"))) (EVar "set"))) (arm (PCon "None") () (EVar "set"))))) (EApp (EApp (EVar "omFromNames") (EListLit (EVar "mid") (ELit (LString "core")))) (EVar "omEmpty"))) (EApp (EVar "useModuleIds") (EVar "decls"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "seen")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units")))))
(DData Private "UnitOut" () ((variant "UnitOut" (ConNamed (field "outRows" (TyCon "UnitRows")) (field "outFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig false "rowsOver" (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyCon "LinkedRows")))
(DFunDef false "rowsOver" ((PVar "outs")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (ELam ((PVar "out")) (EFieldAccess (EAnnot (EVar "out") (TyCon "UnitOut")) "outRows"))) (EVar "outs"))) (DoExpr (EApp (EApp (EApp (EVar "exposeBodies") (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBindings"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urInstances"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urUnfoldings"))) (EVar "rows")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBinds"))) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urEntries"))) (EVar "rows"))))))
(DTypeSig false "planBindings" (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "LinkedBinding"))))
(DFunDef false "planBindings" ((PVar "described")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EVar "described") "bindings")))
(DTypeSig false "exposed" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "exposed" ((PVar "run") (PVar "declarations") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "omEmpty"))) (DoLet false false (PVar "within") (ELam ((PVar "nodes")) (EMatch (EFieldAccess (EVar "run") "runBodyLimit") (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "limit")) () (EBinOp "<=" (EVar "nodes") (EVar "limit")))))) (DoExpr (ETuple (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") (PAs "clauses" (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild)) PWild PWild) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "kept"))) (EApp (EVar "within") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses"))))) (arm PWild () (EVar "False"))))) (EVar "binds")) (EApp (EApp (EVar "filter") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body")))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body"))))))) (EVar "impls")))))))
(DData Private "Sited" () ((variant "Sited" (ConNamed (field "sitedBinds" (TyApp (TyCon "List") (TyCon "CBind"))) (field "sitedEntries" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "sitedUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "sitedTables" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc")))))))) ())
(DTypeSig false "sited" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyCon "Sited")))))))
(DFunDef false "sited" ((PVar "mid") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "binds")) (fa "sitedEntries" (EVar "entries")) (fa "sitedUnfoldings" (EVar "unfoldings")) (fa "sitedTables" (EListLit)))) (EBlock (DoLet false false (PVar "known") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "tables") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "at") (ELam ((PVar "table")) (EApp (EApp (EApp (EVar "siteIn") (EVar "known")) (EVar "tables")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "")))))) (DoLet false false (PVar "sitedBinds") (EApp (EApp (EVar "map") (ELam ((PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EVar "mapBindLocs") (EApp (EVar "at") (EVar "name"))) (EVar "b")))) (EVar "binds"))) (DoLet false false (PVar "sitedEntries") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "mapEntryLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString ""))))) (EVar "entry")))) (EVar "entries"))) (DoLet false false (PVar "sitedUnfoldings") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EVar "name"))) (EVar "row"))) (arm (PCon "ImplEntry" (PVar "method") (PVar "word")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))) (EVar "row")))))) (EVar "unfoldings"))) (DoLet false false (PVar "held") (EUnOp "!" (EVar "tables"))) (DoExpr (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "sitedBinds")) (fa "sitedEntries" (EVar "sitedEntries")) (fa "sitedUnfoldings" (EVar "sitedUnfoldings")) (fa "sitedTables" (EApp (EApp (EVar "map") (ELam ((PVar "table")) (ETuple (EVar "table") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EVar "held"))))))) (EApp (EVar "omKeys") (EVar "held"))))))))))
(DTypeSig false "siteIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))))
(DFunDef false "siteIn" ((PVar "known") (PVar "tables") (PVar "table") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EIf (EApp (EVar "isSome") (EApp (EVar "siteRefOf") (EVar "loc"))) (EVar "loc") (EIf (EApp (EVar "not") (EApp (EVar "sitePackable") (EVar "loc"))) (EVar "noDeclLoc") (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "known")) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "siteRef") (EVar "table")) (EVar "index"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EUnOp "!" (EVar "tables"))))) (DoLet false false (PVar "index") (EApp (EVar "listLen") (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EVar "index")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tables")) (EApp (EApp (EApp (EVar "omInsert") (EVar "table")) (EBinOp "::" (EVar "loc") (EVar "sites"))) (EUnOp "!" (EVar "tables"))))) (DoExpr (EApp (EApp (EVar "siteRef") (EVar "table")) (EVar "index")))))))))))
(DTypeSig false "freshened" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "freshened" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "BinderId" (PVar "m") (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (EVar "acc") (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EVar "freshBinderId") (EVar "m"))) (EVar "acc"))))) (EVar "BM.empty")) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EVar "optionOr") (EVar "bid")) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table"))))))) (EVar "rows")))))
(DTypeSig false "canonical" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "canonical" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PTuple (PVar "table") PWild) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "acc") (PVar "next")) (PCon "BinderId" PWild (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (ETuple (EVar "acc") (EVar "next")) (ETuple (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "next")) (EVar "acc")) (EBinOp "+" (EVar "next") (ELit (LInt 1))))))) (ETuple (EVar "BM.empty") (ELit (LInt 0)))) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" (PVar "m") (PVar "n")) () (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EApp (EVar "BinderId") (EVar "m")) (EVar "ordinal"))) (arm (PCon "None") () (EVar "bid"))))))) (EVar "rows")))))
(DTypeSig false "exposedBodyLimit" (TyCon "Int"))
(DFunDef false "exposedBodyLimit" () (EVar "inlineBudget"))
(DTypeSig false "bodyLimitOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "bodyLimitOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "stringToInt") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "exposedBodyLimit")))))
(DData Public "UnitStore" () ((variant "UnitStore" (ConNamed (field "storeDir" (TyCon "String")) (field "storeCompiler" (TyCon "String")) (field "storeSources" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig true "unitStoreEnv" (TyCon "String"))
(DFunDef false "unitStoreEnv" () (ELit (LString "MEDAKA_UNIT_STORE")))
(DTypeSig true "unitStoreOfEnv" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "UnitStore"))))))
(DFunDef false "unitStoreOfEnv" ((PVar "prelude") (PVar "mods")) (EBlock (DoLet false false (PVar "compiler") (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_COMPILER"))) (arm (PCon "Some" (PVar "named")) ((GBool (EBinOp "/=" (EVar "named") (ELit (LString ""))))) (EVar "named")) (arm PWild () (EApp (EVar "buildFingerprint") (ELit LUnit))))) (DoExpr (EMatch (ETuple (EApp (EVar "getEnv") (EVar "unitStoreEnv")) (EVar "prelude")) (arm (PTuple (PCon "Some" (PVar "dir")) (PCon "Some" (PVar "texts"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EBinOp "/=" (EVar "compiler") (ELit (LString "")))))) (EBlock (DoLet false false (PTuple (PVar "runtimeText") (PVar "coreText")) (EVar "texts")) (DoExpr (EApp (EVar "Some") (ERecordCreate "UnitStore" ((fa "storeDir" (EVar "dir")) (fa "storeCompiler" (EVar "compiler")) (fa "storeSources" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "path") PWild)) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "text"))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "core"))) (EApp (EVar "sha256Hex") (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "runtimeText")) (EApp (EVar "sha256Hex") (EVar "coreText"))))) (EVar "omEmpty"))) (EVar "mods"))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "unitKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "unitKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "decls")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "filterMap") (ELam ((PVar "other")) (EApp (EApp (EVar "map") (ELam ((PVar "digest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces"))))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "==" (EApp (EVar "length") (EVar "seen")) (EApp (EVar "length") (EVar "others"))))) (EApp (EVar "Some") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "mdk-unit-6")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "run") "runKeyConfig") (EVar "mid") (EVar "source")) (EApp (EApp (EApp (EApp (EVar "identityRows") (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls"))) (EVar "seen")))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "interfaceDigest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "interfaceDigest" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "rowsText") (PVar "factsText")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "identityRows") (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls")) (EListLit (EApp (EVar "sha256Hex") (EVar "rowsText")) (EApp (EVar "sha256Hex") (EVar "factsText")) (EApp (EVar "sha256Hex") (EApp (EApp (EVar "observedDecls") (EVar "mid")) (EVar "decls"))))))))
(DTypeSig false "identityRows" (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "identityRows" ((PVar "identity") (PVar "files") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "numbered") (ELam ((PVar "table") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "types"))) (EApp (EVar "sort") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EVar "decls")))) (EVar "omEmpty"))))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (arm (PCon "Some" (PVar "file")) () (EListLit (EApp (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "files")) (EVar "file")))) (arm (PCon "None") () (EListLit)))))))
(DTypeSig false "configText" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "configText" ((PVar "config")) (EApp (EVar "joinNl") (EListLit (EApp (EVar "debug") (EFieldAccess (EVar "config") "interpreted")) (EApp (EVar "debug") (EFieldAccess (EVar "config") "jitted")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EFieldAccess (EVar "config") "noInline")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EFieldAccess (EVar "config") "dumpAfter")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "targetProfileEnv"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMISSION_DESTINATION")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_MATRIX_DIR")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_VICTIM")))))))
(DTypeSig false "storedFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "storedFiles" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PVar "stem") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".ll"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".rows"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".facts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".iface")))))))
(DTypeSig false "storedUnit" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "storedUnit" ((PVar "run") (PVar "key")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rows") (PVar "facts") (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "fileExists") (EVar "ll")) (EApp (EVar "fileExists") (EVar "rows"))) (EApp (EVar "fileExists") (EVar "facts"))) (EMatch (EApp (EVar "readFile") (EVar "iface")) (arm (PCon "Ok" (PVar "digest")) () (EApp (EVar "Some") (ETuple (EVar "ll") (EVar "digest")))) (arm (PCon "Err" PWild) () (EVar "None"))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "readStored" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))
(DFunDef false "readStored" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PTuple PWild (PVar "rowsPath") (PVar "factsPath") PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (ETuple (EApp (EVar "readFile") (EVar "rowsPath")) (EApp (EVar "readFile") (EVar "factsPath"))) (arm (PTuple (PCon "Ok" (PVar "rowsText")) (PCon "Ok" (PVar "factsText"))) () (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "rows")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "factsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": unreadable")))))))))
(DData Private "UnitRun" () ((variant "UnitRun" (ConNamed (field "runDir" (TyCon "String")) (field "runRequirement" (TyCon "ManifestRequirement")) (field "runConfig" (TyCon "PassConfig")) (field "runDomain" (TyCon "RuntimeExternDomain")) (field "runSource" (TyCon "String")) (field "runUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runEntry" (TyCon "String")) (field "runIdentity" (TyCon "PackageIdentity")) (field "runClosures" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "runSorted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runStore" (TyApp (TyCon "Option") (TyCon "UnitStore"))) (field "runKeyConfig" (TyCon "String")) (field "runFiles" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "runBodyLimit" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Private "UnitState" () ((variant "UnitState" (ConNamed (field "stOuts" (TyApp (TyCon "OrdMap") (TyCon "UnitOut"))) (field "stStored" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stIfaces" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stFacts" (TyCon "ProgramFacts")) (field "stFiles" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "emitUnits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "UnitStore")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))
(DFunDef false "emitUnits" ((PVar "dir") (PVar "store") (PVar "requirement") (PVar "config") (PVar "domain") (PVar "facts") (PVar "srcName") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons (PTuple (PVar "mid") PWild) PWild) () (EVar "mid")) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "typeNames") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "units"))))) (DoLet false false (PVar "keyConfig") (EApp (EVar "configText") (EVar "config"))) (DoLet false false (PVar "bodyLimit") (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "files"))) (arm (PCon "None") () (EApp (EVar "refuse") (ELit (LString "units: the program has more types or files than ids")))) (arm (PCon "Some" (PVar "identity")) () (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (EVar "entry")) (EVar "units"))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "requirement")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "units")) (fa "runEntry" (EVar "entry")) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EApp (EVar "omSize") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (EVar "mid")))) (EVar "units"))) (fa "runStore" (EVar "store")) (fa "runKeyConfig" (EVar "keyConfig")) (fa "runFiles" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "file"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "file")) (EVar "acc")))) (EVar "omEmpty")) (EVar "files"))) (fa "runBodyLimit" (EVar "bodyLimit"))))) (DoLet false false (PVar "start") (ERecordCreate "UnitState" ((fa "stOuts" (EVar "omEmpty")) (fa "stStored" (EVar "omEmpty")) (fa "stIfaces" (EVar "omEmpty")) (fa "stFacts" (EVar "facts")) (fa "stFiles" (EListLit))))) (DoLet false false (PVar "jobs") (EApp (EVar "unitJobs") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "jobs") (ELit (LInt 1))) (EApp (EVar "isSome") (EVar "store"))) (EApp (EVar "not") (EApp (EVar "isRoundTrip") (ELit LUnit)))) (EApp (EApp (EApp (EApp (EVar "fillStore") (EVar "run")) (EVar "jobs")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EVar "entry")))) (EVar "units"))) (EVar "start")) (EVar "start"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (ELit (LInt 0))) (EVar "units")) (EVar "filled")))))))))
(DExtern false "medakaUnitFork" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitFailed" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitJoin" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig false "unitJobs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "unitJobs" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_JOBS"))) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "stringToInt") (EVar "text"))))) (arm (PCon "None") () (ELit (LInt 1)))))
(DTypeSig false "fillStore" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "fillStore" ((PVar "run") (PVar "jobs") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "claims") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/claims."))) (EApp (EVar "$core.display") (EApp (EVar "processIdRaw") (ELit LUnit)))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "claims")) (arm (PCon "Err" PWild) () (EVar "state")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "started") (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "startWorker") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state")))) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EVar "jobs")))) (DoLet false false (PVar "worked") (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "started")) (EBinOp "/=" (EApp (EVar "medakaUnitJoin") (ELit LUnit)) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed")))) (DoExpr (EVar "worked"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "claim")) (EApp (EVar "attempted") (EApp (EVar "removeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString ""))))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "claims"))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EVar "claims")))) (DoExpr (ERecordUpdate (EVar "worked") ((fa "stFiles" (EListLit))))))))))))))
(DTypeSig false "attempted" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit")))
(DFunDef false "attempted" (PWild) (ELit LUnit))
(DTypeSig false "startWorker" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Int")))))))
(DFunDef false "startWorker" ((PVar "run") (PVar "claims") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitFork") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 0)))) (DoExpr (ELit (LInt 0)))) (EVar "pid")))))
(DTypeSig false "work" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "work" ((PVar "run") (PVar "claims") (PVar "pending0") (PVar "state0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state")) (EVar "state")) (clause ((PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pass") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "attempt") (EVar "run")) (EVar "claims"))) (EApp (EApp (EApp (EApp (EVar "Pass") (EVar "state")) (EListLit)) (EListLit)) (EVar "False"))) (EVar "pending"))) (DoExpr (EIf (EFieldAccess (EVar "pass") "passMoved") (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")) (EMatch (EFieldAccess (EVar "pass") "passWaiting") (arm (PList) () (EFieldAccess (EVar "pass") "passState")) (arm (PVar "waiting") () (EBlock (DoExpr (EApp (EApp (EVar "awaitStored") (EVar "run")) (EVar "waiting"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")))))))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "state0"))))
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "passState" (TyCon "UnitState")) (field "passLeft" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "passWaiting" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "passMoved" (TyCon "Bool"))))) ())
(DTypeSig false "attempt" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Pass") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect ("IO") None (TyCon "Pass")))))))
(DFunDef false "attempt" ((PVar "run") (PVar "claims") (PVar "pass") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "state") (EFieldAccess (EVar "pass") "passState")) (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "other")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces")))) (EVar "others"))) (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "unitKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key")) (arm (PTuple PWild (PCon "None")) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "digest"))) (PCon "Some" (PVar "k"))) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (ERecordUpdate (EVar "state") ((fa "stStored" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "k")) (EFieldAccess (EVar "state") "stStored"))) (fa "stIfaces" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EFieldAccess (EVar "state") "stIfaces"))))))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "k"))) () (EMatch (EApp (EVar "makeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))) (fa "passWaiting" (EBinOp "::" (ETuple (EVar "mid") (EVar "k")) (EFieldAccess (EVar "pass") "passWaiting")))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "visible")))) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "pass")))) (arm (PCon "Ok" (PVar "ready")) () (EBlock (DoLet false false (PVar "after") (EApp (EVar "Ref") (EVar "ready"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (ELit (LInt 0))) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "key")) (ELam ((PVar "lowered")) (EApp (EApp (EVar "$setRef") (EVar "after")) (EVar "lowered")))) (EVar "ready"))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EFieldAccess (EVar "after") "value"))))))))))))))))))))
(DTypeSig false "awaitStored" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))
(DFunDef false "awaitStored" ((PVar "run") (PVar "waiting")) (ELetGroup ((lgb "poll" (clause ((PLit LUnit)) (EIf (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "key"))) (EApp (EVar "isSome") (EApp (EApp (EVar "storedUnit") (EVar "run")) (EApp (EVar "Some") (EVar "key")))))) (EVar "waiting")) (ELit LUnit) (EMatch (EApp (EVar "medakaUnitFailed") (ELit LUnit)) (arm (PLit (LInt 0)) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EVar "poll") (ELit LUnit))))) (arm (PLit (LInt 2)) () (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (arm PWild () (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed"))))))))) (EApp (EVar "poll") (ELit LUnit))))
(DTypeSig false "refuse" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "message")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "message"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 2))))))
(DTypeSig false "emitFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "emitFrom" ((PVar "run") PWild (PList) (PVar "state")) (EBlock (DoLet false false (PVar "listed") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EVar "reverse") (EFieldAccess (EVar "state") "stFiles"))) (ELit (LString "\n")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/manifest")))) (EVar "listed")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (ELit LUnit))))))
(DFunDef false "emitFrom" ((PVar "run") (PVar "n") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "unitKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key")) (arm (PTuple (PCon "Some" (PTuple (PVar "file") (PVar "digest"))) (PCon "Some" (PVar "k"))) () (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (ERecordUpdate (EVar "state") ((fa "stStored" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "k")) (EFieldAccess (EVar "state") "stStored"))) (fa "stIfaces" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EFieldAccess (EVar "state") "stIfaces"))) (fa "stFiles" (EBinOp "::" (EVar "file") (EFieldAccess (EVar "state") "stFiles"))))))) (arm PWild () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "visible")))) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "n")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "key")) (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EVar "ready")))))))))))
(DTypeSig false "visibleTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "visibleTo" ((PVar "run") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen")))) (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "run") "runUnits") (EFieldAccess (EVar "run") "runSorted"))))))
(DTypeSig false "readBack" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readBack" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readBack" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stOuts"))))) (EMatch (EApp (EApp (EVar "readStored") (EVar "store")) (EVar "key")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state")))))) (arm PWild () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig false "withOut" (TyFun (TyCon "String") (TyFun (TyCon "UnitOut") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withOut" ((PVar "mid") (PVar "out") (PVar "state")) (EBlock (DoLet false false (PVar "facts") (EFieldAccess (EVar "state") "stFacts")) (DoExpr (ERecordUpdate (EVar "state") ((fa "stOuts" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "out")) (EFieldAccess (EVar "state") "stOuts"))) (fa "stFacts" (ERecordUpdate (EVar "facts") ((fa "pfBinders" (EApp (EApp (EVar "map") (EApp (EVar "addBinderRows") (EFieldAccess (EFieldAccess (EVar "out") "outRows") "urBinders"))) (EFieldAccess (EVar "facts") "pfBinders")))))))))))
(DTypeSig false "lowerOne" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "lowerOne" ((PVar "run") (PVar "n") (PTuple (PVar "mid") (PVar "decls")) (PVar "visible") (PVar "key") (PVar "next") (PVar "state")) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "other") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stOuts")) (arm (PCon "Some" (PVar "out")) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (EVar "out"))) (arm PWild () (EListLit))))) (EVar "visible"))) (DoLet false false (PVar "foreign") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "out")) (ELet false PWild (EAnnot (EVar "out") (TyCon "UnitOut")) (EApp (EApp (EVar "addUnitFacts") (EVar "acc")) (EFieldAccess (EVar "out") "outFacts"))))) (EVar "noUnitFacts")) (EVar "imported"))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "unitDeclarations") (EVar "mid")) (EVar "visible"))) (DoLet false false (PTuple (PVar "lowered") (PVar "optimised")) (EApp (EApp (EApp (EApp (EVar "lowerUnit") (EApp (EApp (EVar "unitRows") (EVar "mid")) (EApp (EVar "rowsOver") (EVar "imported")))) (EFieldAccess (EVar "run") "runConfig")) (EFieldAccess (EVar "state") "stFacts")) (EVar "declarations"))) (DoLet false false (PCon "CProgram" (PVar "binds") (PVar "ctorArities") (PVar "ctorTypes") (PVar "impls") (PVar "contexts") (PVar "declFacts")) (EVar "lowered")) (DoLet false false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))) (EVar "contexts")) (EVar "declFacts"))) (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PTuple (PVar "exposedBinds") (PVar "exposedEntries")) (EApp (EApp (EApp (EVar "exposed") (EVar "run")) (EVar "declarations")) (EVar "optimised"))) (DoLet false false (PVar "handed") (EApp (EApp (EApp (EApp (EVar "sited") (EVar "mid")) (EVar "exposedBinds")) (EVar "exposedEntries")) (EApp (EApp (EVar "unfoldingRows") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "lowered")))) (DoLet false false (PVar "input") (EApp (EApp (EApp (EApp (EVar "withUnit") (EVar "isEntry")) (EVar "foreign")) (EFieldAccess (EVar "handed") "sitedTables")) (EApp (EApp (EVar "withSelfChecks") (EVar "False")) (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "declarations"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runRequirement") (EVar "RawUnchecked"))) (EFieldAccess (EVar "run") "runDomain")) (EApp (EVar "ctorFieldTypeNames") (EVar "declarations"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EFieldAccess (EVar "run") "runSource")))))) (DoLet false false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "program"))) (DoLet false false (PVar "clash") (EApp (EVar "numTestClash") (EApp (EApp (EVar "map") (EVar "entryKey")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))))) (DoExpr (EMatch (ETuple (EVar "clash") (EApp (EApp (EVar "strangers") (EVar "run")) (EVar "plan"))) (arm (PTuple (PCon "Some" (PVar "instance")) PWild) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": the instance "))) (EApp (EVar "$core.display") (EVar "instance"))) (ELit (LString " has the dictionary header of `Num Int`, which units tell apart by it; build the program whole"))))) (arm (PTuple PWild (PAs "names" (PCons PWild PWild))) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": no program-wide id for "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "emitUnit") (EVar "input")) (EVar "plan")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects"))) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "told"))) () (EBlock (DoLet false false (PVar "ownPlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "lowered"))) (DoExpr (EMatch (EApp (EApp (EVar "planPackage") (EVar "ownPlan")) (EVar "lowered")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EVar "defects")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "described")) () (EBlock (DoLet false false (PVar "rows") (ERecordCreate "UnitRows" ((fa "urBindings" (EApp (EVar "planBindings") (EVar "described"))) (fa "urInstances" (EApp (EApp (EVar "linkedInstancesOf") (EFieldAccess (EVar "described") "instances")) (EFieldAccess (EVar "described") "methods"))) (fa "urUnfoldings" (EFieldAccess (EVar "handed") "sitedUnfoldings")) (fa "urBinds" (EFieldAccess (EVar "handed") "sitedBinds")) (fa "urEntries" (EFieldAccess (EVar "handed") "sitedEntries")) (fa "urBinders" (EApp (EApp (EVar "filterMap") (EApp (EVar "binderRowIn") (EFieldAccess (EFieldAccess (EVar "state") "stFacts") "pfBinders"))) (EApp (EApp (EVar "bodyBinderIds") (EVar "exposedBinds")) (EVar "exposedEntries"))))))) (DoLet false false (PVar "isStored") (EBinOp "||" (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "isRoundTrip") (ELit LUnit)))) (DoLet false false (PVar "rowsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EVar "rows"))) (ELit (LString "")))) (DoLet false false (PVar "factsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EVar "told")) (ELit (LString "")))) (DoLet false false (PVar "digest") (EApp (EApp (EApp (EApp (EApp (EVar "interfaceDigest") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "rowsText")) (EVar "factsText"))) (DoLet false false (PVar "files") (EIf (EVar "isEntry") (EBlock (DoExpr (EApp (EVar "putStr") (EVar "text"))) (DoExpr (EApp (EVar "Ok") (EListLit)))) (EApp (EApp (EApp (EApp (EVar "written") (EVar "run")) (EVar "n")) (EVar "key")) (EListLit (EVar "text") (EVar "rowsText") (EVar "factsText") (EVar "digest"))))) (DoExpr (EMatch (EVar "files") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "file")) () (EMatch (EApp (EApp (EApp (EApp (EVar "handedOn") (EVar "rows")) (EVar "told")) (EVar "rowsText")) (EVar "factsText")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "out")) () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state"))) (DoExpr (EApp (EVar "next") (ERecordUpdate (EVar "after") ((fa "stFiles" (EBinOp "++" (EVar "file") (EFieldAccess (EVar "after") "stFiles"))) (fa "stIfaces" (EIf (EApp (EVar "isSome") (EVar "key")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EFieldAccess (EVar "after") "stIfaces")) (EFieldAccess (EVar "after") "stIfaces")))))))))))))))))))))))))
(DTypeSig false "written" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "written" ((PVar "run") (PVar "n") (PVar "key") (PVar "texts")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key") (EVar "texts")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k")) (PList (PVar "text") (PVar "rowsText") (PVar "factsText") (PVar "digest"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rowsPath") (PVar "factsPath") (PVar "ifacePath")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoExpr (EApp (EApp (EVar "map") (ELam (PWild) (EListLit (EVar "ll")))) (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "ll") (EVar "text")) (ETuple (EVar "rowsPath") (EVar "rowsText")) (ETuple (EVar "factsPath") (EVar "factsText")) (ETuple (EVar "ifacePath") (EVar "digest")))))))) (arm (PTuple PWild PWild (PCons (PVar "text") PWild)) () (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/u"))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "n")))) (ELit (LString ".ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "text")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EListLit (EVar "file")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "not written: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "reason")))) (ELit (LString ""))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "not written: no text"))))))
(DTypeSig false "isRoundTrip" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRoundTrip" ((PLit LUnit)) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_ROUNDTRIP"))) (EApp (EVar "Some") (ELit (LString "1")))))
(DTypeSig false "handedOn" (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))))
(DFunDef false "handedOn" ((PVar "rows") (PVar "told") (PVar "rowsText") (PVar "factsText")) (EIf (EApp (EVar "isRoundTrip") (ELit LUnit)) (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "back")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "back"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "rows do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "facts do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "told")))))))
(DTypeSig false "strangers" (TyFun (TyCon "UnitRun") (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "strangers" ((PVar "run") (PVar "plan")) (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "planned")) () (EBlock (DoLet false false (PVar "found") (EAnnot (EVar "planned") (TyCon "IdentityPlan"))) (DoLet false false (PVar "known") (EFieldAccess (EVar "run") "runIdentity")) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "types")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "types"))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "files")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "files")))) (EListLit) (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "types"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "types"))) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "files"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "files"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "PackageIdentity" false) (mem "planNamedIdentity" false) (mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackageBindingKind" true) (mem "PackagePlan" false) (mem "planPackage" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("driver" "prelude_write") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "observedDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "entryKey" false) (mem "entryMethod" false) (mem "exposeBodies" false) (mem "LinkedBinding" true) (mem "LinkedRows" false) (mem "LinkedUnfolding" true) (mem "linkedRowsOf" false) (mem "siteRef" false) (mem "siteRefOf" false) (mem "UnfoldTarget" true) (mem "unitRows" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "ctorFieldTypeNames" false) (mem "lowerUnit" false) (mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "numTestClash" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindLocs" false) (mem "mapEntryLocs" false) (mem "mapUnfoldingLocs" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "inlineBudget" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "unfoldingRows" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "LintWhen" true) (mem "PassConfig" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "nodeCount" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false) (mem "decodeUnitRows" false) (mem "encodeUnitRows" false) (mem "renumberUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "UnitFacts" false) (mem "addUnitFacts" false) (mem "decodeUnitFacts" false) (mem "emitUnit" false) (mem "encodeUnitFacts" false) (mem "makeEmitInput" false) (mem "noUnitFacts" false) (mem "unitImplHeads" false) (mem "withNoInlineFns" false) (mem "withSelfChecks" false) (mem "withUnit" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "addBinderRows" false) (mem "binderRowIn" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DTypeSig false "unitDeclarations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "unitDeclarations" ((PVar "mid") (PVar "units")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "==" (EVar "other") (EVar "mid")) (EVar "decls") (EApp (EApp (EMethodRef "filter") (EVar "bodiless")) (EVar "decls"))))) (EVar "units")))
(DTypeSig false "bodiless" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bodiless" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bodiless") (EVar "inner")))
(DFunDef false "bodiless" ((PRec "DData" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DNewtype" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DExtern" PWild)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "bodiless" (PWild) (EVar "False"))
(DTypeSig false "importClosures" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "importClosures" ((PVar "entry") (PVar "units")) (EBlock (DoLet false false (PVar "every") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "units"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EIf (EBinOp "==" (EVar "mid") (EVar "entry")) (EVar "every") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "set") (PVar "dep")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "acc")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "more"))) (EVar "set"))) (arm (PCon "None") () (EVar "set"))))) (EApp (EApp (EVar "omFromNames") (EListLit (EVar "mid") (ELit (LString "core")))) (EVar "omEmpty"))) (EApp (EVar "useModuleIds") (EVar "decls"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "seen")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units")))))
(DData Private "UnitOut" () ((variant "UnitOut" (ConNamed (field "outRows" (TyCon "UnitRows")) (field "outFacts" (TyCon "UnitFacts"))))) ())
(DTypeSig false "rowsOver" (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyCon "LinkedRows")))
(DFunDef false "rowsOver" ((PVar "outs")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (EFieldAccess (EAnnot (EVar "out") (TyCon "UnitOut")) "outRows"))) (EVar "outs"))) (DoExpr (EApp (EApp (EApp (EVar "exposeBodies") (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBindings"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urInstances"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urUnfoldings"))) (EVar "rows")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urBinds"))) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "UnitRows")) "urEntries"))) (EVar "rows"))))))
(DTypeSig false "planBindings" (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "LinkedBinding"))))
(DFunDef false "planBindings" ((PVar "described")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EVar "described") "bindings")))
(DTypeSig false "exposed" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "exposed" ((PVar "run") (PVar "declarations") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "omEmpty"))) (DoLet false false (PVar "within") (ELam ((PVar "nodes")) (EMatch (EFieldAccess (EVar "run") "runBodyLimit") (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "limit")) () (EBinOp "<=" (EVar "nodes") (EVar "limit")))))) (DoExpr (ETuple (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") (PAs "clauses" (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild)) PWild PWild) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "kept"))) (EApp (EVar "within") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses"))))) (arm PWild () (EVar "False"))))) (EVar "binds")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body")))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body"))))))) (EVar "impls")))))))
(DData Private "Sited" () ((variant "Sited" (ConNamed (field "sitedBinds" (TyApp (TyCon "List") (TyCon "CBind"))) (field "sitedEntries" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "sitedUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "sitedTables" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc")))))))) ())
(DTypeSig false "sited" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyCon "Sited")))))))
(DFunDef false "sited" ((PVar "mid") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "binds")) (fa "sitedEntries" (EVar "entries")) (fa "sitedUnfoldings" (EVar "unfoldings")) (fa "sitedTables" (EListLit)))) (EBlock (DoLet false false (PVar "known") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "tables") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "at") (ELam ((PVar "table")) (EApp (EApp (EApp (EVar "siteIn") (EVar "known")) (EVar "tables")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "")))))) (DoLet false false (PVar "sitedBinds") (EApp (EApp (EMethodRef "map") (ELam ((PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EVar "mapBindLocs") (EApp (EVar "at") (EVar "name"))) (EVar "b")))) (EVar "binds"))) (DoLet false false (PVar "sitedEntries") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "mapEntryLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString ""))))) (EVar "entry")))) (EVar "entries"))) (DoLet false false (PVar "sitedUnfoldings") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EVar "name"))) (EVar "row"))) (arm (PCon "ImplEntry" (PVar "method") (PVar "word")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))) (EVar "row")))))) (EVar "unfoldings"))) (DoLet false false (PVar "held") (EUnOp "!" (EVar "tables"))) (DoExpr (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "sitedBinds")) (fa "sitedEntries" (EVar "sitedEntries")) (fa "sitedUnfoldings" (EVar "sitedUnfoldings")) (fa "sitedTables" (EApp (EApp (EMethodRef "map") (ELam ((PVar "table")) (ETuple (EVar "table") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EVar "held"))))))) (EApp (EVar "omKeys") (EVar "held"))))))))))
(DTypeSig false "siteIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))))
(DFunDef false "siteIn" ((PVar "known") (PVar "tables") (PVar "table") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EIf (EApp (EVar "isSome") (EApp (EVar "siteRefOf") (EVar "loc"))) (EVar "loc") (EIf (EApp (EVar "not") (EApp (EVar "sitePackable") (EVar "loc"))) (EVar "noDeclLoc") (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "known")) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "siteRef") (EVar "table")) (EMethodRef "index"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EUnOp "!" (EVar "tables"))))) (DoLet false false (PVar "index") (EApp (EVar "listLen") (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EMethodRef "index")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tables")) (EApp (EApp (EApp (EVar "omInsert") (EVar "table")) (EBinOp "::" (EVar "loc") (EVar "sites"))) (EUnOp "!" (EVar "tables"))))) (DoExpr (EApp (EApp (EVar "siteRef") (EVar "table")) (EMethodRef "index")))))))))))
(DTypeSig false "freshened" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "freshened" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "BinderId" (PVar "m") (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (EVar "acc") (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EVar "freshBinderId") (EVar "m"))) (EVar "acc"))))) (EVar "BM.empty")) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EVar "optionOr") (EVar "bid")) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table"))))))) (EVar "rows")))))
(DTypeSig false "canonical" (TyFun (TyCon "UnitRows") (TyCon "UnitRows")))
(DFunDef false "canonical" ((PVar "rows")) (EBlock (DoLet false false (PVar "ids") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EAnnot (EVar "r") (TyCon "BinderRow")) "brId"))) (EFieldAccess (EVar "rows") "urBinders")) (EApp (EApp (EVar "bodyBinderIds") (EFieldAccess (EVar "rows") "urBinds")) (EFieldAccess (EVar "rows") "urEntries")))) (DoLet false false (PTuple (PVar "table") PWild) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "acc") (PVar "next")) (PCon "BinderId" PWild (PVar "n"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "isSome") (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "acc")))) (ETuple (EVar "acc") (EVar "next")) (ETuple (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "next")) (EVar "acc")) (EBinOp "+" (EVar "next") (ELit (LInt 1))))))) (ETuple (EVar "BM.empty") (ELit (LInt 0)))) (EVar "ids"))) (DoExpr (EApp (EApp (EVar "renumberUnitRows") (ELam ((PVar "bid")) (EMatch (EVar "bid") (arm (PCon "BinderId" (PVar "m") (PVar "n")) () (EMatch (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "table")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EApp (EVar "BinderId") (EVar "m")) (EVar "ordinal"))) (arm (PCon "None") () (EVar "bid"))))))) (EVar "rows")))))
(DTypeSig false "exposedBodyLimit" (TyCon "Int"))
(DFunDef false "exposedBodyLimit" () (EVar "inlineBudget"))
(DTypeSig false "bodyLimitOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "bodyLimitOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "stringToInt") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "exposedBodyLimit")))))
(DData Public "UnitStore" () ((variant "UnitStore" (ConNamed (field "storeDir" (TyCon "String")) (field "storeCompiler" (TyCon "String")) (field "storeSources" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig true "unitStoreEnv" (TyCon "String"))
(DFunDef false "unitStoreEnv" () (ELit (LString "MEDAKA_UNIT_STORE")))
(DTypeSig true "unitStoreOfEnv" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "UnitStore"))))))
(DFunDef false "unitStoreOfEnv" ((PVar "prelude") (PVar "mods")) (EBlock (DoLet false false (PVar "compiler") (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_COMPILER"))) (arm (PCon "Some" (PVar "named")) ((GBool (EBinOp "/=" (EVar "named") (ELit (LString ""))))) (EVar "named")) (arm PWild () (EApp (EVar "buildFingerprint") (ELit LUnit))))) (DoExpr (EMatch (ETuple (EApp (EVar "getEnv") (EVar "unitStoreEnv")) (EVar "prelude")) (arm (PTuple (PCon "Some" (PVar "dir")) (PCon "Some" (PVar "texts"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EBinOp "/=" (EVar "compiler") (ELit (LString "")))))) (EBlock (DoLet false false (PTuple (PVar "runtimeText") (PVar "coreText")) (EVar "texts")) (DoExpr (EApp (EVar "Some") (ERecordCreate "UnitStore" ((fa "storeDir" (EVar "dir")) (fa "storeCompiler" (EVar "compiler")) (fa "storeSources" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "path") PWild)) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "text"))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "core"))) (EApp (EVar "sha256Hex") (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "runtimeText")) (EApp (EVar "sha256Hex") (EVar "coreText"))))) (EVar "omEmpty"))) (EVar "mods"))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "unitKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "unitKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "decls")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))))) (DoLet false false (PVar "seen") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "other")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "digest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces"))))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "==" (EApp (EMethodRef "length") (EVar "seen")) (EApp (EMethodRef "length") (EVar "others"))))) (EApp (EVar "Some") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "mdk-unit-6")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EVar "run") "runKeyConfig") (EVar "mid") (EVar "source")) (EApp (EApp (EApp (EApp (EVar "identityRows") (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls"))) (EVar "seen")))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "interfaceDigest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "interfaceDigest" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "rowsText") (PVar "factsText")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "identityRows") (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls")) (EListLit (EApp (EVar "sha256Hex") (EVar "rowsText")) (EApp (EVar "sha256Hex") (EVar "factsText")) (EApp (EVar "sha256Hex") (EApp (EApp (EVar "observedDecls") (EVar "mid")) (EVar "decls"))))))))
(DTypeSig false "identityRows" (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "identityRows" ((PVar "identity") (PVar "files") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "numbered") (ELam ((PVar "table") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "types"))) (EApp (EVar "sort") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EVar "decls")))) (EVar "omEmpty"))))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (arm (PCon "Some" (PVar "file")) () (EListLit (EApp (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "files")) (EVar "file")))) (arm (PCon "None") () (EListLit)))))))
(DTypeSig false "configText" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "configText" ((PVar "config")) (EApp (EVar "joinNl") (EListLit (EApp (EMethodRef "debug") (EFieldAccess (EVar "config") "interpreted")) (EApp (EMethodRef "debug") (EFieldAccess (EVar "config") "jitted")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EFieldAccess (EVar "config") "noInline")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EFieldAccess (EVar "config") "dumpAfter")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "targetProfileEnv"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMISSION_DESTINATION")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_MATRIX_DIR")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_VICTIM")))))))
(DTypeSig false "storedFiles" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "storedFiles" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PVar "stem") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "store") "storeDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".ll"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".rows"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".facts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".iface")))))))
(DTypeSig false "storedUnit" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "storedUnit" ((PVar "run") (PVar "key")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rows") (PVar "facts") (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "fileExists") (EVar "ll")) (EApp (EVar "fileExists") (EVar "rows"))) (EApp (EVar "fileExists") (EVar "facts"))) (EMatch (EApp (EVar "readFile") (EVar "iface")) (arm (PCon "Ok" (PVar "digest")) () (EApp (EVar "Some") (ETuple (EVar "ll") (EVar "digest")))) (arm (PCon "Err" PWild) () (EVar "None"))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "readStored" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))
(DFunDef false "readStored" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PTuple PWild (PVar "rowsPath") (PVar "factsPath") PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (ETuple (EApp (EVar "readFile") (EVar "rowsPath")) (EApp (EVar "readFile") (EVar "factsPath"))) (arm (PTuple (PCon "Ok" (PVar "rowsText")) (PCon "Ok" (PVar "factsText"))) () (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "rows")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "factsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": unreadable")))))))))
(DData Private "UnitRun" () ((variant "UnitRun" (ConNamed (field "runDir" (TyCon "String")) (field "runRequirement" (TyCon "ManifestRequirement")) (field "runConfig" (TyCon "PassConfig")) (field "runDomain" (TyCon "RuntimeExternDomain")) (field "runSource" (TyCon "String")) (field "runUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runEntry" (TyCon "String")) (field "runIdentity" (TyCon "PackageIdentity")) (field "runClosures" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "runSorted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runStore" (TyApp (TyCon "Option") (TyCon "UnitStore"))) (field "runKeyConfig" (TyCon "String")) (field "runFiles" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "runBodyLimit" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Private "UnitState" () ((variant "UnitState" (ConNamed (field "stOuts" (TyApp (TyCon "OrdMap") (TyCon "UnitOut"))) (field "stStored" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stIfaces" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stFacts" (TyCon "ProgramFacts")) (field "stFiles" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "emitUnits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "UnitStore")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))
(DFunDef false "emitUnits" ((PVar "dir") (PVar "store") (PVar "requirement") (PVar "config") (PVar "domain") (PVar "facts") (PVar "srcName") (PVar "files") (PVar "units")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons (PTuple (PVar "mid") PWild) PWild) () (EVar "mid")) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "typeNames") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "units"))))) (DoLet false false (PVar "keyConfig") (EApp (EVar "configText") (EVar "config"))) (DoLet false false (PVar "bodyLimit") (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "files"))) (arm (PCon "None") () (EApp (EVar "refuse") (ELit (LString "units: the program has more types or files than ids")))) (arm (PCon "Some" (PVar "identity")) () (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (EVar "entry")) (EVar "units"))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "requirement")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "units")) (fa "runEntry" (EVar "entry")) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EApp (EVar "omSize") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (EVar "mid")))) (EVar "units"))) (fa "runStore" (EVar "store")) (fa "runKeyConfig" (EVar "keyConfig")) (fa "runFiles" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "file"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "file")) (EVar "acc")))) (EVar "omEmpty")) (EVar "files"))) (fa "runBodyLimit" (EVar "bodyLimit"))))) (DoLet false false (PVar "start") (ERecordCreate "UnitState" ((fa "stOuts" (EVar "omEmpty")) (fa "stStored" (EVar "omEmpty")) (fa "stIfaces" (EVar "omEmpty")) (fa "stFacts" (EVar "facts")) (fa "stFiles" (EListLit))))) (DoLet false false (PVar "jobs") (EApp (EVar "unitJobs") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "jobs") (ELit (LInt 1))) (EApp (EVar "isSome") (EVar "store"))) (EApp (EVar "not") (EApp (EVar "isRoundTrip") (ELit LUnit)))) (EApp (EApp (EApp (EApp (EVar "fillStore") (EVar "run")) (EVar "jobs")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EVar "entry")))) (EVar "units"))) (EVar "start")) (EVar "start"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (ELit (LInt 0))) (EVar "units")) (EVar "filled")))))))))
(DExtern false "medakaUnitFork" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitFailed" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitJoin" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig false "unitJobs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "unitJobs" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_JOBS"))) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "stringToInt") (EVar "text"))))) (arm (PCon "None") () (ELit (LInt 1)))))
(DTypeSig false "fillStore" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "fillStore" ((PVar "run") (PVar "jobs") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "claims") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/claims."))) (EApp (EVar "$core.display") (EApp (EVar "processIdRaw") (ELit LUnit)))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "claims")) (arm (PCon "Err" PWild) () (EVar "state")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "started") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "startWorker") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state")))) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EVar "jobs")))) (DoLet false false (PVar "worked") (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "started")) (EBinOp "/=" (EApp (EVar "medakaUnitJoin") (ELit LUnit)) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed")))) (DoExpr (EVar "worked"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "claim")) (EApp (EVar "attempted") (EApp (EVar "removeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString ""))))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "claims"))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EVar "claims")))) (DoExpr (ERecordUpdate (EVar "worked") ((fa "stFiles" (EListLit))))))))))))))
(DTypeSig false "attempted" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit")))
(DFunDef false "attempted" (PWild) (ELit LUnit))
(DTypeSig false "startWorker" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Int")))))))
(DFunDef false "startWorker" ((PVar "run") (PVar "claims") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitFork") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 0)))) (DoExpr (ELit (LInt 0)))) (EVar "pid")))))
(DTypeSig false "work" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "work" ((PVar "run") (PVar "claims") (PVar "pending0") (PVar "state0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state")) (EVar "state")) (clause ((PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pass") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "attempt") (EVar "run")) (EVar "claims"))) (EApp (EApp (EApp (EApp (EVar "Pass") (EVar "state")) (EListLit)) (EListLit)) (EVar "False"))) (EVar "pending"))) (DoExpr (EIf (EFieldAccess (EVar "pass") "passMoved") (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")) (EMatch (EFieldAccess (EVar "pass") "passWaiting") (arm (PList) () (EFieldAccess (EVar "pass") "passState")) (arm (PVar "waiting") () (EBlock (DoExpr (EApp (EApp (EVar "awaitStored") (EVar "run")) (EVar "waiting"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")))))))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "state0"))))
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "passState" (TyCon "UnitState")) (field "passLeft" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "passWaiting" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "passMoved" (TyCon "Bool"))))) ())
(DTypeSig false "attempt" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Pass") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect ("IO") None (TyCon "Pass")))))))
(DFunDef false "attempt" ((PVar "run") (PVar "claims") (PVar "pass") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "state") (EFieldAccess (EVar "pass") "passState")) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "other")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces")))) (EVar "others"))) (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "unitKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key")) (arm (PTuple PWild (PCon "None")) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "digest"))) (PCon "Some" (PVar "k"))) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (ERecordUpdate (EVar "state") ((fa "stStored" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "k")) (EFieldAccess (EVar "state") "stStored"))) (fa "stIfaces" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EFieldAccess (EVar "state") "stIfaces"))))))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "k"))) () (EMatch (EApp (EVar "makeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))) (fa "passWaiting" (EBinOp "::" (ETuple (EVar "mid") (EVar "k")) (EFieldAccess (EVar "pass") "passWaiting")))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "visible")))) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "pass")))) (arm (PCon "Ok" (PVar "ready")) () (EBlock (DoLet false false (PVar "after") (EApp (EVar "Ref") (EVar "ready"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (ELit (LInt 0))) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "key")) (ELam ((PVar "lowered")) (EApp (EApp (EVar "$setRef") (EVar "after")) (EVar "lowered")))) (EVar "ready"))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EFieldAccess (EVar "after") "value"))))))))))))))))))))
(DTypeSig false "awaitStored" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))
(DFunDef false "awaitStored" ((PVar "run") (PVar "waiting")) (ELetGroup ((lgb "poll" (clause ((PLit LUnit)) (EIf (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "key"))) (EApp (EVar "isSome") (EApp (EApp (EVar "storedUnit") (EVar "run")) (EApp (EVar "Some") (EVar "key")))))) (EVar "waiting")) (ELit LUnit) (EMatch (EApp (EVar "medakaUnitFailed") (ELit LUnit)) (arm (PLit (LInt 0)) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EVar "poll") (ELit LUnit))))) (arm (PLit (LInt 2)) () (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (arm PWild () (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed"))))))))) (EApp (EVar "poll") (ELit LUnit))))
(DTypeSig false "refuse" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "message")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "message"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 2))))))
(DTypeSig false "emitFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "emitFrom" ((PVar "run") PWild (PList) (PVar "state")) (EBlock (DoLet false false (PVar "listed") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EVar "reverse") (EFieldAccess (EVar "state") "stFiles"))) (ELit (LString "\n")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/manifest")))) (EVar "listed")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (ELit LUnit))))))
(DFunDef false "emitFrom" ((PVar "run") (PVar "n") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "unitKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key")) (arm (PTuple (PCon "Some" (PTuple (PVar "file") (PVar "digest"))) (PCon "Some" (PVar "k"))) () (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (ERecordUpdate (EVar "state") ((fa "stStored" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "k")) (EFieldAccess (EVar "state") "stStored"))) (fa "stIfaces" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EFieldAccess (EVar "state") "stIfaces"))) (fa "stFiles" (EBinOp "::" (EVar "file") (EFieldAccess (EVar "state") "stFiles"))))))) (arm PWild () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "visible")))) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "n")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "key")) (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EVar "ready")))))))))))
(DTypeSig false "visibleTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "visibleTo" ((PVar "run") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen")))) (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EFieldAccess (EVar "run") "runUnits") (EFieldAccess (EVar "run") "runSorted"))))))
(DTypeSig false "readBack" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readBack" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readBack" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stOuts"))))) (EMatch (EApp (EApp (EVar "readStored") (EVar "store")) (EVar "key")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state")))))) (arm PWild () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig false "withOut" (TyFun (TyCon "String") (TyFun (TyCon "UnitOut") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withOut" ((PVar "mid") (PVar "out") (PVar "state")) (EBlock (DoLet false false (PVar "facts") (EFieldAccess (EVar "state") "stFacts")) (DoExpr (ERecordUpdate (EVar "state") ((fa "stOuts" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "out")) (EFieldAccess (EVar "state") "stOuts"))) (fa "stFacts" (ERecordUpdate (EVar "facts") ((fa "pfBinders" (EApp (EApp (EMethodRef "map") (EApp (EVar "addBinderRows") (EFieldAccess (EFieldAccess (EVar "out") "outRows") "urBinders"))) (EFieldAccess (EVar "facts") "pfBinders")))))))))))
(DTypeSig false "lowerOne" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "lowerOne" ((PVar "run") (PVar "n") (PTuple (PVar "mid") (PVar "decls")) (PVar "visible") (PVar "key") (PVar "next") (PVar "state")) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "other") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stOuts")) (arm (PCon "Some" (PVar "out")) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (EVar "out"))) (arm PWild () (EListLit))))) (EVar "visible"))) (DoLet false false (PVar "foreign") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "out")) (ELet false PWild (EAnnot (EVar "out") (TyCon "UnitOut")) (EApp (EApp (EVar "addUnitFacts") (EVar "acc")) (EFieldAccess (EVar "out") "outFacts"))))) (EVar "noUnitFacts")) (EVar "imported"))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "unitDeclarations") (EVar "mid")) (EVar "visible"))) (DoLet false false (PTuple (PVar "lowered") (PVar "optimised")) (EApp (EApp (EApp (EApp (EVar "lowerUnit") (EApp (EApp (EVar "unitRows") (EVar "mid")) (EApp (EVar "rowsOver") (EVar "imported")))) (EFieldAccess (EVar "run") "runConfig")) (EFieldAccess (EVar "state") "stFacts")) (EVar "declarations"))) (DoLet false false (PCon "CProgram" (PVar "binds") (PVar "ctorArities") (PVar "ctorTypes") (PVar "impls") (PVar "contexts") (PVar "declFacts")) (EVar "lowered")) (DoLet false false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))) (EVar "contexts")) (EVar "declFacts"))) (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PTuple (PVar "exposedBinds") (PVar "exposedEntries")) (EApp (EApp (EApp (EVar "exposed") (EVar "run")) (EVar "declarations")) (EVar "optimised"))) (DoLet false false (PVar "handed") (EApp (EApp (EApp (EApp (EVar "sited") (EVar "mid")) (EVar "exposedBinds")) (EVar "exposedEntries")) (EApp (EApp (EVar "unfoldingRows") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "lowered")))) (DoLet false false (PVar "input") (EApp (EApp (EApp (EApp (EVar "withUnit") (EVar "isEntry")) (EVar "foreign")) (EFieldAccess (EVar "handed") "sitedTables")) (EApp (EApp (EVar "withSelfChecks") (EVar "False")) (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "declarations"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runRequirement") (EVar "RawUnchecked"))) (EFieldAccess (EVar "run") "runDomain")) (EApp (EVar "ctorFieldTypeNames") (EVar "declarations"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EFieldAccess (EVar "run") "runSource")))))) (DoLet false false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "program"))) (DoLet false false (PVar "clash") (EApp (EVar "numTestClash") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))))) (DoExpr (EMatch (ETuple (EVar "clash") (EApp (EApp (EVar "strangers") (EVar "run")) (EVar "plan"))) (arm (PTuple (PCon "Some" (PVar "instance")) PWild) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": the instance "))) (EApp (EVar "$core.display") (EVar "instance"))) (ELit (LString " has the dictionary header of `Num Int`, which units tell apart by it; build the program whole"))))) (arm (PTuple PWild (PAs "names" (PCons PWild PWild))) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": no program-wide id for "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "emitUnit") (EVar "input")) (EVar "plan")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects"))) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "told"))) () (EBlock (DoLet false false (PVar "ownPlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "lowered"))) (DoExpr (EMatch (EApp (EApp (EVar "planPackage") (EVar "ownPlan")) (EVar "lowered")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EVar "defects")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "described")) () (EBlock (DoLet false false (PVar "rows") (ERecordCreate "UnitRows" ((fa "urBindings" (EApp (EVar "planBindings") (EVar "described"))) (fa "urInstances" (EApp (EApp (EVar "linkedInstancesOf") (EFieldAccess (EVar "described") "instances")) (EFieldAccess (EVar "described") "methods"))) (fa "urUnfoldings" (EFieldAccess (EVar "handed") "sitedUnfoldings")) (fa "urBinds" (EFieldAccess (EVar "handed") "sitedBinds")) (fa "urEntries" (EFieldAccess (EVar "handed") "sitedEntries")) (fa "urBinders" (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "binderRowIn") (EFieldAccess (EFieldAccess (EVar "state") "stFacts") "pfBinders"))) (EApp (EApp (EVar "bodyBinderIds") (EVar "exposedBinds")) (EVar "exposedEntries"))))))) (DoLet false false (PVar "isStored") (EBinOp "||" (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "isRoundTrip") (ELit LUnit)))) (DoLet false false (PVar "rowsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EVar "rows"))) (ELit (LString "")))) (DoLet false false (PVar "factsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EVar "told")) (ELit (LString "")))) (DoLet false false (PVar "digest") (EApp (EApp (EApp (EApp (EApp (EVar "interfaceDigest") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "rowsText")) (EVar "factsText"))) (DoLet false false (PVar "files") (EIf (EVar "isEntry") (EBlock (DoExpr (EApp (EVar "putStr") (EVar "text"))) (DoExpr (EApp (EVar "Ok") (EListLit)))) (EApp (EApp (EApp (EApp (EVar "written") (EVar "run")) (EVar "n")) (EVar "key")) (EListLit (EVar "text") (EVar "rowsText") (EVar "factsText") (EVar "digest"))))) (DoExpr (EMatch (EVar "files") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "file")) () (EMatch (EApp (EApp (EApp (EApp (EVar "handedOn") (EVar "rows")) (EVar "told")) (EVar "rowsText")) (EVar "factsText")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "out")) () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state"))) (DoExpr (EApp (EVar "next") (ERecordUpdate (EVar "after") ((fa "stFiles" (EBinOp "++" (EVar "file") (EFieldAccess (EVar "after") "stFiles"))) (fa "stIfaces" (EIf (EApp (EVar "isSome") (EVar "key")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EFieldAccess (EVar "after") "stIfaces")) (EFieldAccess (EVar "after") "stIfaces")))))))))))))))))))))))))
(DTypeSig false "written" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "written" ((PVar "run") (PVar "n") (PVar "key") (PVar "texts")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key") (EVar "texts")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k")) (PList (PVar "text") (PVar "rowsText") (PVar "factsText") (PVar "digest"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rowsPath") (PVar "factsPath") (PVar "ifacePath")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam (PWild) (EListLit (EVar "ll")))) (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "ll") (EVar "text")) (ETuple (EVar "rowsPath") (EVar "rowsText")) (ETuple (EVar "factsPath") (EVar "factsText")) (ETuple (EVar "ifacePath") (EVar "digest")))))))) (arm (PTuple PWild PWild (PCons (PVar "text") PWild)) () (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/u"))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "n")))) (ELit (LString ".ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "text")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EListLit (EVar "file")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "not written: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "reason")))) (ELit (LString ""))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "not written: no text"))))))
(DTypeSig false "isRoundTrip" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRoundTrip" ((PLit LUnit)) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_ROUNDTRIP"))) (EApp (EVar "Some") (ELit (LString "1")))))
(DTypeSig false "handedOn" (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))))
(DFunDef false "handedOn" ((PVar "rows") (PVar "told") (PVar "rowsText") (PVar "factsText")) (EIf (EApp (EVar "isRoundTrip") (ELit LUnit)) (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "back")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "back"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "rows do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "facts do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "told")))))))
(DTypeSig false "strangers" (TyFun (TyCon "UnitRun") (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "strangers" ((PVar "run") (PVar "plan")) (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "planned")) () (EBlock (DoLet false false (PVar "found") (EAnnot (EVar "planned") (TyCon "IdentityPlan"))) (DoLet false false (PVar "known") (EFieldAccess (EVar "run") "runIdentity")) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "types")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "types"))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "files")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "files")))) (EListLit) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "types"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "types"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "files"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "files"))))))))))
