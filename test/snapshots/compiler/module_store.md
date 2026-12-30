# META
source_lines=1095
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/module_store.mdk: the per-module store of an emitter drive.
--
-- `MEDAKA_MODULE_STORE=<absolute directory>` names it.  A drive with a store
-- seeds every module of its graph whose stored files carry the key the module
-- has now, serves those and checks the rest, and after a drive with no error
-- writes what it checked.  The files are the ones `medaka interface write`
-- produces (`.mdki`, `.mdke`, `.mdkd`), under the same `FileKey`, whose compiler
-- identity is this process's own build fingerprint; nothing is read from beside
-- the sources.  Layout below the directory, each <key> a digest of what the
-- files under it are read by:
--   modules/<key>/<module id>.mdk{i,e}    the module's `FileKey`
--   decls/<key>.mdkd                      the header of a parse
--   prelude/<key>/core.mdk{i,e}           the prelude interface's key
-- No name holds a source path, so trees of equal sources share entries and two
-- versions of a module each keep their own.  A name is only an address: a file
-- found is still judged by the key it holds.  The drive's IO join is in no
-- name, and a module's file holds the section of one join, so a drive under
-- another misses and replaces it.  Nothing here deletes an entry.
-- A write replaces its target by rename, so builds may share a store: a reader
-- sees one writer's whole file, and a pair from two writers fails the digest the
-- trees file holds of its interface.

import string as S
import list.{sortBy, take}
import support.path.{cacheRootOf, dirOf, joinPath}
import support.util.{dedup, envOr}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omLookup
}
import support.util.{joinNl, joinWith}
import support.stage_count.{stageBump}
import driver.loader.{
  LoadedDecls, ModuleParser, loadedSourceDigest, loadedSourceOf
}
import frontend.visibility.{useModuleIds}
import driver.prelude_write.{elaborateCore}
import support.replace_file.{writeAllAtomically}
import driver.source_closure.{MadeBy(..), makerOf}
import driver.interface_files.{
  PreludeInputs(..), LoadedModule(..), FileVerdict(..), driveJoin,
  encodeObserved, observedPath, highWaterOfSections, interfacesDisabled,
  loadPreludeElab, preludeInterfaceKey, FactSeed(..), seedStoredFactFiles,
  savedSyntaxFile, seedStoredTreeFiles, shippedInputsFor, StoredHeads,
  TreeSeed(..), savedHeadsFile, preludeSourceHash, recordedNow
}
import frontend.ast.{Decl}
import frontend.desugar_cache.{desugaredPrelude, preludeGeneration}
import frontend.parser.{parseLocatedResult}
import frontend.resolve.{keyedWalk, resolveGraph}
import types.effect_rows.{Atom}
import types.interface_frame.{keyFields, sha256Hex}
import types.module_interface.{
  FileKey(..), ModuleInterface(..), ModuleKey(..), currentModuleInterfaces,
  fileKeyText, moduleInterfaceIdentity, retainModuleInterfaces
}
import types.module_interface_sexp.{
  ModuleSection(..), encodeModuleFileCarrying, observedIdentity,
  observedInterfaceText, factsFileCodec
}
import types.module_tree_sexp.{treeFileCodec}
import types.interface_sexp.{
  PreludeInterfaceFile(..), encodeInterface, mergeSections
}
import types.prelude_elab.{
  PreludeElab, elabKeyOf, encodeElabFile, seedPreludeElab
}
import types.prelude_decls.{
  SyntaxPart(..), moduleDeclsGate, moduleDeclsKey, readModuleDecls,
  readModulePart
}
import types.prelude_interface.{
  InterfaceKey(..), currentPreludeInterface, preludeCacheHit
}
import support.sexp_value.{SExp(..), renderSExp}
import types.target_profile.{selectedProfile}
import types.tc_state.{interfaceHighWater}
import types.publish.{TcDiag}
import types.tc_types.{StepKeys(..)}
import types.typecheck.{checkModulesDiagsChain, driveInputsFor}

-- ── the store ────────────────────────────────────────────────────────────────

export
moduleStoreEnv : String
moduleStoreEnv = "MEDAKA_MODULE_STORE"

-- `MEDAKA_STORE_CUTOFF=1`: a module's stored files are found by its source and
-- the declarations its importers read of its imports, and served when its
-- imports are what it was checked against, whatever their sources
-- (`interface_files.seedStoredTreeFiles`).
storeCutoffEnv : String
storeCutoffEnv = "MEDAKA_STORE_CUTOFF"

-- A store: its directory and the identity its files are keyed by.
public export data ModuleStore = ModuleStore {
  stDir : String,
  stCompiler : String,
}

-- What the environment's value [named] asks of a binary whose build fingerprint
-- is [compiler]: no store when unset or empty, and none for an unstamped binary,
-- whose files could not be told from another unstamped compiler's.
export
storeAsked : Option String -> String -> Result String (Option ModuleStore)
storeAsked named compiler = storeNamedBy moduleStoreEnv named compiler

-- `storeAsked` of the value of the environment variable [variable].
storeNamedBy : String ->
  Option String ->
  String ->
  Result String (Option ModuleStore)
storeNamedBy _ None _ = Ok None
storeNamedBy _ (Some "") _ = Ok None
storeNamedBy variable (Some dir) compiler
  | not (S.startsWith "/" dir) =
    Err "error: \{variable} must be an absolute directory, not `\{dir}`"
  | compiler == "" = Ok None
  | otherwise = Ok (Some ModuleStore { stDir = dir, stCompiler = compiler })

-- `storeAsked` of this process.  `MEDAKA_NO_INTERFACE` turns the store off with
-- every other saved file.
export
moduleStoreOfEnv : Unit -> <IO> Result String (Option ModuleStore)
moduleStoreOfEnv () =
  if interfacesDisabled () then
    Ok None
  else
    storeAsked (getEnv moduleStoreEnv) (buildFingerprint ())

-- The path the stored files of the module keyed [key] hang off, spelled as a
-- source path so that its `.mdki` and `.mdke` are named as the files beside a
-- source are.
export
storedModulePath : ModuleStore -> FileKey -> String
storedModulePath store key =
  joinPath
    (joinPath (joinPath store.stDir "modules") (shortDigest (fileKeyText key)))
    "\{key.fkModule}.mdk"

-- The file of the parse of a source of digest [digest].
export
storedDeclsPath : ModuleStore -> String -> String
storedDeclsPath store digest =
  let name = keyDigest (moduleDeclsKey "" digest store.stCompiler)
  joinPath (joinPath store.stDir "decls") "\{name}.mdkd"

shortDigest : String -> String
shortDigest s = S.take 32 (sha256Hex s)

keyDigest : InterfaceKey -> String
keyDigest key =
  shortDigest
    (renderSExp (SList (SAtom (intToString key.ikFormat) :: keyFields key)))

-- A directory that exists is the ordinary case, and one that cannot be made
-- shows as the failed write below it.
ensureDirs : List String -> <IO> Unit
ensureDirs dirs =
  each (d => bestEffort "the directory may exist" (makeDir d)) dirs

-- Whether a failed store write is printed.
data OnFailure = SayFailure | KeepQuiet deriving (Eq)

-- Write [files] when [writable], and answer whether the store can still be
-- written.  A store that cannot be written costs the next build its time and
-- nothing else, so the first failure is said and the caller stops trying;
-- [files] is a thunk so that nothing is encoded after that.
storeWrite : Bool -> (Unit -> List (String, String)) -> <IO> Bool
storeWrite writable files = storeWriteSaying SayFailure writable files

-- `storeWrite`, the failure said only when [said].
storeWriteSaying : OnFailure ->
  Bool ->
  (Unit -> List (String, String)) ->
  <IO> Bool
storeWriteSaying said writable files =
  storeWriteCounted "modstore.write" said writable files

-- `storeWriteSaying`, a write counted as the stage [stage].
storeWriteCounted : String ->
  OnFailure ->
  Bool ->
  (Unit -> List (String, String)) ->
  <IO> Bool
storeWriteCounted stage said writable files =
  if not writable then
    False
  else match writeAllAtomically (files ())
    Ok _ =>
      stageBump stage
      True
    Err e =>
      if said == SayFailure then ePutStrLn "module store: \{e}"
      False

-- ── parsed declarations ──────────────────────────────────────────────────────

-- A parse the store did not hold: its file, the source digest and the parser's
-- own result, taken before the loader rewrites imports per package.
public export data ParsedMiss = ParsedMiss String String (List Decl)

-- The loader's parser over [store].  A module's declarations are a function of
-- its text and the compiler, so their key names no module.
export
storeModuleParser : ModuleStore -> Ref (List ParsedMiss) -> ModuleParser
storeModuleParser store misses =
  path src =>
    let digest = loadedSourceDigest path src
    let file = storedDeclsPath store digest
    match storedDecls file digest store.stCompiler
      Some decls =>
        stageBump "modstore.parsed.served"
        Ok decls
      None => do
        decls <- parseLocatedResult src
        let _ = misses := ParsedMiss file digest decls :: !misses
        Ok decls

storedDecls : String -> String -> String -> <IO> Option (List Decl)
storedDecls file digest compiler = match readFile file
  Err _ => None
  Ok text => match readModuleDecls (moduleDeclsGate "" digest compiler) text
    Ok (_, decls) => Some decls
    Err _ => None

-- ── heads ────────────────────────────────────────────────────────────────────
-- A check hands a module it will serve on as its heads
-- (`frontend.decl_heads`), and reads them here when the module is no stdlib
-- file with saved syntax beside it.  Whether it will be served is known before
-- the module is parsed from three things: these heads, whose imports name the
-- modules below it; the digest of what its importers read of it, which its
-- facts file is found by and which is computed from its whole tree
-- (`interface_files.observedFileKeys`), kept here by what it is a function of
-- beside the text; and the facts file itself.

-- The file of the heads of a source of digest [digest].
storedHeadsPath : ModuleStore -> String -> String
storedHeadsPath store digest =
  let name = keyDigest (moduleDeclsKey "" digest store.stCompiler)
  joinPath (joinPath store.stDir "heads") "\{name}.mdkd"

-- The heads [store] holds (`interface_files.StoredHeads`); a path it holds
-- none for is noted in [missed].
export
storedHeads : ModuleStore -> Ref (OrdMap Unit) -> StoredHeads
storedHeads store missed path src =
  let digest = loadedSourceDigest path src
  let gate = moduleDeclsGate "" digest store.stCompiler
  let held = match readFile (storedHeadsPath store digest)
    Err _ => None
    Ok text => map snd (toOption (readModulePart HeadsPart gate text))
  match held
    Some heads =>
      stageBump "modstore.heads.served"
      Some heads
    None =>
      missed := omInsert path () !missed
      None

-- What the digest of what a module's importers read is a function of beside
-- the compiler and the prelude: its id, its source's digest, the ids its
-- imports are loaded under, whether the stdlib owns it and whether its test
-- sibling is loaded with it.  [oaTrusted] is no part of that digest: it is
-- whether the module may name an internal extern, the answer resolve read its
-- bodies under (`bodiesPath`).
public export data ObservedAsk = ObservedAsk {
  oaModule : String,
  oaSource : String,
  oaImports : List String,
  oaOwned : Bool,
  oaSibling : Bool,
  oaTrusted : Bool,
}

observedDigestPath : ModuleStore -> PreludeInputs -> ObservedAsk -> String
observedDigestPath store inputs ask =
  let flag on = if on then "1" else "0"
  let name =
    shortDigest
      (joinNl [
        store.stCompiler,
        preludeSourceHash inputs.pnRuntimeSrc,
        preludeSourceHash inputs.pnCoreSrc,
        ask.oaModule,
        ask.oaSource,
        flag ask.oaOwned,
        flag ask.oaSibling,
        joinWith "," ask.oaImports,
      ])
  joinPath (joinPath store.stDir "observed") name

-- The digest kept for [ask], if one is.
export
savedObserved : ModuleStore ->
  PreludeInputs ->
  ObservedAsk ->
  <IO> Option String
savedObserved store inputs ask =
  match readFile (observedDigestPath store inputs ask)
    Ok text if S.length (S.trim text) == 64 => Some (S.trim text)
    _ => None

-- ── the prelude ──────────────────────────────────────────────────────────────

export
storePreludeInputs : ModuleStore -> String -> String -> PreludeInputs
storePreludeInputs store rsrc csrc =
  let unplaced = shippedInputsFor store.stCompiler "" rsrc csrc
  let name = keyDigest (preludeInterfaceKey "core.mdk" unplaced)
  { unplaced | pnStdlibDir = joinPath (joinPath store.stDir "prelude") name }

-- Hold the prelude's interface and elaborated trees for [inputs] in this
-- process, from the store when it has them for the selected profile's IO join,
-- else made here and written.  A make runs the elaboration, so it must come
-- before every other drive of the process (`driver/prelude_write.mdk`); the
-- caller has selected its profile.
export
holdStorePrelude : PreludeInputs -> <IO> Unit
holdStorePrelude inputs =
  let generation = preludeGeneration inputs.pnRuntimeSrc inputs.pnCoreSrc
  match loadPreludeElab inputs
    FileLoaded if isSome (preludeCacheHit generation (driveJoin ())) => ()
    _ => makeStorePrelude inputs generation

makeStorePrelude : PreludeInputs -> (Int, Int) -> <IO> Unit
makeStorePrelude inputs generation =
  match elaborateCore inputs.pnRuntimeSrc inputs.pnCoreSrc
    Err e => ePutStrLn "module store: \{e}"
    Ok elab =>
      stageBump "modstore.prelude.made"
      seedPreludeElab generation elab
      let _ =
        checkModulesDiagsChain
          (driveInputsFor !selectedProfile False [])
          ""
          (Recording [])
          (resolveGraph
            (keyedWalk
              (desugaredPrelude inputs.pnRuntimeSrc)
              (desugaredPrelude inputs.pnCoreSrc)
              generation)
            [])
      writeStorePrelude inputs elab

writeStorePrelude : PreludeInputs -> PreludeElab -> <IO> Unit
writeStorePrelude inputs elab = match currentPreludeInterface ()
  [] => ePutStrLn "module store: the check left no prelude interface"
  sections =>
    let key = preludeInterfaceKey "core.mdk" inputs
    let file = PreludeInterfaceFile {
      ifKey = key,
      ifSections =
        mergeSections (flatMap (s => map (j => (j, snd s)) (fst s)) sections),
    }
    let preludes = dirOf inputs.pnStdlibDir
    ensureDirs [dirOf preludes, preludes, inputs.pnStdlibDir]
    let _ = storeWrite True (_ => [
      (
        joinPath inputs.pnStdlibDir "core.mdke",
        encodeElabFile (elabKeyOf key) elab,
      ),
      (joinPath inputs.pnStdlibDir "core.mdki", encodeInterface file),
    ])
    ()

-- ── modules ──────────────────────────────────────────────────────────────────

-- What a drive owes the store when it ends without error: each module of the
-- graph before the entry with its key and the path its files hang off, the
-- identity each seeded one was given, and the parses the store did not hold.
-- [spAgreeing] names the seeded modules whose imports were seeded as their
-- files record (`interface_files.TreeSeed`), and [spCarried] holds the
-- raw-tree rows each seeded module's file carries.  [spObserved] holds, for each
-- module the seed read the whole tree of, its source path, the file that
-- keeps the digest of what its importers read (`savedObservedOf`) and that
-- digest.
public export data StorePending = StorePending {
  spStore : ModuleStore,
  spModules : List (LoadedModule, FileKey, String),
  spSeeded : OrdMap String,
  spAgreeing : OrdMap String,
  spCarried : OrdMap (List TcDiag),
  spContent : OrdMap String,
  spParsed : List ParsedMiss,
  spObserved : List (String, String, String),
}

-- Seed the module cache from [store] for the modules of [loaded] (the loader's
-- triples, entry last), [desugared] being their desugared trees.  The keys are
-- computed for [inputs], the store's prelude inputs.  A module [headed] names
-- is seeded without the bodies of its tree: the caller lowers no unit of it.
-- [saved] names the modules handed on as their heads, each with the digest
-- kept of what its importers read (`savedObservedOf`): such a module is seeded
-- from its facts file alone.
export
seedStore : ModuleStore ->
  OrdMap Unit ->
  OrdMap String ->
  PreludeInputs ->
  List LoadedDecls ->
  List (String, List Decl) ->
  List ParsedMiss ->
  <IO> StorePending
seedStore store headed saved inputs loaded desugared parsed =
  let cutoff = storeCutsOff ()
  let found : TreeSeed =
    seedStoredTreeFiles
      cutoff
      headed
      saved
      (storedModulePath store)
      inputs
      loaded
      desugared
  let among = amongOf loaded
  StorePending {
    spStore = store,
    spModules =
      map ((m, key) => (m, key, storedModulePath store key)) found.tsKeyed,
    spSeeded = found.tsSeeded,
    spAgreeing = found.tsAgreeing,
    spCarried = found.tsCarried,
    spContent = found.tsContent,
    spParsed = parsed,
    spObserved =
      filterMap
        ((m, _) => match omLookup m.lmId found.tsContent
          Some digest if not (omHasKey m.lmId saved) => Some (
            m.lmPath,
            observedDigestPath
              store
              inputs
              (emitterAsk
                among
                m.lmId
                (loadedSourceDigest m.lmPath m.lmSource)
                m.lmImports),
            digest,
          )
          _ => None)
        found.tsKeyed,
  }

-- Whether this process's store names a module by what its importers read
-- (`storeCutoffEnv`).
export
storeCutsOff : Unit -> <IO> Bool
storeCutsOff () = getEnv storeCutoffEnv == Some "1"

-- The ids of the modules [loaded] holds.
amongOf : List LoadedDecls -> OrdMap Unit
amongOf loaded = omFromNames (map ((mid, _, _) => mid) loaded) omEmpty

-- What an emitter's store keeps the digest of a module under: its id, its
-- source's digest, the ids its imports are loaded under and whether its test
-- sibling is among the modules loaded with it.  An emitter's digest is a
-- function of those and of nothing else an `ObservedAsk` holds
-- (`frontend.observed_decls.observedDecls`).
emitterAsk : OrdMap Unit -> String -> String -> List String -> ObservedAsk
emitterAsk among mid source imports = ObservedAsk {
  oaModule = mid,
  oaSource = source,
  oaImports = imports,
  oaOwned = False,
  oaSibling = omHasKey "\{mid}_test" among,
  oaTrusted = False,
}

-- The digest [store] keeps of what importers read of the module [loaded]
-- holds, one of a program of the modules [among]: what a drive that hands the
-- module on as its heads finds its stored files by.  An emission that read
-- the module whole kept it (`persistStore`).
export
savedObservedOf : ModuleStore ->
  PreludeInputs ->
  OrdMap Unit ->
  LoadedDecls ->
  <IO> Option String
savedObservedOf store inputs among (mid, path, decls) = do
  src <- loadedSourceOf path
  savedObserved
    store
    inputs
    (emitterAsk
      among
      mid
      (loadedSourceDigest path src)
      (dedup (useModuleIds decls)))

-- [pending] without the modules and the parses of the files under the
-- directory [under], a path that ends in `/`.  The scratch modules of a
-- `medaka test` program are written for one run, each under a name no other
-- run gives, so nothing of them is worth a file here.
export
withoutFilesUnder : String -> StorePending -> StorePending
withoutFilesUnder under pending = { pending |
  spModules =
    filter
      (((m : LoadedModule), _, _) => not (S.startsWith under m.lmPath))
      pending.spModules,
  spParsed =
    filter
      ((ParsedMiss path _ _) => not (S.startsWith under path))
      pending.spParsed,
  spObserved =
    filter ((path, _, _) => not (S.startsWith under path)) pending.spObserved,
}

-- Write what the drive just run checked and recorded, and the parses it made.  A
-- module still under the identity it was seeded with was not checked; one the
-- drive left unrecorded has no interface in the cache.  The cache is emptied: this
-- process drives no second time.  [rows] gives the raw-tree rows the report
-- holds of a module (`diagnostics.rawPassRows`): its facts file carries them,
-- and they stand for its raw-tree diagnostics in a run that seeds it.
export
persistStore : (LoadedModule -> List TcDiag) -> StorePending -> <IO> Unit
persistStore rows pending =
  let store = pending.spStore
  let recorded =
    omFromPairs
      (map (mi => (mi.miKey.mkModule, mi)) (currentModuleInterfaces ()))
      omEmpty
  retainModuleInterfaces []
  ensureDirs [
    store.stDir,
    joinPath store.stDir "modules",
    joinPath store.stDir "decls",
  ]
  let join = driveJoin ()
  let writable =
    fold
      (ok row => persistModule rows join recorded pending.spSeeded ok row)
      True
      pending.spModules
  let parsed = fold (persistParse store) writable pending.spParsed
  ensureDirs [joinPath store.stDir "observed"]
  let _ =
    fold
      (ok (_, file, digest) =>
        if fileExists file then
          ok
        else
          storeWriteCounted "modstore.observed.write" SayFailure ok (_ => [
            (file, "\{digest}\n"),
          ]))
      parsed
      pending.spObserved
  ()

-- Both writers take whether the store is still writable and answer it.
persistModule : (LoadedModule -> List TcDiag) ->
  List Atom ->
  OrdMap ModuleInterface ->
  OrdMap String ->
  Bool ->
  (LoadedModule, FileKey, String) ->
  <IO> Bool
persistModule rows join recorded seeded writable (m, key, base) =
  match omLookup m.lmId recorded
    None =>
      stageBump "modstore.unrecorded"
      writable
    Some mi if omLookup m.lmId seeded == Some (moduleInterfaceIdentity mi)
      || isNone mi.miTrees => writable
    Some mi =>
      ensureDirs [dirOf base]
      storeWrite
        writable
        (_ =>
          let sections = [ModuleSection { msJoins = [join], msInterface = mi }]
          -- every id this process minted or read is below its counters, so a
          -- later process that reads the files mints none of them again
          let high = max (highWaterOfSections sections) (interfaceHighWater ())
          -- both files carry the rows: a seed reads one or the other
          let carried = rows m
          let facts =
            encodeModuleFileCarrying factsFileCodec key high carried sections
          let trees =
            encodeModuleFileCarrying
              (treeFileCodec facts)
              key
              high
              carried
              sections
          let observed =
            if mi.miContent == "" then
              []
            else
              [
                (
                  observedPath base,
                  encodeObserved
                    mi.miContent
                    (filter ((_, ident) => ident /= "") mi.miKey.mkImports)
                    facts,
                ),
              ]
          [("\{base}i", facts), ("\{base}e", trees)] ++ observed)

-- ── a check's store ────────────────────────────────────────────

-- A `check` keeps the facts file of each module it found clean and serves it to
-- the next check of a program that holds the module unchanged, under the key
-- `interface_files.seedStoredFactFiles` finds it by.  The store is `check` under
-- the medaka cache directory (`support/path.cacheRootOf`), where the run cache
-- and the runtime object cache live, or the absolute directory
-- `MEDAKA_CHECK_STORE` names; `MEDAKA_NO_CHECK_STORE` set to anything turns it
-- off, as `MEDAKA_NO_INTERFACE` does with every other saved file.  A check
-- that is being measured (`MEDAKA_PERF`, `MEDAKA_STAGE_COUNTS`) has only a
-- store that is named: its figures are a check's, not those of what the cache
-- directory happened to hold.  Below the directory:
--   checked/<key>/m.mdki    the module's `FileKey`
-- with the file `observedPath` names beside it.  The key holds the module's id,
-- which is no file name when the module is another package's, and names the
-- compiler by the part of its sources a check is made by (`checkMadeBy`), so
-- the store outlives a build that changed none of them.  The files hold
-- no tree, and no emitter drive reads them.  A write that leaves more than
-- `versionLimit` module versions removes the oldest (`trimChecked`).  A store
-- that cannot be written leaves the check as it is without one, and only a
-- store the environment named says so.
checkStoreEnv : String
checkStoreEnv = "MEDAKA_CHECK_STORE"

checkStoreOffEnv : String
checkStoreOffEnv = "MEDAKA_NO_CHECK_STORE"

-- The check store of a binary its store names [compiler] (`checkMaker`), when
-- `MEDAKA_CHECK_STORE` holds [named] and the cache directory is [root]: the
-- directory named, else `check` under an absolute [root], else none.  A binary
-- with no name has none, as with `storeAsked`.
export
checkStoreAsked : Option String ->
  Option String ->
  String ->
  Result String (Option ModuleStore)
checkStoreAsked (Some dir) _ compiler
  | dir /= "" = storeNamedBy checkStoreEnv (Some dir) compiler
checkStoreAsked _ (Some root) compiler
  | S.startsWith "/" root =
    storeNamedBy checkStoreEnv (Some (joinPath root "check")) compiler
checkStoreAsked _ _ _ = Ok None

export
checkStoreOfEnv : Unit -> <IO> Result String (Option ModuleStore)
checkStoreOfEnv () =
  if interfacesDisabled () || envOr checkStoreOffEnv "" /= "" then
    Ok None
  else
    let measured =
      isSome (getEnv "MEDAKA_PERF") || envOr "MEDAKA_STAGE_COUNTS" "" /= ""
    let root =
      if measured then
        None
      else
        cacheRootOf
          (getEnv "MEDAKA_CACHE_DIR")
          (getEnv "XDG_CACHE_HOME")
          (getEnv "HOME")
    checkStoreAsked
      (getEnv checkStoreEnv)
      root
      (checkMaker (buildFingerprint ()))

-- What a checked module's file is made by: the check route and all it imports,
-- the text of the modules that hand that route its arguments and report what it
-- found, the entry for a check and the writer of the stdlib's files, which a stored
-- module was checked against, and the code generator, whose output the checker of a
-- compiler that compiles itself is.  A compiler built again from sources that agree
-- on these reads the files the one before it wrote.
export
checkMadeBy : MadeBy
checkMadeBy = MadeBy {
  mbRoots = [
    "compiler/driver/module_store.mdk",
    "compiler/driver/diagnostics.mdk",
    "compiler/driver/interface_files.mdk",
  ],
  mbLeaves = [
    "compiler/driver/medaka_cli.mdk",
    "compiler/driver/cli_args.mdk",
    "compiler/driver/install_root.mdk",
    "compiler/driver/prelude_sources.mdk",
    "compiler/driver/check_json.mdk",
    "compiler/driver/diag_json.mdk",
    "compiler/driver/diag_report.mdk",
    "compiler/driver/main_shape.mdk",
    "compiler/tools/check_verb.mdk",
    "compiler/tools/interface_cmd.mdk",
  ],
  mbTrees = ["compiler/ir/", "compiler/backend/"],
  mbRecord = "check-maker",
  mbLabel = "check",
}

-- What the check's store names this compiler by, [baked] being what it says of
-- its sources: nothing for one that says nothing.
checkMaker : String -> <IO> String
checkMaker "" = ""
checkMaker baked = makerOf checkMadeBy baked

-- [owned] says whether the stdlib owns the module (`DriveInputs.diStdlibOwned`),
-- which its key does not: the same text is checked otherwise as a program's.
export
checkedModulePath : ModuleStore -> Bool -> FileKey -> String
checkedModulePath store owned key =
  let named = if owned then "stdlib\n\{fileKeyText key}" else fileKeyText key
  joinPath
    (joinPath (joinPath store.stDir "checked") (shortDigest named))
    "m.mdk"

-- What a check owes its store when its drive ends: `StorePending`'s fields, the
-- identity the store's files expect of each module that has none
-- (`interface_files.FactSeed`), the
-- diagnostics the file of each seeded module carries, and every module before
-- the entry with its imports, imports first.
public export data CheckPending = CheckPending {
  cpStore : ModuleStore,
  cpModules : List (LoadedModule, FileKey, String),
  cpSeeded : OrdMap String,
  cpExpected : OrdMap String,
  cpBodies : OrdMap Unit,
  cpContent : OrdMap String,
  cpCarried : OrdMap (List TcDiag),
  cpGraph : List (String, List String),
}

-- The file that says resolve read the bodies of the module whose facts are at
-- [base] and gave no error, the module being one that may name an internal
-- extern or not as [trusted] says.  Resolve's verdict on a body depends on
-- that answer and on what each import exports, so the file holds the mark of
-- the identities the facts beside it were recorded under
-- (`interface_files.observedMark`) and says nothing once they are recorded
-- under others.
bodiesPath : String -> Bool -> String
bodiesPath base trusted = base ++ (if trusted then "r1" else "r0")

-- Seed the module cache from [store] for the modules of [loaded] that
-- [libraries] does not name (`interface_files.seedStoredFactFiles`); [owned]
-- names the modules the stdlib owns, [saved] gives the digest kept for
-- each module handed on as its heads (`savedObserved`), and [trusted] says
-- whether a module may name an internal extern.
export
seedCheckStore : ModuleStore ->
  PreludeInputs ->
  OrdMap Unit ->
  OrdMap String ->
  OrdMap String ->
  (String -> Bool) ->
  List LoadedDecls ->
  List (String, List Decl) ->
  <IO> CheckPending
seedCheckStore store inputs owned libraries saved trusted loaded desugared =
  let base key = checkedModulePath store (omHasKey key.fkModule owned) key
  -- A module's key names the compiler as the store does.
  let keyed = { inputs | pnCompiler = store.stCompiler }
  let found : FactSeed =
    seedStoredFactFiles base keyed owned libraries saved loaded desugared
  let read =
    filterMap
      ((m, key) => match (
        omLookup m.lmId found.fsAgreeing,
        readFile (bodiesPath (base key) (trusted m.lmId)),
      )
        (Some mark, Ok text) if S.trim text == mark => Some m.lmId
        _ => None)
      found.fsKeyed
  CheckPending {
    cpStore = store,
    cpModules = map ((m, key) => (m, key, base key)) found.fsKeyed,
    cpSeeded = found.fsSeeded,
    cpExpected = found.fsExpected,
    cpBodies = omFromNames read omEmpty,
    cpContent = found.fsContent,
    cpCarried = found.fsCarried,
    cpGraph = found.fsGraph,
  }

-- What a check's report says of a module, as a store reads it: whether it
-- holds no error of the module, and the module's raw-tree rows
-- (`diagnostics.rawPassRows`), which its file carries.
public export data Found = Found { fdClean : Bool, fdRows : List TcDiag }

-- Write the facts file of each module the drive just run checked and recorded,
-- when no module it imports, however far, has an error.  [rows] gives what the
-- report says of a module, given the error rows of the interface the drive
-- recorded for it, or None when the report holds an error of the module that
-- neither those rows nor its raw-tree rows give: a file of the module would not
-- print that one again.  A module with errors of its own is kept with them, and
-- a check that serves it prints them and ends as the check that found them
-- did.  A module checked after an import with an error was checked under that
-- error, and a file of it would stand where the file of its check without the
-- error does: the import's return to that state would find its importers
-- recorded against another.  A module the drive served or left unrecorded has
-- no file written either.
export
persistChecked : CheckPending ->
  (String -> List TcDiag -> Option Found) ->
  <IO> Unit
persistChecked pending rows =
  let store = pending.cpStore
  let recorded =
    omFromPairs
      (map (mi => (mi.miKey.mkModule, mi)) (currentModuleInterfaces ()))
      omEmpty
  let found = foundIn recorded rows
  let kept = keptModules found pending.cpGraph
  let versions = joinPath store.stDir "checked"
  let said = if envOr checkStoreEnv "" /= "" then SayFailure else KeepQuiet
  ensureDirs [dirOf store.stDir, store.stDir, versions]
  let join = driveJoin ()
  let _ =
    fold
      (ok (m, key, base) =>
        if omHasKey m.lmId kept then
          persistFacts said join recorded pending found ok (
            m,
            key,
            base,
          )
        else
          ok)
      True
      pending.cpModules
  trimChecked versionLimit versions

-- Keep the heads of each module of [parsed], given as the digest of its source
-- and the parser's own result for it.  They are a function of the source, so
-- they are kept as soon as it is parsed: written when the check ends, they
-- would be encoded over the heap of the whole checked program.
export
keepHeads : ModuleStore -> List (String, List Decl) -> <IO> Unit
keepHeads store parsed =
  let said = if envOr checkStoreEnv "" /= "" then SayFailure else KeepQuiet
  let dir = joinPath store.stDir "heads"
  if isEmpty parsed then
    ()
  else
    ensureDirs [dirOf store.stDir, store.stDir, dir]
    let _ =
      fold
        (ok (digest, decls) => storeWriteCounted
          "modstore.heads.write"
          said
          ok
          (_ => [
            (
              storedHeadsPath store digest,
              savedHeadsFile (moduleDeclsKey "" digest store.stCompiler) decls,
            ),
          ]))
        True
        parsed
    trimFiles versionLimit dir

-- Keep, for each module of [asks] whose facts the store holds after this
-- check, the digest of what its importers read and that resolve read its
-- bodies (`bodiesPath`); [inputs] are the store's prelude inputs and [rows] is
-- as `persistChecked` takes it.  The caller asks only of modules this check's
-- resolve read whole, or took as stored under the same file.  A module with
-- neither a file seeded nor one this check could write keeps nothing.
export
persistBodies : CheckPending ->
  PreludeInputs ->
  (String -> List TcDiag -> Option Found) ->
  List ObservedAsk ->
  <IO> Unit
persistBodies pending inputs rows asks =
  let store = pending.cpStore
  let recorded =
    omFromPairs
      (map (mi => (mi.miKey.mkModule, mi)) (currentModuleInterfaces ()))
      omEmpty
  let kept = keptModules (foundIn recorded rows) pending.cpGraph
  let held mid =
    omHasKey mid kept
      && (omHasKey mid pending.cpSeeded
        || (match omLookup mid recorded
          Some mi => mi.miContent /= ""
          None => False))
  let said = if envOr checkStoreEnv "" /= "" then SayFailure else KeepQuiet
  let bases =
    omFromPairs (map ((m, _, base) => (m.lmId, base)) pending.cpModules) omEmpty
  let identity mid = match omLookup mid recorded
    Some mi => Some (moduleInterfaceIdentity mi)
    None => omLookup mid pending.cpSeeded
  let dir = joinPath store.stDir "observed"
  ensureDirs [dirOf store.stDir, store.stDir, dir]
  let _ =
    fold
      (ok ask => match omLookup ask.oaModule pending.cpContent
        Some digest if held ask.oaModule =>
          let read = match omLookup ask.oaModule bases
            Some base => match recordedNow identity base
              Some mark => [(bodiesPath base ask.oaTrusted, "\{mark}\n")]
              None => []
            None => []
          storeWriteCounted "modstore.bodies.write" said ok (_ =>
            (observedDigestPath store inputs ask, "\{digest}\n") :: read)
        _ => ok)
      True
      asks
  trimFiles versionLimit dir

-- Remove the oldest files of [dir] when it holds more than [limit], leaving
-- half of [limit].
trimFiles : Int -> String -> <IO> Unit
trimFiles limit dir = match listDir dir
  Err _ => ()
  Ok names =>
    if length names > limit then
      let age name = match statFile (joinPath dir name)
        Ok (_, _, _, mtime) => mtime
        Err _ => 0.0
      let byAge =
        sortBy (a b => compare a b) (map (name => (age name, name)) names)
      each
        (name =>
          bestEffort
            "another check may have removed it"
            (removeFile (joinPath dir name)))
        (map snd (take (length names - limit / 2) byAge))

-- How many module versions the store keeps.  A trim that finds more removes
-- the oldest down to half of this, so it runs once per that many new versions.
-- A version of a module of the compiler's size is some 50 KiB, and a check of
-- the compiler by a compiler whose check code is another's writes one of each
-- of its modules.
versionLimit : Int
versionLimit = 16384

-- Remove the oldest versions of [dir] when it holds more than [limit], leaving
-- half of [limit].  A version is as old as its facts file, and one with no
-- facts file is the oldest: nothing reads what else it holds.  One another
-- check removed, or is writing, is skipped.
trimChecked : Int -> String -> <IO> Unit
trimChecked limit dir = trimVersions versionAge limit dir

-- `trimChecked`, a version's age read by [age] of its directory.
export
trimVersions : (String -> <IO> Float) -> Int -> String -> <IO> Unit
trimVersions age limit dir = match listDir dir
  Err _ => ()
  Ok names =>
    if length names > limit then
      let dated = map (name => (age (joinPath dir name), name)) names
      let byAge = sortBy (a b => compare a b) dated
      removeVersions dir (map snd (take (length names - limit / 2) byAge))

versionAge : String -> <IO> Float
versionAge version = match statFile (joinPath version "m.mdki")
  Ok (_, _, _, mtime) => mtime
  Err _ => 0.0

removeVersions : String -> List String -> <IO> Unit
removeVersions _ [] = ()
removeVersions dir (name :: rest) =
  let version = joinPath dir name
  -- Every file of the version, whatever a check keeps beside the facts: a
  -- directory left with one stays, and is listed by every later trim.
  let files = match listDir version
    Ok found => found
    Err _ => []
  each
    (file =>
      bestEffort
        "another check may have removed it"
        (removeFile (joinPath version file)))
    files
  bestEffort "another check may be writing it" (removeDir version)
  removeVersions dir rest

-- The modules of [graph] (each with its imports, imports first) that [clean]
-- holds of and each of whose imports in [graph] is one of them.
export
soundModules : (String -> Bool) -> List (String, List String) -> OrdMap Unit
soundModules clean graph =
  let among = omFromPairs (map ((mid, _) => (mid, ())) graph) omEmpty
  fold
    (sound (mid, imports) =>
      if clean mid
        && all (i => not (omHasKey i among) || omHasKey i sound) imports then
        omInsert mid () sound
      else
        sound)
    omEmpty
    graph

-- The modules of [graph] a store keeps, [found] being what the check's report
-- says of each: those with no error at or below them, and those with errors of
-- their own over imports that have none.
export
keptModules : (String -> Option Found) ->
  List (String, List String) ->
  OrdMap Unit
keptModules found graph =
  let clean mid = match found mid
    Some said => said.fdClean
    None => False
  let sound = soundModules clean graph
  let among = omFromPairs (map ((mid, _) => (mid, ())) graph) omEmpty
  fold
    (kept (mid, imports) =>
      if isSome (found mid)
        && all (i => not (omHasKey i among) || omHasKey i sound) imports then
        omInsert mid () kept
      else
        kept)
    sound
    graph

-- [rows] asked of each module with the error rows of its interface in
-- [recorded], a module the drive did not record having none.
foundIn : OrdMap ModuleInterface ->
  (String -> List TcDiag -> Option Found) ->
  String ->
  Option Found
foundIn recorded rows mid = rows mid (match omLookup mid recorded
  Some mi => interfaceErrors mi
  None => [])

-- The identity a file of the module of [mi] gives it, [content] holding its
-- digest of what importers read.  A module with errors is known by its
-- interface without them, as a drive that checked it knows it
-- (`serve_policy.knownIdentity`): an importer recorded against that interface
-- read of this module what it reads of it now, and is served.
keptIdentity : OrdMap String -> ModuleInterface -> String
keptIdentity content mi = match (
  mi.miSticky,
  omLookup mi.miKey.mkModule content,
)
  (_ :: _, Some decls) =>
    observedIdentity
      decls
      (observedInterfaceText { mi | miSticky = [] })
      mi.miKey.mkImports
  _ => mi.miContent

persistFacts : OnFailure ->
  List Atom ->
  OrdMap ModuleInterface ->
  CheckPending ->
  (String -> Option Found) ->
  Bool ->
  (LoadedModule, FileKey, String) ->
  <IO> Bool
persistFacts said join recorded pending found writable (m, key, base) = match (
  omLookup m.lmId recorded,
  found m.lmId,
)
  (Some mi, Some (Found { fdRows = carried })) if omLookup
        m.lmId
        pending.cpSeeded
      /= Some (moduleInterfaceIdentity mi)
    && mi.miContent /= "" =>
    ensureDirs [dirOf base]
    storeWriteSaying
      said
      writable
      (_ =>
        -- The store's one reader steps over the schemes of the module's row and
        -- its binder rows and reads each as empty
        -- (`module_interface_sexp.factsSectionReader`), so the file holds neither.
        let (mid, (_, errs, warns)) = mi.miRow
        let read = { mi | miRow = (mid, ([], errs, warns)), miBinders = [] }
        let sections = [ModuleSection { msJoins = [join], msInterface = read }]
        let high = max (highWaterOfSections sections) (interfaceHighWater ())
        let facts =
          encodeModuleFileCarrying factsFileCodec key high carried sections
        [
          ("\{base}i", facts),
          (
            observedPath base,
            encodeObserved
              (keptIdentity pending.cpContent mi)
              (filter ((_, ident) => ident /= "") mi.miKey.mkImports)
              facts,
          ),
        ])
  _ => writable

-- The error rows of the check that recorded [mi].
interfaceErrors : ModuleInterface -> List TcDiag
interfaceErrors mi =
  let (_, (_, errs, _)) = mi.miRow
  errs

persistParse : ModuleStore -> Bool -> ParsedMiss -> <IO> Bool
persistParse store writable (ParsedMiss file digest decls) = storeWrite
  writable
  (_ => [
    (
      file,
      savedSyntaxFile (moduleDeclsKey "" digest store.stCompiler) decls,
    ),
  ])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("list") ((mem "sortBy" false) (mem "take" false))))
(DUse false (UseGroup ("support" "path") ((mem "cacheRootOf" false) (mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "envOr" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinWith" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadedDecls" false) (mem "ModuleParser" false) (mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("driver" "prelude_write") ((mem "elaborateCore" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("driver" "source_closure") ((mem "MadeBy" true) (mem "makerOf" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "LoadedModule" true) (mem "FileVerdict" true) (mem "driveJoin" false) (mem "encodeObserved" false) (mem "observedPath" false) (mem "highWaterOfSections" false) (mem "interfacesDisabled" false) (mem "loadPreludeElab" false) (mem "preludeInterfaceKey" false) (mem "FactSeed" true) (mem "seedStoredFactFiles" false) (mem "savedSyntaxFile" false) (mem "seedStoredTreeFiles" false) (mem "shippedInputsFor" false) (mem "StoredHeads" false) (mem "TreeSeed" true) (mem "savedHeadsFile" false) (mem "preludeSourceHash" false) (mem "recordedNow" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "keyedWalk" false) (mem "resolveGraph" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "keyFields" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "ModuleInterface" true) (mem "ModuleKey" true) (mem "currentModuleInterfaces" false) (mem "fileKeyText" false) (mem "moduleInterfaceIdentity" false) (mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "ModuleSection" true) (mem "encodeModuleFileCarrying" false) (mem "observedIdentity" false) (mem "observedInterfaceText" false) (mem "factsFileCodec" false))))
(DUse false (UseGroup ("types" "module_tree_sexp") ((mem "treeFileCodec" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "PreludeInterfaceFile" true) (mem "encodeInterface" false) (mem "mergeSections" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "encodeElabFile" false) (mem "seedPreludeElab" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "SyntaxPart" true) (mem "moduleDeclsGate" false) (mem "moduleDeclsKey" false) (mem "readModuleDecls" false) (mem "readModulePart" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" true) (mem "currentPreludeInterface" false) (mem "preludeCacheHit" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "interfaceHighWater" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "StepKeys" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkModulesDiagsChain" false) (mem "driveInputsFor" false))))
(DTypeSig true "moduleStoreEnv" (TyCon "String"))
(DFunDef false "moduleStoreEnv" () (ELit (LString "MEDAKA_MODULE_STORE")))
(DTypeSig false "storeCutoffEnv" (TyCon "String"))
(DFunDef false "storeCutoffEnv" () (ELit (LString "MEDAKA_STORE_CUTOFF")))
(DData Public "ModuleStore" () ((variant "ModuleStore" (ConNamed (field "stDir" (TyCon "String")) (field "stCompiler" (TyCon "String"))))) ())
(DTypeSig true "storeAsked" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "storeAsked" ((PVar "named") (PVar "compiler")) (EApp (EApp (EApp (EVar "storeNamedBy") (EVar "moduleStoreEnv")) (EVar "named")) (EVar "compiler")))
(DTypeSig false "storeNamedBy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore")))))))
(DFunDef false "storeNamedBy" (PWild (PCon "None") PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "storeNamedBy" (PWild (PCon "Some" (PLit (LString ""))) PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "storeNamedBy" ((PVar "variable") (PCon "Some" (PVar "dir")) (PVar "compiler")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (ELit (LString "/"))) (EVar "dir"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "variable"))) (ELit (LString " must be an absolute directory, not `"))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "`")))) (EIf (EBinOp "==" (EVar "compiler") (ELit (LString ""))) (EApp (EVar "Ok") (EVar "None")) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordCreate "ModuleStore" ((fa "stDir" (EVar "dir")) (fa "stCompiler" (EVar "compiler")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "moduleStoreOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "moduleStoreOfEnv" ((PLit LUnit)) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "storeAsked") (EApp (EVar "getEnv") (EVar "moduleStoreEnv"))) (EApp (EVar "buildFingerprint") (ELit LUnit)))))
(DTypeSig true "storedModulePath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "FileKey") (TyCon "String"))))
(DFunDef false "storedModulePath" ((PVar "store") (PVar "key")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "modules")))) (EApp (EVar "shortDigest") (EApp (EVar "fileKeyText") (EVar "key"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkModule"))) (ELit (LString ".mdk")))))
(DTypeSig true "storedDeclsPath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "storedDeclsPath" ((PVar "store") (PVar "digest")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "decls")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdkd")))))))
(DTypeSig false "shortDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shortDigest" ((PVar "s")) (EApp (EApp (EVar "S.take") (ELit (LInt 32))) (EApp (EVar "sha256Hex") (EVar "s"))))
(DTypeSig false "keyDigest" (TyFun (TyCon "InterfaceKey") (TyCon "String")))
(DFunDef false "keyDigest" ((PVar "key")) (EApp (EVar "shortDigest") (EApp (EVar "renderSExp") (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EVar "key") "ikFormat"))) (EApp (EVar "keyFields") (EVar "key")))))))
(DTypeSig false "ensureDirs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "ensureDirs" ((PVar "dirs")) (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EApp (EApp (EVar "bestEffort") (ELit (LString "the directory may exist"))) (EApp (EVar "makeDir") (EVar "d"))))) (EVar "dirs")))
(DData Private "OnFailure" () ((variant "SayFailure" (ConPos)) (variant "KeepQuiet" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OnFailure")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SayFailure") (PCon "SayFailure")) () (EVar "True")) (arm (PTuple (PCon "KeepQuiet") (PCon "KeepQuiet")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "storeWrite" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "storeWrite" ((PVar "writable") (PVar "files")) (EApp (EApp (EApp (EVar "storeWriteSaying") (EVar "SayFailure")) (EVar "writable")) (EVar "files")))
(DTypeSig false "storeWriteSaying" (TyFun (TyCon "OnFailure") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "storeWriteSaying" ((PVar "said") (PVar "writable") (PVar "files")) (EApp (EApp (EApp (EApp (EVar "storeWriteCounted") (ELit (LString "modstore.write"))) (EVar "said")) (EVar "writable")) (EVar "files")))
(DTypeSig false "storeWriteCounted" (TyFun (TyCon "String") (TyFun (TyCon "OnFailure") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "storeWriteCounted" ((PVar "stage") (PVar "said") (PVar "writable") (PVar "files")) (EIf (EApp (EVar "not") (EVar "writable")) (EVar "False") (EMatch (EApp (EVar "writeAllAtomically") (EApp (EVar "files") (ELit LUnit))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "stageBump") (EVar "stage"))) (DoExpr (EVar "True")))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EIf (EBinOp "==" (EVar "said") (EVar "SayFailure")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "module store: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit LUnit))) (DoExpr (EVar "False")))))))
(DData Public "ParsedMiss" () ((variant "ParsedMiss" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) ())
(DTypeSig true "storeModuleParser" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ParsedMiss"))) (TyCon "ModuleParser"))))
(DFunDef false "storeModuleParser" ((PVar "store") (PVar "misses")) (ELam ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "digest") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (DoLet false false (PVar "file") (EApp (EApp (EVar "storedDeclsPath") (EVar "store")) (EVar "digest"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "storedDecls") (EVar "file")) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")) (arm (PCon "Some" (PVar "decls")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.parsed.served")))) (DoExpr (EApp (EVar "Ok") (EVar "decls"))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseLocatedResult") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "misses")) (EBinOp "::" (EApp (EApp (EApp (EVar "ParsedMiss") (EVar "file")) (EVar "digest")) (EVar "decls")) (EUnOp "!" (EVar "misses")))) (EApp (EVar "Ok") (EVar "decls")))))))))))
(DTypeSig false "storedDecls" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "storedDecls" ((PVar "file") (PVar "digest") (PVar "compiler")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readModuleDecls") (EApp (EApp (EApp (EVar "moduleDeclsGate") (ELit (LString ""))) (EVar "digest")) (EVar "compiler"))) (EVar "text")) (arm (PCon "Ok" (PTuple PWild (PVar "decls"))) () (EApp (EVar "Some") (EVar "decls"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig false "storedHeadsPath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "storedHeadsPath" ((PVar "store") (PVar "digest")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "heads")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdkd")))))))
(DTypeSig true "storedHeads" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyCon "StoredHeads"))))
(DFunDef false "storedHeads" ((PVar "store") (PVar "missed") (PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "digest") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (DoLet false false (PVar "gate") (EApp (EApp (EApp (EVar "moduleDeclsGate") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler"))) (DoLet false false (PVar "held") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "storedHeadsPath") (EVar "store")) (EVar "digest"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "toOption") (EApp (EApp (EApp (EVar "readModulePart") (EVar "HeadsPart")) (EVar "gate")) (EVar "text"))))))) (DoExpr (EMatch (EVar "held") (arm (PCon "Some" (PVar "heads")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.heads.served")))) (DoExpr (EApp (EVar "Some") (EVar "heads"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "missed")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (ELit LUnit)) (EUnOp "!" (EVar "missed"))))) (DoExpr (EVar "None"))))))))
(DData Public "ObservedAsk" () ((variant "ObservedAsk" (ConNamed (field "oaModule" (TyCon "String")) (field "oaSource" (TyCon "String")) (field "oaImports" (TyApp (TyCon "List") (TyCon "String"))) (field "oaOwned" (TyCon "Bool")) (field "oaSibling" (TyCon "Bool")) (field "oaTrusted" (TyCon "Bool"))))) ())
(DTypeSig false "observedDigestPath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "ObservedAsk") (TyCon "String")))))
(DFunDef false "observedDigestPath" ((PVar "store") (PVar "inputs") (PVar "ask")) (EBlock (DoLet false true (PVar "flag") (ELam ((PVar "on")) (EIf (EVar "on") (ELit (LString "1")) (ELit (LString "0"))))) (DoLet false false (PVar "name") (EApp (EVar "shortDigest") (EApp (EVar "joinNl") (EListLit (EFieldAccess (EVar "store") "stCompiler") (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (EFieldAccess (EVar "ask") "oaModule") (EFieldAccess (EVar "ask") "oaSource") (EApp (EVar "flag") (EFieldAccess (EVar "ask") "oaOwned")) (EApp (EVar "flag") (EFieldAccess (EVar "ask") "oaSibling")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "ask") "oaImports")))))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "observed")))) (EVar "name")))))
(DTypeSig true "savedObserved" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "ObservedAsk") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "savedObserved" ((PVar "store") (PVar "inputs") (PVar "ask")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EApp (EVar "observedDigestPath") (EVar "store")) (EVar "inputs")) (EVar "ask"))) (arm (PCon "Ok" (PVar "text")) ((GBool (EBinOp "==" (EApp (EVar "S.length") (EApp (EVar "S.trim") (EVar "text"))) (ELit (LInt 64))))) (EApp (EVar "Some") (EApp (EVar "S.trim") (EVar "text")))) (arm PWild () (EVar "None"))))
(DTypeSig true "storePreludeInputs" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "storePreludeInputs" ((PVar "store") (PVar "rsrc") (PVar "csrc")) (EBlock (DoLet false false (PVar "unplaced") (EApp (EApp (EApp (EApp (EVar "shippedInputsFor") (EFieldAccess (EVar "store") "stCompiler")) (ELit (LString ""))) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "unplaced")))) (DoExpr (ERecordUpdate (EVar "unplaced") ((fa "pnStdlibDir" (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "prelude")))) (EVar "name"))))))))
(DTypeSig true "holdStorePrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "holdStorePrelude" ((PVar "inputs")) (EBlock (DoLet false false (PVar "generation") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (DoExpr (EMatch (EApp (EVar "loadPreludeElab") (EVar "inputs")) (arm (PCon "FileLoaded") ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "preludeCacheHit") (EVar "generation")) (EApp (EVar "driveJoin") (ELit LUnit)))))) (ELit LUnit)) (arm PWild () (EApp (EApp (EVar "makeStorePrelude") (EVar "inputs")) (EVar "generation")))))))
(DTypeSig false "makeStorePrelude" (TyFun (TyCon "PreludeInputs") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "makeStorePrelude" ((PVar "inputs") (PVar "generation")) (EMatch (EApp (EApp (EVar "elaborateCore") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "module store: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "elab")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.prelude.made")))) (DoExpr (EApp (EApp (EVar "seedPreludeElab") (EVar "generation")) (EVar "elab"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "checkModulesDiagsChain") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (ELit (LString ""))) (EApp (EVar "Recording") (EListLit))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EApp (EVar "keyedWalk") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "generation"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "writeStorePrelude") (EVar "inputs")) (EVar "elab")))))))
(DTypeSig false "writeStorePrelude" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "PreludeElab") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeStorePrelude" ((PVar "inputs") (PVar "elab")) (EMatch (EApp (EVar "currentPreludeInterface") (ELit LUnit)) (arm (PList) () (EApp (EVar "ePutStrLn") (ELit (LString "module store: the check left no prelude interface")))) (arm (PVar "sections") () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs"))) (DoLet false false (PVar "file") (ERecordCreate "PreludeInterfaceFile" ((fa "ifKey" (EVar "key")) (fa "ifSections" (EApp (EVar "mergeSections") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "j")) (ETuple (EVar "j") (EApp (EVar "snd") (EVar "s"))))) (EApp (EVar "fst") (EVar "s"))))) (EVar "sections"))))))) (DoLet false false (PVar "preludes") (EApp (EVar "dirOf") (EFieldAccess (EVar "inputs") "pnStdlibDir"))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "preludes")) (EVar "preludes") (EFieldAccess (EVar "inputs") "pnStdlibDir")))) (DoLet false false PWild (EApp (EApp (EVar "storeWrite") (EVar "True")) (ELam (PWild) (EListLit (ETuple (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdke"))) (EApp (EApp (EVar "encodeElabFile") (EApp (EVar "elabKeyOf") (EVar "key"))) (EVar "elab"))) (ETuple (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki"))) (EApp (EVar "encodeInterface") (EVar "file"))))))) (DoExpr (ELit LUnit))))))
(DData Public "StorePending" () ((variant "StorePending" (ConNamed (field "spStore" (TyCon "ModuleStore")) (field "spModules" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")))) (field "spSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spAgreeing" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "spContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spParsed" (TyApp (TyCon "List") (TyCon "ParsedMiss"))) (field "spObserved" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "seedStore" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "ParsedMiss")) (TyEffect ("IO") None (TyCon "StorePending"))))))))))
(DFunDef false "seedStore" ((PVar "store") (PVar "headed") (PVar "saved") (PVar "inputs") (PVar "loaded") (PVar "desugared") (PVar "parsed")) (EBlock (DoLet false false (PVar "cutoff") (EApp (EVar "storeCutsOff") (ELit LUnit))) (DoLet false false (PVar "found") (EAnnot (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedStoredTreeFiles") (EVar "cutoff")) (EVar "headed")) (EVar "saved")) (EApp (EVar "storedModulePath") (EVar "store"))) (EVar "inputs")) (EVar "loaded")) (EVar "desugared")) (TyCon "TreeSeed"))) (DoLet false false (PVar "among") (EApp (EVar "amongOf") (EVar "loaded"))) (DoExpr (ERecordCreate "StorePending" ((fa "spStore" (EVar "store")) (fa "spModules" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ETuple (EVar "m") (EVar "key") (EApp (EApp (EVar "storedModulePath") (EVar "store")) (EVar "key"))))) (EFieldAccess (EVar "found") "tsKeyed"))) (fa "spSeeded" (EFieldAccess (EVar "found") "tsSeeded")) (fa "spAgreeing" (EFieldAccess (EVar "found") "tsAgreeing")) (fa "spCarried" (EFieldAccess (EVar "found") "tsCarried")) (fa "spContent" (EFieldAccess (EVar "found") "tsContent")) (fa "spParsed" (EVar "parsed")) (fa "spObserved" (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "m") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "found") "tsContent")) (arm (PCon "Some" (PVar "digest")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "saved"))))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "m") "lmPath") (EApp (EApp (EApp (EVar "observedDigestPath") (EVar "store")) (EVar "inputs")) (EApp (EApp (EApp (EApp (EVar "emitterAsk") (EVar "among")) (EFieldAccess (EVar "m") "lmId")) (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource"))) (EFieldAccess (EVar "m") "lmImports"))) (EVar "digest")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "found") "tsKeyed"))))))))
(DTypeSig true "storeCutsOff" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "storeCutsOff" ((PLit LUnit)) (EBinOp "==" (EApp (EVar "getEnv") (EVar "storeCutoffEnv")) (EApp (EVar "Some") (ELit (LString "1")))))
(DTypeSig false "amongOf" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "amongOf" ((PVar "loaded")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "loaded"))) (EVar "omEmpty")))
(DTypeSig false "emitterAsk" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ObservedAsk"))))))
(DFunDef false "emitterAsk" ((PVar "among") (PVar "mid") (PVar "source") (PVar "imports")) (ERecordCreate "ObservedAsk" ((fa "oaModule" (EVar "mid")) (fa "oaSource" (EVar "source")) (fa "oaImports" (EVar "imports")) (fa "oaOwned" (EVar "False")) (fa "oaSibling" (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test")))) (EVar "among"))) (fa "oaTrusted" (EVar "False")))))
(DTypeSig true "savedObservedOf" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LoadedDecls") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "savedObservedOf" ((PVar "store") (PVar "inputs") (PVar "among") (PTuple (PVar "mid") (PVar "path") (PVar "decls"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadedSourceOf") (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EApp (EVar "savedObserved") (EVar "store")) (EVar "inputs")) (EApp (EApp (EApp (EApp (EVar "emitterAsk") (EVar "among")) (EVar "mid")) (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls"))))))))
(DTypeSig true "withoutFilesUnder" (TyFun (TyCon "String") (TyFun (TyCon "StorePending") (TyCon "StorePending"))))
(DFunDef false "withoutFilesUnder" ((PVar "under") (PVar "pending")) (ERecordUpdate (EVar "pending") ((fa "spModules" (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "m") PWild PWild)) (ELet false PWild (EAnnot (EVar "m") (TyCon "LoadedModule")) (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (EVar "under")) (EFieldAccess (EVar "m") "lmPath")))))) (EFieldAccess (EVar "pending") "spModules"))) (fa "spParsed" (EApp (EApp (EVar "filter") (ELam ((PCon "ParsedMiss" (PVar "path") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (EVar "under")) (EVar "path"))))) (EFieldAccess (EVar "pending") "spParsed"))) (fa "spObserved" (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "path") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (EVar "under")) (EVar "path"))))) (EFieldAccess (EVar "pending") "spObserved"))))))
(DTypeSig true "persistStore" (TyFun (TyFun (TyCon "LoadedModule") (TyApp (TyCon "List") (TyCon "TcDiag"))) (TyFun (TyCon "StorePending") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "persistStore" ((PVar "rows") (PVar "pending")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EVar "pending") "spStore")) (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "mi")) (ETuple (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mi")))) (EApp (EVar "currentModuleInterfaces") (ELit LUnit)))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "retainModuleInterfaces") (EListLit))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EFieldAccess (EVar "store") "stDir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "modules"))) (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "decls")))))) (DoLet false false (PVar "join") (EApp (EVar "driveJoin") (ELit LUnit))) (DoLet false false (PVar "writable") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ok") (PVar "row")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "persistModule") (EVar "rows")) (EVar "join")) (EVar "recorded")) (EFieldAccess (EVar "pending") "spSeeded")) (EVar "ok")) (EVar "row")))) (EVar "True")) (EFieldAccess (EVar "pending") "spModules"))) (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "persistParse") (EVar "store"))) (EVar "writable")) (EFieldAccess (EVar "pending") "spParsed"))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "observed")))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ok") (PTuple PWild (PVar "file") (PVar "digest"))) (EIf (EApp (EVar "fileExists") (EVar "file")) (EVar "ok") (EApp (EApp (EApp (EApp (EVar "storeWriteCounted") (ELit (LString "modstore.observed.write"))) (EVar "SayFailure")) (EVar "ok")) (ELam (PWild) (EListLit (ETuple (EVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "\n")))))))))) (EVar "parsed")) (EFieldAccess (EVar "pending") "spObserved"))) (DoExpr (ELit LUnit))))
(DTypeSig false "persistModule" (TyFun (TyFun (TyCon "LoadedModule") (TyApp (TyCon "List") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "persistModule" ((PVar "rows") (PVar "join") (PVar "recorded") (PVar "seeded") (PVar "writable") (PTuple (PVar "m") (PVar "key") (PVar "base"))) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "recorded")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.unrecorded")))) (DoExpr (EVar "writable")))) (arm (PCon "Some" (PVar "mi")) ((GBool (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "seeded")) (EApp (EVar "Some") (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))) (EApp (EVar "isNone") (EFieldAccess (EVar "mi") "miTrees"))))) (EVar "writable")) (arm (PCon "Some" (PVar "mi")) () (EBlock (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "base"))))) (DoExpr (EApp (EApp (EVar "storeWrite") (EVar "writable")) (ELam (PWild) (EBlock (DoLet false false (PVar "sections") (EListLit (ERecordCreate "ModuleSection" ((fa "msJoins" (EListLit (EVar "join"))) (fa "msInterface" (EVar "mi")))))) (DoLet false false (PVar "high") (EApp (EApp (EVar "max") (EApp (EVar "highWaterOfSections") (EVar "sections"))) (EApp (EVar "interfaceHighWater") (ELit LUnit)))) (DoLet false false (PVar "carried") (EApp (EVar "rows") (EVar "m"))) (DoLet false false (PVar "facts") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EVar "factsFileCodec")) (EVar "key")) (EVar "high")) (EVar "carried")) (EVar "sections"))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EApp (EVar "treeFileCodec") (EVar "facts"))) (EVar "key")) (EVar "high")) (EVar "carried")) (EVar "sections"))) (DoLet false false (PVar "observed") (EIf (EBinOp "==" (EFieldAccess (EVar "mi") "miContent") (ELit (LString ""))) (EListLit) (EListLit (ETuple (EApp (EVar "observedPath") (EVar "base")) (EApp (EApp (EApp (EVar "encodeObserved") (EFieldAccess (EVar "mi") "miContent")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "ident"))) (EBinOp "/=" (EVar "ident") (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkImports"))) (EVar "facts")))))) (DoExpr (EBinOp "++" (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "i"))) (EVar "facts")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "e"))) (EVar "trees"))) (EVar "observed")))))))))))
(DTypeSig false "checkStoreEnv" (TyCon "String"))
(DFunDef false "checkStoreEnv" () (ELit (LString "MEDAKA_CHECK_STORE")))
(DTypeSig false "checkStoreOffEnv" (TyCon "String"))
(DFunDef false "checkStoreOffEnv" () (ELit (LString "MEDAKA_NO_CHECK_STORE")))
(DTypeSig true "checkStoreAsked" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore")))))))
(DFunDef false "checkStoreAsked" ((PCon "Some" (PVar "dir")) PWild (PVar "compiler")) (EIf (EBinOp "/=" (EVar "dir") (ELit (LString ""))) (EApp (EApp (EApp (EVar "storeNamedBy") (EVar "checkStoreEnv")) (EApp (EVar "Some") (EVar "dir"))) (EVar "compiler")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkStoreAsked" (PWild (PCon "Some" (PVar "root")) (PVar "compiler")) (EIf (EApp (EApp (EVar "S.startsWith") (ELit (LString "/"))) (EVar "root")) (EApp (EApp (EApp (EVar "storeNamedBy") (EVar "checkStoreEnv")) (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "check"))))) (EVar "compiler")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkStoreAsked" (PWild PWild PWild) (EApp (EVar "Ok") (EVar "None")))
(DTypeSig true "checkStoreOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "checkStoreOfEnv" ((PLit LUnit)) (EIf (EBinOp "||" (EApp (EVar "interfacesDisabled") (ELit LUnit)) (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "checkStoreOffEnv")) (ELit (LString ""))) (ELit (LString "")))) (EApp (EVar "Ok") (EVar "None")) (EBlock (DoLet false false (PVar "measured") (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_PERF")))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STAGE_COUNTS"))) (ELit (LString ""))) (ELit (LString ""))))) (DoLet false false (PVar "root") (EIf (EVar "measured") (EVar "None") (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))) (DoExpr (EApp (EApp (EApp (EVar "checkStoreAsked") (EApp (EVar "getEnv") (EVar "checkStoreEnv"))) (EVar "root")) (EApp (EVar "checkMaker") (EApp (EVar "buildFingerprint") (ELit LUnit))))))))
(DTypeSig true "checkMadeBy" (TyCon "MadeBy"))
(DFunDef false "checkMadeBy" () (ERecordCreate "MadeBy" ((fa "mbRoots" (EListLit (ELit (LString "compiler/driver/module_store.mdk")) (ELit (LString "compiler/driver/diagnostics.mdk")) (ELit (LString "compiler/driver/interface_files.mdk")))) (fa "mbLeaves" (EListLit (ELit (LString "compiler/driver/medaka_cli.mdk")) (ELit (LString "compiler/driver/cli_args.mdk")) (ELit (LString "compiler/driver/install_root.mdk")) (ELit (LString "compiler/driver/prelude_sources.mdk")) (ELit (LString "compiler/driver/check_json.mdk")) (ELit (LString "compiler/driver/diag_json.mdk")) (ELit (LString "compiler/driver/diag_report.mdk")) (ELit (LString "compiler/driver/main_shape.mdk")) (ELit (LString "compiler/tools/check_verb.mdk")) (ELit (LString "compiler/tools/interface_cmd.mdk")))) (fa "mbTrees" (EListLit (ELit (LString "compiler/ir/")) (ELit (LString "compiler/backend/")))) (fa "mbRecord" (ELit (LString "check-maker"))) (fa "mbLabel" (ELit (LString "check"))))))
(DTypeSig false "checkMaker" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "checkMaker" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "checkMaker" ((PVar "baked")) (EApp (EApp (EVar "makerOf") (EVar "checkMadeBy")) (EVar "baked")))
(DTypeSig true "checkedModulePath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "Bool") (TyFun (TyCon "FileKey") (TyCon "String")))))
(DFunDef false "checkedModulePath" ((PVar "store") (PVar "owned") (PVar "key")) (EBlock (DoLet false false (PVar "named") (EIf (EVar "owned") (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib\n")) (EApp (EVar "$core.display") (EApp (EVar "fileKeyText") (EVar "key")))) (ELit (LString ""))) (EApp (EVar "fileKeyText") (EVar "key")))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "checked")))) (EApp (EVar "shortDigest") (EVar "named")))) (ELit (LString "m.mdk"))))))
(DData Public "CheckPending" () ((variant "CheckPending" (ConNamed (field "cpStore" (TyCon "ModuleStore")) (field "cpModules" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")))) (field "cpSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "cpExpected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "cpBodies" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "cpContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "cpCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "cpGraph" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig false "bodiesPath" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "bodiesPath" ((PVar "base") (PVar "trusted")) (EBinOp "++" (EVar "base") (EIf (EVar "trusted") (ELit (LString "r1")) (ELit (LString "r0")))))
(DTypeSig true "seedCheckStore" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPending")))))))))))
(DFunDef false "seedCheckStore" ((PVar "store") (PVar "inputs") (PVar "owned") (PVar "libraries") (PVar "saved") (PVar "trusted") (PVar "loaded") (PVar "desugared")) (EBlock (DoLet false true (PVar "base") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "checkedModulePath") (EVar "store")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "key") "fkModule")) (EVar "owned"))) (EVar "key")))) (DoLet false false (PVar "keyed") (ERecordUpdate (EVar "inputs") ((fa "pnCompiler" (EFieldAccess (EVar "store") "stCompiler"))))) (DoLet false false (PVar "found") (EAnnot (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedStoredFactFiles") (EVar "base")) (EVar "keyed")) (EVar "owned")) (EVar "libraries")) (EVar "saved")) (EVar "loaded")) (EVar "desugared")) (TyCon "FactSeed"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "m") (PVar "key"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "found") "fsAgreeing")) (EApp (EVar "readFile") (EApp (EApp (EVar "bodiesPath") (EApp (EVar "base") (EVar "key"))) (EApp (EVar "trusted") (EFieldAccess (EVar "m") "lmId"))))) (arm (PTuple (PCon "Some" (PVar "mark")) (PCon "Ok" (PVar "text"))) ((GBool (EBinOp "==" (EApp (EVar "S.trim") (EVar "text")) (EVar "mark")))) (EApp (EVar "Some") (EFieldAccess (EVar "m") "lmId"))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "found") "fsKeyed"))) (DoExpr (ERecordCreate "CheckPending" ((fa "cpStore" (EVar "store")) (fa "cpModules" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ETuple (EVar "m") (EVar "key") (EApp (EVar "base") (EVar "key"))))) (EFieldAccess (EVar "found") "fsKeyed"))) (fa "cpSeeded" (EFieldAccess (EVar "found") "fsSeeded")) (fa "cpExpected" (EFieldAccess (EVar "found") "fsExpected")) (fa "cpBodies" (EApp (EApp (EVar "omFromNames") (EVar "read")) (EVar "omEmpty"))) (fa "cpContent" (EFieldAccess (EVar "found") "fsContent")) (fa "cpCarried" (EFieldAccess (EVar "found") "fsCarried")) (fa "cpGraph" (EFieldAccess (EVar "found") "fsGraph")))))))
(DData Public "Found" () ((variant "Found" (ConNamed (field "fdClean" (TyCon "Bool")) (field "fdRows" (TyApp (TyCon "List") (TyCon "TcDiag")))))) ())
(DTypeSig true "persistChecked" (TyFun (TyCon "CheckPending") (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "persistChecked" ((PVar "pending") (PVar "rows")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EVar "pending") "cpStore")) (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "mi")) (ETuple (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mi")))) (EApp (EVar "currentModuleInterfaces") (ELit LUnit)))) (EVar "omEmpty"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "foundIn") (EVar "recorded")) (EVar "rows"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "keptModules") (EVar "found")) (EFieldAccess (EVar "pending") "cpGraph"))) (DoLet false false (PVar "versions") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "checked")))) (DoLet false false (PVar "said") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "checkStoreEnv")) (ELit (LString ""))) (ELit (LString ""))) (EVar "SayFailure") (EVar "KeepQuiet"))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EFieldAccess (EVar "store") "stDir")) (EFieldAccess (EVar "store") "stDir") (EVar "versions")))) (DoLet false false (PVar "join") (EApp (EVar "driveJoin") (ELit LUnit))) (DoLet false false PWild (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ok") (PTuple (PVar "m") (PVar "key") (PVar "base"))) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "persistFacts") (EVar "said")) (EVar "join")) (EVar "recorded")) (EVar "pending")) (EVar "found")) (EVar "ok")) (ETuple (EVar "m") (EVar "key") (EVar "base"))) (EVar "ok")))) (EVar "True")) (EFieldAccess (EVar "pending") "cpModules"))) (DoExpr (EApp (EApp (EVar "trimChecked") (EVar "versionLimit")) (EVar "versions")))))
(DTypeSig true "keepHeads" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "keepHeads" ((PVar "store") (PVar "parsed")) (EBlock (DoLet false false (PVar "said") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "checkStoreEnv")) (ELit (LString ""))) (ELit (LString ""))) (EVar "SayFailure") (EVar "KeepQuiet"))) (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "heads")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "parsed")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EFieldAccess (EVar "store") "stDir")) (EFieldAccess (EVar "store") "stDir") (EVar "dir")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ok") (PTuple (PVar "digest") (PVar "decls"))) (EApp (EApp (EApp (EApp (EVar "storeWriteCounted") (ELit (LString "modstore.heads.write"))) (EVar "said")) (EVar "ok")) (ELam (PWild) (EListLit (ETuple (EApp (EApp (EVar "storedHeadsPath") (EVar "store")) (EVar "digest")) (EApp (EApp (EVar "savedHeadsFile") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler"))) (EVar "decls")))))))) (EVar "True")) (EVar "parsed"))) (DoExpr (EApp (EApp (EVar "trimFiles") (EVar "versionLimit")) (EVar "dir"))))))))
(DTypeSig true "persistBodies" (TyFun (TyCon "CheckPending") (TyFun (TyCon "PreludeInputs") (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))) (TyFun (TyApp (TyCon "List") (TyCon "ObservedAsk")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "persistBodies" ((PVar "pending") (PVar "inputs") (PVar "rows") (PVar "asks")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EVar "pending") "cpStore")) (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "mi")) (ETuple (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mi")))) (EApp (EVar "currentModuleInterfaces") (ELit LUnit)))) (EVar "omEmpty"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "keptModules") (EApp (EApp (EVar "foundIn") (EVar "recorded")) (EVar "rows"))) (EFieldAccess (EVar "pending") "cpGraph"))) (DoLet false true (PVar "held") (ELam ((PVar "mid")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "kept")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "pending") "cpSeeded")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "mi")) () (EBinOp "/=" (EFieldAccess (EVar "mi") "miContent") (ELit (LString "")))) (arm (PCon "None") () (EVar "False"))))))) (DoLet false false (PVar "said") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "checkStoreEnv")) (ELit (LString ""))) (ELit (LString ""))) (EVar "SayFailure") (EVar "KeepQuiet"))) (DoLet false false (PVar "bases") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") PWild (PVar "base"))) (ETuple (EFieldAccess (EVar "m") "lmId") (EVar "base")))) (EFieldAccess (EVar "pending") "cpModules"))) (EVar "omEmpty"))) (DoLet false true (PVar "identity") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "mi")) () (EApp (EVar "Some") (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))) (arm (PCon "None") () (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "pending") "cpSeeded")))))) (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "observed")))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EFieldAccess (EVar "store") "stDir")) (EFieldAccess (EVar "store") "stDir") (EVar "dir")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ok") (PVar "ask")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "ask") "oaModule")) (EFieldAccess (EVar "pending") "cpContent")) (arm (PCon "Some" (PVar "digest")) ((GBool (EApp (EVar "held") (EFieldAccess (EVar "ask") "oaModule")))) (EBlock (DoLet false false (PVar "read") (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "ask") "oaModule")) (EVar "bases")) (arm (PCon "Some" (PVar "base")) () (EMatch (EApp (EApp (EVar "recordedNow") (EVar "identity")) (EVar "base")) (arm (PCon "Some" (PVar "mark")) () (EListLit (ETuple (EApp (EApp (EVar "bodiesPath") (EVar "base")) (EFieldAccess (EVar "ask") "oaTrusted")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mark"))) (ELit (LString "\n")))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeWriteCounted") (ELit (LString "modstore.bodies.write"))) (EVar "said")) (EVar "ok")) (ELam (PWild) (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "observedDigestPath") (EVar "store")) (EVar "inputs")) (EVar "ask")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "\n")))) (EVar "read"))))))) (arm PWild () (EVar "ok"))))) (EVar "True")) (EVar "asks"))) (DoExpr (EApp (EApp (EVar "trimFiles") (EVar "versionLimit")) (EVar "dir")))))
(DTypeSig false "trimFiles" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "trimFiles" ((PVar "limit") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EIf (EBinOp ">" (EApp (EVar "length") (EVar "names")) (EVar "limit")) (EBlock (DoLet false true (PVar "age") (ELam ((PVar "name")) (EMatch (EApp (EVar "statFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mtime"))) () (EVar "mtime")) (arm (PCon "Err" PWild) () (ELit (LFloat 0.0)))))) (DoLet false false (PVar "byAge") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "age") (EVar "name")) (EVar "name")))) (EVar "names")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EApp (EApp (EVar "bestEffort") (ELit (LString "another check may have removed it"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name")))))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "names")) (EBinOp "/" (EVar "limit") (ELit (LInt 2))))) (EVar "byAge")))))) (ELit LUnit)))))
(DTypeSig false "versionLimit" (TyCon "Int"))
(DFunDef false "versionLimit" () (ELit (LInt 16384)))
(DTypeSig false "trimChecked" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "trimChecked" ((PVar "limit") (PVar "dir")) (EApp (EApp (EApp (EVar "trimVersions") (EVar "versionAge")) (EVar "limit")) (EVar "dir")))
(DTypeSig true "trimVersions" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "trimVersions" ((PVar "age") (PVar "limit") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EIf (EBinOp ">" (EApp (EVar "length") (EVar "names")) (EVar "limit")) (EBlock (DoLet false false (PVar "dated") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "age") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (EVar "name")))) (EVar "names"))) (DoLet false false (PVar "byAge") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))) (EVar "dated"))) (DoExpr (EApp (EApp (EVar "removeVersions") (EVar "dir")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "names")) (EBinOp "/" (EVar "limit") (ELit (LInt 2))))) (EVar "byAge")))))) (ELit LUnit)))))
(DTypeSig false "versionAge" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "versionAge" ((PVar "version")) (EMatch (EApp (EVar "statFile") (EApp (EApp (EVar "joinPath") (EVar "version")) (ELit (LString "m.mdki")))) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mtime"))) () (EVar "mtime")) (arm (PCon "Err" PWild) () (ELit (LFloat 0.0)))))
(DTypeSig false "removeVersions" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeVersions" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeVersions" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "version") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (DoLet false false (PVar "files") (EMatch (EApp (EVar "listDir") (EVar "version")) (arm (PCon "Ok" (PVar "found")) () (EVar "found")) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EApp (EApp (EVar "bestEffort") (ELit (LString "another check may have removed it"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "joinPath") (EVar "version")) (EVar "file")))))) (EVar "files"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "another check may be writing it"))) (EApp (EVar "removeDir") (EVar "version")))) (DoExpr (EApp (EApp (EVar "removeVersions") (EVar "dir")) (EVar "rest")))))
(DTypeSig true "soundModules" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "soundModules" ((PVar "clean") (PVar "graph")) (EBlock (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EVar "mid") (ELit LUnit)))) (EVar "graph"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "sound") (PTuple (PVar "mid") (PVar "imports"))) (EIf (EBinOp "&&" (EApp (EVar "clean") (EVar "mid")) (EApp (EApp (EVar "all") (ELam ((PVar "i")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "among"))) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "sound"))))) (EVar "imports"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "sound")) (EVar "sound")))) (EVar "omEmpty")) (EVar "graph")))))
(DTypeSig true "keptModules" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Found"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "keptModules" ((PVar "found") (PVar "graph")) (EBlock (DoLet false true (PVar "clean") (ELam ((PVar "mid")) (EMatch (EApp (EVar "found") (EVar "mid")) (arm (PCon "Some" (PVar "said")) () (EFieldAccess (EVar "said") "fdClean")) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "sound") (EApp (EApp (EVar "soundModules") (EVar "clean")) (EVar "graph"))) (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EVar "mid") (ELit LUnit)))) (EVar "graph"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "kept") (PTuple (PVar "mid") (PVar "imports"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "found") (EVar "mid"))) (EApp (EApp (EVar "all") (ELam ((PVar "i")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "among"))) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "sound"))))) (EVar "imports"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "kept")) (EVar "kept")))) (EVar "sound")) (EVar "graph")))))
(DTypeSig false "foundIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface")) (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Found"))))))
(DFunDef false "foundIn" ((PVar "recorded") (PVar "rows") (PVar "mid")) (EApp (EApp (EVar "rows") (EVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "mi")) () (EApp (EVar "interfaceErrors") (EVar "mi"))) (arm (PCon "None") () (EListLit)))))
(DTypeSig false "keptIdentity" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "ModuleInterface") (TyCon "String"))))
(DFunDef false "keptIdentity" ((PVar "content") (PVar "mi")) (EMatch (ETuple (EFieldAccess (EVar "mi") "miSticky") (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "content"))) (arm (PTuple (PCons PWild PWild) (PCon "Some" (PVar "decls"))) () (EApp (EApp (EApp (EVar "observedIdentity") (EVar "decls")) (EApp (EVar "observedInterfaceText") (ERecordUpdate (EVar "mi") ((fa "miSticky" (EListLit)))))) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkImports"))) (arm PWild () (EFieldAccess (EVar "mi") "miContent"))))
(DTypeSig false "persistFacts" (TyFun (TyCon "OnFailure") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface")) (TyFun (TyCon "CheckPending") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Found"))) (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))))
(DFunDef false "persistFacts" ((PVar "said") (PVar "join") (PVar "recorded") (PVar "pending") (PVar "found") (PVar "writable") (PTuple (PVar "m") (PVar "key") (PVar "base"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "recorded")) (EApp (EVar "found") (EFieldAccess (EVar "m") "lmId"))) (arm (PTuple (PCon "Some" (PVar "mi")) (PCon "Some" (PRec "Found" ((rf "fdRows" (PVar "carried"))) false))) ((GBool (EBinOp "&&" (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "pending") "cpSeeded")) (EApp (EVar "Some") (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))) (EBinOp "/=" (EFieldAccess (EVar "mi") "miContent") (ELit (LString "")))))) (EBlock (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "base"))))) (DoExpr (EApp (EApp (EApp (EVar "storeWriteSaying") (EVar "said")) (EVar "writable")) (ELam (PWild) (EBlock (DoLet false false (PTuple (PVar "mid") (PTuple PWild (PVar "errs") (PVar "warns"))) (EFieldAccess (EVar "mi") "miRow")) (DoLet false false (PVar "read") (ERecordUpdate (EVar "mi") ((fa "miRow" (ETuple (EVar "mid") (ETuple (EListLit) (EVar "errs") (EVar "warns")))) (fa "miBinders" (EListLit))))) (DoLet false false (PVar "sections") (EListLit (ERecordCreate "ModuleSection" ((fa "msJoins" (EListLit (EVar "join"))) (fa "msInterface" (EVar "read")))))) (DoLet false false (PVar "high") (EApp (EApp (EVar "max") (EApp (EVar "highWaterOfSections") (EVar "sections"))) (EApp (EVar "interfaceHighWater") (ELit LUnit)))) (DoLet false false (PVar "facts") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EVar "factsFileCodec")) (EVar "key")) (EVar "high")) (EVar "carried")) (EVar "sections"))) (DoExpr (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "i"))) (EVar "facts")) (ETuple (EApp (EVar "observedPath") (EVar "base")) (EApp (EApp (EApp (EVar "encodeObserved") (EApp (EApp (EVar "keptIdentity") (EFieldAccess (EVar "pending") "cpContent")) (EVar "mi"))) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "ident"))) (EBinOp "/=" (EVar "ident") (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkImports"))) (EVar "facts"))))))))))) (arm PWild () (EVar "writable"))))
(DTypeSig false "interfaceErrors" (TyFun (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "interfaceErrors" ((PVar "mi")) (EBlock (DoLet false false (PTuple PWild (PTuple PWild (PVar "errs") PWild)) (EFieldAccess (EVar "mi") "miRow")) (DoExpr (EVar "errs"))))
(DTypeSig false "persistParse" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "Bool") (TyFun (TyCon "ParsedMiss") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "persistParse" ((PVar "store") (PVar "writable") (PCon "ParsedMiss" (PVar "file") (PVar "digest") (PVar "decls"))) (EApp (EApp (EVar "storeWrite") (EVar "writable")) (ELam (PWild) (EListLit (ETuple (EVar "file") (EApp (EApp (EVar "savedSyntaxFile") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler"))) (EVar "decls")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("list") ((mem "sortBy" false) (mem "take" false))))
(DUse false (UseGroup ("support" "path") ((mem "cacheRootOf" false) (mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "envOr" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinWith" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadedDecls" false) (mem "ModuleParser" false) (mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("driver" "prelude_write") ((mem "elaborateCore" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("driver" "source_closure") ((mem "MadeBy" true) (mem "makerOf" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "LoadedModule" true) (mem "FileVerdict" true) (mem "driveJoin" false) (mem "encodeObserved" false) (mem "observedPath" false) (mem "highWaterOfSections" false) (mem "interfacesDisabled" false) (mem "loadPreludeElab" false) (mem "preludeInterfaceKey" false) (mem "FactSeed" true) (mem "seedStoredFactFiles" false) (mem "savedSyntaxFile" false) (mem "seedStoredTreeFiles" false) (mem "shippedInputsFor" false) (mem "StoredHeads" false) (mem "TreeSeed" true) (mem "savedHeadsFile" false) (mem "preludeSourceHash" false) (mem "recordedNow" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "keyedWalk" false) (mem "resolveGraph" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "keyFields" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "ModuleInterface" true) (mem "ModuleKey" true) (mem "currentModuleInterfaces" false) (mem "fileKeyText" false) (mem "moduleInterfaceIdentity" false) (mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "ModuleSection" true) (mem "encodeModuleFileCarrying" false) (mem "observedIdentity" false) (mem "observedInterfaceText" false) (mem "factsFileCodec" false))))
(DUse false (UseGroup ("types" "module_tree_sexp") ((mem "treeFileCodec" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "PreludeInterfaceFile" true) (mem "encodeInterface" false) (mem "mergeSections" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "encodeElabFile" false) (mem "seedPreludeElab" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "SyntaxPart" true) (mem "moduleDeclsGate" false) (mem "moduleDeclsKey" false) (mem "readModuleDecls" false) (mem "readModulePart" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" true) (mem "currentPreludeInterface" false) (mem "preludeCacheHit" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "interfaceHighWater" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "StepKeys" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkModulesDiagsChain" false) (mem "driveInputsFor" false))))
(DTypeSig true "moduleStoreEnv" (TyCon "String"))
(DFunDef false "moduleStoreEnv" () (ELit (LString "MEDAKA_MODULE_STORE")))
(DTypeSig false "storeCutoffEnv" (TyCon "String"))
(DFunDef false "storeCutoffEnv" () (ELit (LString "MEDAKA_STORE_CUTOFF")))
(DData Public "ModuleStore" () ((variant "ModuleStore" (ConNamed (field "stDir" (TyCon "String")) (field "stCompiler" (TyCon "String"))))) ())
(DTypeSig true "storeAsked" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "storeAsked" ((PVar "named") (PVar "compiler")) (EApp (EApp (EApp (EVar "storeNamedBy") (EVar "moduleStoreEnv")) (EVar "named")) (EVar "compiler")))
(DTypeSig false "storeNamedBy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore")))))))
(DFunDef false "storeNamedBy" (PWild (PCon "None") PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "storeNamedBy" (PWild (PCon "Some" (PLit (LString ""))) PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "storeNamedBy" ((PVar "variable") (PCon "Some" (PVar "dir")) (PVar "compiler")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (ELit (LString "/"))) (EVar "dir"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "variable"))) (ELit (LString " must be an absolute directory, not `"))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "`")))) (EIf (EBinOp "==" (EVar "compiler") (ELit (LString ""))) (EApp (EVar "Ok") (EVar "None")) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordCreate "ModuleStore" ((fa "stDir" (EVar "dir")) (fa "stCompiler" (EVar "compiler")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "moduleStoreOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "moduleStoreOfEnv" ((PLit LUnit)) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "storeAsked") (EApp (EVar "getEnv") (EVar "moduleStoreEnv"))) (EApp (EVar "buildFingerprint") (ELit LUnit)))))
(DTypeSig true "storedModulePath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "FileKey") (TyCon "String"))))
(DFunDef false "storedModulePath" ((PVar "store") (PVar "key")) (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "modules")))) (EApp (EVar "shortDigest") (EApp (EVar "fileKeyText") (EVar "key"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkModule"))) (ELit (LString ".mdk")))))
(DTypeSig true "storedDeclsPath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "storedDeclsPath" ((PVar "store") (PVar "digest")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "decls")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdkd")))))))
(DTypeSig false "shortDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shortDigest" ((PVar "s")) (EApp (EApp (EVar "S.take") (ELit (LInt 32))) (EApp (EVar "sha256Hex") (EVar "s"))))
(DTypeSig false "keyDigest" (TyFun (TyCon "InterfaceKey") (TyCon "String")))
(DFunDef false "keyDigest" ((PVar "key")) (EApp (EVar "shortDigest") (EApp (EVar "renderSExp") (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EVar "key") "ikFormat"))) (EApp (EVar "keyFields") (EVar "key")))))))
(DTypeSig false "ensureDirs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "ensureDirs" ((PVar "dirs")) (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EApp (EApp (EVar "bestEffort") (ELit (LString "the directory may exist"))) (EApp (EVar "makeDir") (EVar "d"))))) (EVar "dirs")))
(DData Private "OnFailure" () ((variant "SayFailure" (ConPos)) (variant "KeepQuiet" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OnFailure")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SayFailure") (PCon "SayFailure")) () (EVar "True")) (arm (PTuple (PCon "KeepQuiet") (PCon "KeepQuiet")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "storeWrite" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "storeWrite" ((PVar "writable") (PVar "files")) (EApp (EApp (EApp (EVar "storeWriteSaying") (EVar "SayFailure")) (EVar "writable")) (EVar "files")))
(DTypeSig false "storeWriteSaying" (TyFun (TyCon "OnFailure") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "storeWriteSaying" ((PVar "said") (PVar "writable") (PVar "files")) (EApp (EApp (EApp (EApp (EVar "storeWriteCounted") (ELit (LString "modstore.write"))) (EVar "said")) (EVar "writable")) (EVar "files")))
(DTypeSig false "storeWriteCounted" (TyFun (TyCon "String") (TyFun (TyCon "OnFailure") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "storeWriteCounted" ((PVar "stage") (PVar "said") (PVar "writable") (PVar "files")) (EIf (EApp (EVar "not") (EVar "writable")) (EVar "False") (EMatch (EApp (EVar "writeAllAtomically") (EApp (EVar "files") (ELit LUnit))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "stageBump") (EVar "stage"))) (DoExpr (EVar "True")))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EIf (EBinOp "==" (EVar "said") (EVar "SayFailure")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "module store: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit LUnit))) (DoExpr (EVar "False")))))))
(DData Public "ParsedMiss" () ((variant "ParsedMiss" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) ())
(DTypeSig true "storeModuleParser" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ParsedMiss"))) (TyCon "ModuleParser"))))
(DFunDef false "storeModuleParser" ((PVar "store") (PVar "misses")) (ELam ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "digest") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (DoLet false false (PVar "file") (EApp (EApp (EVar "storedDeclsPath") (EVar "store")) (EVar "digest"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "storedDecls") (EVar "file")) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")) (arm (PCon "Some" (PVar "decls")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.parsed.served")))) (DoExpr (EApp (EVar "Ok") (EVar "decls"))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseLocatedResult") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "misses")) (EBinOp "::" (EApp (EApp (EApp (EVar "ParsedMiss") (EVar "file")) (EVar "digest")) (EVar "decls")) (EUnOp "!" (EVar "misses")))) (EApp (EVar "Ok") (EVar "decls")))))))))))
(DTypeSig false "storedDecls" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "storedDecls" ((PVar "file") (PVar "digest") (PVar "compiler")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readModuleDecls") (EApp (EApp (EApp (EVar "moduleDeclsGate") (ELit (LString ""))) (EVar "digest")) (EVar "compiler"))) (EVar "text")) (arm (PCon "Ok" (PTuple PWild (PVar "decls"))) () (EApp (EVar "Some") (EVar "decls"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig false "storedHeadsPath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "storedHeadsPath" ((PVar "store") (PVar "digest")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler")))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "heads")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdkd")))))))
(DTypeSig true "storedHeads" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyCon "StoredHeads"))))
(DFunDef false "storedHeads" ((PVar "store") (PVar "missed") (PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "digest") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (DoLet false false (PVar "gate") (EApp (EApp (EApp (EVar "moduleDeclsGate") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler"))) (DoLet false false (PVar "held") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "storedHeadsPath") (EVar "store")) (EVar "digest"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "toOption") (EApp (EApp (EApp (EVar "readModulePart") (EVar "HeadsPart")) (EVar "gate")) (EVar "text"))))))) (DoExpr (EMatch (EVar "held") (arm (PCon "Some" (PVar "heads")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.heads.served")))) (DoExpr (EApp (EVar "Some") (EVar "heads"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "missed")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (ELit LUnit)) (EUnOp "!" (EVar "missed"))))) (DoExpr (EVar "None"))))))))
(DData Public "ObservedAsk" () ((variant "ObservedAsk" (ConNamed (field "oaModule" (TyCon "String")) (field "oaSource" (TyCon "String")) (field "oaImports" (TyApp (TyCon "List") (TyCon "String"))) (field "oaOwned" (TyCon "Bool")) (field "oaSibling" (TyCon "Bool")) (field "oaTrusted" (TyCon "Bool"))))) ())
(DTypeSig false "observedDigestPath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "ObservedAsk") (TyCon "String")))))
(DFunDef false "observedDigestPath" ((PVar "store") (PVar "inputs") (PVar "ask")) (EBlock (DoLet false true (PVar "flag") (ELam ((PVar "on")) (EIf (EVar "on") (ELit (LString "1")) (ELit (LString "0"))))) (DoLet false false (PVar "name") (EApp (EVar "shortDigest") (EApp (EVar "joinNl") (EListLit (EFieldAccess (EVar "store") "stCompiler") (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (EFieldAccess (EVar "ask") "oaModule") (EFieldAccess (EVar "ask") "oaSource") (EApp (EVar "flag") (EFieldAccess (EVar "ask") "oaOwned")) (EApp (EVar "flag") (EFieldAccess (EVar "ask") "oaSibling")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "ask") "oaImports")))))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "observed")))) (EVar "name")))))
(DTypeSig true "savedObserved" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "ObservedAsk") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "savedObserved" ((PVar "store") (PVar "inputs") (PVar "ask")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EApp (EVar "observedDigestPath") (EVar "store")) (EVar "inputs")) (EVar "ask"))) (arm (PCon "Ok" (PVar "text")) ((GBool (EBinOp "==" (EApp (EVar "S.length") (EApp (EVar "S.trim") (EVar "text"))) (ELit (LInt 64))))) (EApp (EVar "Some") (EApp (EVar "S.trim") (EVar "text")))) (arm PWild () (EVar "None"))))
(DTypeSig true "storePreludeInputs" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "storePreludeInputs" ((PVar "store") (PVar "rsrc") (PVar "csrc")) (EBlock (DoLet false false (PVar "unplaced") (EApp (EApp (EApp (EApp (EVar "shippedInputsFor") (EFieldAccess (EVar "store") "stCompiler")) (ELit (LString ""))) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false (PVar "name") (EApp (EVar "keyDigest") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "unplaced")))) (DoExpr (ERecordUpdate (EVar "unplaced") ((fa "pnStdlibDir" (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "prelude")))) (EVar "name"))))))))
(DTypeSig true "holdStorePrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "holdStorePrelude" ((PVar "inputs")) (EBlock (DoLet false false (PVar "generation") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (DoExpr (EMatch (EApp (EVar "loadPreludeElab") (EVar "inputs")) (arm (PCon "FileLoaded") ((GBool (EApp (EVar "isSome") (EApp (EApp (EVar "preludeCacheHit") (EVar "generation")) (EApp (EVar "driveJoin") (ELit LUnit)))))) (ELit LUnit)) (arm PWild () (EApp (EApp (EVar "makeStorePrelude") (EVar "inputs")) (EVar "generation")))))))
(DTypeSig false "makeStorePrelude" (TyFun (TyCon "PreludeInputs") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "makeStorePrelude" ((PVar "inputs") (PVar "generation")) (EMatch (EApp (EApp (EVar "elaborateCore") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "module store: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "elab")) () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.prelude.made")))) (DoExpr (EApp (EApp (EVar "seedPreludeElab") (EVar "generation")) (EVar "elab"))) (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "checkModulesDiagsChain") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (ELit (LString ""))) (EApp (EVar "Recording") (EListLit))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EApp (EVar "keyedWalk") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "generation"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "writeStorePrelude") (EVar "inputs")) (EVar "elab")))))))
(DTypeSig false "writeStorePrelude" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "PreludeElab") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeStorePrelude" ((PVar "inputs") (PVar "elab")) (EMatch (EApp (EVar "currentPreludeInterface") (ELit LUnit)) (arm (PList) () (EApp (EVar "ePutStrLn") (ELit (LString "module store: the check left no prelude interface")))) (arm (PVar "sections") () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs"))) (DoLet false false (PVar "file") (ERecordCreate "PreludeInterfaceFile" ((fa "ifKey" (EVar "key")) (fa "ifSections" (EApp (EVar "mergeSections") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (ETuple (EVar "j") (EApp (EVar "snd") (EVar "s"))))) (EApp (EVar "fst") (EVar "s"))))) (EVar "sections"))))))) (DoLet false false (PVar "preludes") (EApp (EVar "dirOf") (EFieldAccess (EVar "inputs") "pnStdlibDir"))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "preludes")) (EVar "preludes") (EFieldAccess (EVar "inputs") "pnStdlibDir")))) (DoLet false false PWild (EApp (EApp (EVar "storeWrite") (EVar "True")) (ELam (PWild) (EListLit (ETuple (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdke"))) (EApp (EApp (EVar "encodeElabFile") (EApp (EVar "elabKeyOf") (EVar "key"))) (EVar "elab"))) (ETuple (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki"))) (EApp (EVar "encodeInterface") (EVar "file"))))))) (DoExpr (ELit LUnit))))))
(DData Public "StorePending" () ((variant "StorePending" (ConNamed (field "spStore" (TyCon "ModuleStore")) (field "spModules" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")))) (field "spSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spAgreeing" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "spContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "spParsed" (TyApp (TyCon "List") (TyCon "ParsedMiss"))) (field "spObserved" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "seedStore" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "ParsedMiss")) (TyEffect ("IO") None (TyCon "StorePending"))))))))))
(DFunDef false "seedStore" ((PVar "store") (PVar "headed") (PVar "saved") (PVar "inputs") (PVar "loaded") (PVar "desugared") (PVar "parsed")) (EBlock (DoLet false false (PVar "cutoff") (EApp (EVar "storeCutsOff") (ELit LUnit))) (DoLet false false (PVar "found") (EAnnot (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedStoredTreeFiles") (EVar "cutoff")) (EVar "headed")) (EVar "saved")) (EApp (EVar "storedModulePath") (EVar "store"))) (EVar "inputs")) (EVar "loaded")) (EVar "desugared")) (TyCon "TreeSeed"))) (DoLet false false (PVar "among") (EApp (EVar "amongOf") (EVar "loaded"))) (DoExpr (ERecordCreate "StorePending" ((fa "spStore" (EVar "store")) (fa "spModules" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ETuple (EVar "m") (EVar "key") (EApp (EApp (EVar "storedModulePath") (EVar "store")) (EVar "key"))))) (EFieldAccess (EVar "found") "tsKeyed"))) (fa "spSeeded" (EFieldAccess (EVar "found") "tsSeeded")) (fa "spAgreeing" (EFieldAccess (EVar "found") "tsAgreeing")) (fa "spCarried" (EFieldAccess (EVar "found") "tsCarried")) (fa "spContent" (EFieldAccess (EVar "found") "tsContent")) (fa "spParsed" (EVar "parsed")) (fa "spObserved" (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "m") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "found") "tsContent")) (arm (PCon "Some" (PVar "digest")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "saved"))))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "m") "lmPath") (EApp (EApp (EApp (EVar "observedDigestPath") (EVar "store")) (EVar "inputs")) (EApp (EApp (EApp (EApp (EVar "emitterAsk") (EVar "among")) (EFieldAccess (EVar "m") "lmId")) (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource"))) (EFieldAccess (EVar "m") "lmImports"))) (EVar "digest")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "found") "tsKeyed"))))))))
(DTypeSig true "storeCutsOff" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "storeCutsOff" ((PLit LUnit)) (EBinOp "==" (EApp (EVar "getEnv") (EVar "storeCutoffEnv")) (EApp (EVar "Some") (ELit (LString "1")))))
(DTypeSig false "amongOf" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "amongOf" ((PVar "loaded")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "loaded"))) (EVar "omEmpty")))
(DTypeSig false "emitterAsk" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ObservedAsk"))))))
(DFunDef false "emitterAsk" ((PVar "among") (PVar "mid") (PVar "source") (PVar "imports")) (ERecordCreate "ObservedAsk" ((fa "oaModule" (EVar "mid")) (fa "oaSource" (EVar "source")) (fa "oaImports" (EVar "imports")) (fa "oaOwned" (EVar "False")) (fa "oaSibling" (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test")))) (EVar "among"))) (fa "oaTrusted" (EVar "False")))))
(DTypeSig true "savedObservedOf" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LoadedDecls") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "savedObservedOf" ((PVar "store") (PVar "inputs") (PVar "among") (PTuple (PVar "mid") (PVar "path") (PVar "decls"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadedSourceOf") (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EApp (EVar "savedObserved") (EVar "store")) (EVar "inputs")) (EApp (EApp (EApp (EApp (EVar "emitterAsk") (EVar "among")) (EVar "mid")) (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls"))))))))
(DTypeSig true "withoutFilesUnder" (TyFun (TyCon "String") (TyFun (TyCon "StorePending") (TyCon "StorePending"))))
(DFunDef false "withoutFilesUnder" ((PVar "under") (PVar "pending")) (ERecordUpdate (EVar "pending") ((fa "spModules" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "m") PWild PWild)) (ELet false PWild (EAnnot (EVar "m") (TyCon "LoadedModule")) (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (EVar "under")) (EFieldAccess (EVar "m") "lmPath")))))) (EFieldAccess (EVar "pending") "spModules"))) (fa "spParsed" (EApp (EApp (EMethodRef "filter") (ELam ((PCon "ParsedMiss" (PVar "path") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (EVar "under")) (EVar "path"))))) (EFieldAccess (EVar "pending") "spParsed"))) (fa "spObserved" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "path") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "S.startsWith") (EVar "under")) (EVar "path"))))) (EFieldAccess (EVar "pending") "spObserved"))))))
(DTypeSig true "persistStore" (TyFun (TyFun (TyCon "LoadedModule") (TyApp (TyCon "List") (TyCon "TcDiag"))) (TyFun (TyCon "StorePending") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "persistStore" ((PVar "rows") (PVar "pending")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EVar "pending") "spStore")) (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mi")) (ETuple (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mi")))) (EApp (EVar "currentModuleInterfaces") (ELit LUnit)))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "retainModuleInterfaces") (EListLit))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EFieldAccess (EVar "store") "stDir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "modules"))) (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "decls")))))) (DoLet false false (PVar "join") (EApp (EVar "driveJoin") (ELit LUnit))) (DoLet false false (PVar "writable") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ok") (PVar "row")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "persistModule") (EVar "rows")) (EVar "join")) (EVar "recorded")) (EFieldAccess (EVar "pending") "spSeeded")) (EVar "ok")) (EVar "row")))) (EVar "True")) (EFieldAccess (EVar "pending") "spModules"))) (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "persistParse") (EVar "store"))) (EVar "writable")) (EFieldAccess (EVar "pending") "spParsed"))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "observed")))))) (DoLet false false PWild (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ok") (PTuple PWild (PVar "file") (PVar "digest"))) (EIf (EApp (EVar "fileExists") (EVar "file")) (EVar "ok") (EApp (EApp (EApp (EApp (EVar "storeWriteCounted") (ELit (LString "modstore.observed.write"))) (EVar "SayFailure")) (EVar "ok")) (ELam (PWild) (EListLit (ETuple (EVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "\n")))))))))) (EVar "parsed")) (EFieldAccess (EVar "pending") "spObserved"))) (DoExpr (ELit LUnit))))
(DTypeSig false "persistModule" (TyFun (TyFun (TyCon "LoadedModule") (TyApp (TyCon "List") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "persistModule" ((PVar "rows") (PVar "join") (PVar "recorded") (PVar "seeded") (PVar "writable") (PTuple (PVar "m") (PVar "key") (PVar "base"))) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "recorded")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "modstore.unrecorded")))) (DoExpr (EVar "writable")))) (arm (PCon "Some" (PVar "mi")) ((GBool (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "seeded")) (EApp (EVar "Some") (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))) (EApp (EVar "isNone") (EFieldAccess (EVar "mi") "miTrees"))))) (EVar "writable")) (arm (PCon "Some" (PVar "mi")) () (EBlock (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "base"))))) (DoExpr (EApp (EApp (EVar "storeWrite") (EVar "writable")) (ELam (PWild) (EBlock (DoLet false false (PVar "sections") (EListLit (ERecordCreate "ModuleSection" ((fa "msJoins" (EListLit (EVar "join"))) (fa "msInterface" (EVar "mi")))))) (DoLet false false (PVar "high") (EApp (EApp (EMethodRef "max") (EApp (EVar "highWaterOfSections") (EVar "sections"))) (EApp (EVar "interfaceHighWater") (ELit LUnit)))) (DoLet false false (PVar "carried") (EApp (EVar "rows") (EVar "m"))) (DoLet false false (PVar "facts") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EVar "factsFileCodec")) (EVar "key")) (EVar "high")) (EVar "carried")) (EVar "sections"))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EApp (EVar "treeFileCodec") (EVar "facts"))) (EVar "key")) (EVar "high")) (EVar "carried")) (EVar "sections"))) (DoLet false false (PVar "observed") (EIf (EBinOp "==" (EFieldAccess (EVar "mi") "miContent") (ELit (LString ""))) (EListLit) (EListLit (ETuple (EApp (EVar "observedPath") (EVar "base")) (EApp (EApp (EApp (EVar "encodeObserved") (EFieldAccess (EVar "mi") "miContent")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "ident"))) (EBinOp "/=" (EVar "ident") (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkImports"))) (EVar "facts")))))) (DoExpr (EBinOp "++" (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "i"))) (EVar "facts")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "e"))) (EVar "trees"))) (EVar "observed")))))))))))
(DTypeSig false "checkStoreEnv" (TyCon "String"))
(DFunDef false "checkStoreEnv" () (ELit (LString "MEDAKA_CHECK_STORE")))
(DTypeSig false "checkStoreOffEnv" (TyCon "String"))
(DFunDef false "checkStoreOffEnv" () (ELit (LString "MEDAKA_NO_CHECK_STORE")))
(DTypeSig true "checkStoreAsked" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore")))))))
(DFunDef false "checkStoreAsked" ((PCon "Some" (PVar "dir")) PWild (PVar "compiler")) (EIf (EBinOp "/=" (EVar "dir") (ELit (LString ""))) (EApp (EApp (EApp (EVar "storeNamedBy") (EVar "checkStoreEnv")) (EApp (EVar "Some") (EVar "dir"))) (EVar "compiler")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkStoreAsked" (PWild (PCon "Some" (PVar "root")) (PVar "compiler")) (EIf (EApp (EApp (EVar "S.startsWith") (ELit (LString "/"))) (EVar "root")) (EApp (EApp (EApp (EVar "storeNamedBy") (EVar "checkStoreEnv")) (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "check"))))) (EVar "compiler")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkStoreAsked" (PWild PWild PWild) (EApp (EVar "Ok") (EVar "None")))
(DTypeSig true "checkStoreOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ModuleStore"))))))
(DFunDef false "checkStoreOfEnv" ((PLit LUnit)) (EIf (EBinOp "||" (EApp (EVar "interfacesDisabled") (ELit LUnit)) (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "checkStoreOffEnv")) (ELit (LString ""))) (ELit (LString "")))) (EApp (EVar "Ok") (EVar "None")) (EBlock (DoLet false false (PVar "measured") (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_PERF")))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STAGE_COUNTS"))) (ELit (LString ""))) (ELit (LString ""))))) (DoLet false false (PVar "root") (EIf (EVar "measured") (EVar "None") (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))) (DoExpr (EApp (EApp (EApp (EVar "checkStoreAsked") (EApp (EVar "getEnv") (EVar "checkStoreEnv"))) (EVar "root")) (EApp (EVar "checkMaker") (EApp (EVar "buildFingerprint") (ELit LUnit))))))))
(DTypeSig true "checkMadeBy" (TyCon "MadeBy"))
(DFunDef false "checkMadeBy" () (ERecordCreate "MadeBy" ((fa "mbRoots" (EListLit (ELit (LString "compiler/driver/module_store.mdk")) (ELit (LString "compiler/driver/diagnostics.mdk")) (ELit (LString "compiler/driver/interface_files.mdk")))) (fa "mbLeaves" (EListLit (ELit (LString "compiler/driver/medaka_cli.mdk")) (ELit (LString "compiler/driver/cli_args.mdk")) (ELit (LString "compiler/driver/install_root.mdk")) (ELit (LString "compiler/driver/prelude_sources.mdk")) (ELit (LString "compiler/driver/check_json.mdk")) (ELit (LString "compiler/driver/diag_json.mdk")) (ELit (LString "compiler/driver/diag_report.mdk")) (ELit (LString "compiler/driver/main_shape.mdk")) (ELit (LString "compiler/tools/check_verb.mdk")) (ELit (LString "compiler/tools/interface_cmd.mdk")))) (fa "mbTrees" (EListLit (ELit (LString "compiler/ir/")) (ELit (LString "compiler/backend/")))) (fa "mbRecord" (ELit (LString "check-maker"))) (fa "mbLabel" (ELit (LString "check"))))))
(DTypeSig false "checkMaker" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "checkMaker" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "checkMaker" ((PVar "baked")) (EApp (EApp (EVar "makerOf") (EVar "checkMadeBy")) (EVar "baked")))
(DTypeSig true "checkedModulePath" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "Bool") (TyFun (TyCon "FileKey") (TyCon "String")))))
(DFunDef false "checkedModulePath" ((PVar "store") (PVar "owned") (PVar "key")) (EBlock (DoLet false false (PVar "named") (EIf (EVar "owned") (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib\n")) (EApp (EVar "$core.display") (EApp (EVar "fileKeyText") (EVar "key")))) (ELit (LString ""))) (EApp (EVar "fileKeyText") (EVar "key")))) (DoExpr (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "checked")))) (EApp (EVar "shortDigest") (EVar "named")))) (ELit (LString "m.mdk"))))))
(DData Public "CheckPending" () ((variant "CheckPending" (ConNamed (field "cpStore" (TyCon "ModuleStore")) (field "cpModules" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")))) (field "cpSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "cpExpected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "cpBodies" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "cpContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "cpCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "cpGraph" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig false "bodiesPath" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "bodiesPath" ((PVar "base") (PVar "trusted")) (EBinOp "++" (EVar "base") (EIf (EVar "trusted") (ELit (LString "r1")) (ELit (LString "r0")))))
(DTypeSig true "seedCheckStore" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPending")))))))))))
(DFunDef false "seedCheckStore" ((PVar "store") (PVar "inputs") (PVar "owned") (PVar "libraries") (PVar "saved") (PVar "trusted") (PVar "loaded") (PVar "desugared")) (EBlock (DoLet false true (PVar "base") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "checkedModulePath") (EVar "store")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "key") "fkModule")) (EVar "owned"))) (EVar "key")))) (DoLet false false (PVar "keyed") (ERecordUpdate (EVar "inputs") ((fa "pnCompiler" (EFieldAccess (EVar "store") "stCompiler"))))) (DoLet false false (PVar "found") (EAnnot (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedStoredFactFiles") (EVar "base")) (EVar "keyed")) (EVar "owned")) (EVar "libraries")) (EVar "saved")) (EVar "loaded")) (EVar "desugared")) (TyCon "FactSeed"))) (DoLet false false (PVar "read") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "m") (PVar "key"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "found") "fsAgreeing")) (EApp (EVar "readFile") (EApp (EApp (EVar "bodiesPath") (EApp (EVar "base") (EVar "key"))) (EApp (EVar "trusted") (EFieldAccess (EVar "m") "lmId"))))) (arm (PTuple (PCon "Some" (PVar "mark")) (PCon "Ok" (PVar "text"))) ((GBool (EBinOp "==" (EApp (EVar "S.trim") (EVar "text")) (EVar "mark")))) (EApp (EVar "Some") (EFieldAccess (EVar "m") "lmId"))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "found") "fsKeyed"))) (DoExpr (ERecordCreate "CheckPending" ((fa "cpStore" (EVar "store")) (fa "cpModules" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ETuple (EVar "m") (EVar "key") (EApp (EVar "base") (EVar "key"))))) (EFieldAccess (EVar "found") "fsKeyed"))) (fa "cpSeeded" (EFieldAccess (EVar "found") "fsSeeded")) (fa "cpExpected" (EFieldAccess (EVar "found") "fsExpected")) (fa "cpBodies" (EApp (EApp (EVar "omFromNames") (EVar "read")) (EVar "omEmpty"))) (fa "cpContent" (EFieldAccess (EVar "found") "fsContent")) (fa "cpCarried" (EFieldAccess (EVar "found") "fsCarried")) (fa "cpGraph" (EFieldAccess (EVar "found") "fsGraph")))))))
(DData Public "Found" () ((variant "Found" (ConNamed (field "fdClean" (TyCon "Bool")) (field "fdRows" (TyApp (TyCon "List") (TyCon "TcDiag")))))) ())
(DTypeSig true "persistChecked" (TyFun (TyCon "CheckPending") (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "persistChecked" ((PVar "pending") (PVar "rows")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EVar "pending") "cpStore")) (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mi")) (ETuple (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mi")))) (EApp (EVar "currentModuleInterfaces") (ELit LUnit)))) (EVar "omEmpty"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "foundIn") (EVar "recorded")) (EVar "rows"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "keptModules") (EVar "found")) (EFieldAccess (EVar "pending") "cpGraph"))) (DoLet false false (PVar "versions") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "checked")))) (DoLet false false (PVar "said") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "checkStoreEnv")) (ELit (LString ""))) (ELit (LString ""))) (EVar "SayFailure") (EVar "KeepQuiet"))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EFieldAccess (EVar "store") "stDir")) (EFieldAccess (EVar "store") "stDir") (EVar "versions")))) (DoLet false false (PVar "join") (EApp (EVar "driveJoin") (ELit LUnit))) (DoLet false false PWild (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ok") (PTuple (PVar "m") (PVar "key") (PVar "base"))) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "kept")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "persistFacts") (EVar "said")) (EVar "join")) (EVar "recorded")) (EVar "pending")) (EVar "found")) (EVar "ok")) (ETuple (EVar "m") (EVar "key") (EVar "base"))) (EVar "ok")))) (EVar "True")) (EFieldAccess (EVar "pending") "cpModules"))) (DoExpr (EApp (EApp (EVar "trimChecked") (EVar "versionLimit")) (EVar "versions")))))
(DTypeSig true "keepHeads" (TyFun (TyCon "ModuleStore") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "keepHeads" ((PVar "store") (PVar "parsed")) (EBlock (DoLet false false (PVar "said") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "checkStoreEnv")) (ELit (LString ""))) (ELit (LString ""))) (EVar "SayFailure") (EVar "KeepQuiet"))) (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "heads")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "parsed")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EFieldAccess (EVar "store") "stDir")) (EFieldAccess (EVar "store") "stDir") (EVar "dir")))) (DoLet false false PWild (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ok") (PTuple (PVar "digest") (PVar "decls"))) (EApp (EApp (EApp (EApp (EVar "storeWriteCounted") (ELit (LString "modstore.heads.write"))) (EVar "said")) (EVar "ok")) (ELam (PWild) (EListLit (ETuple (EApp (EApp (EVar "storedHeadsPath") (EVar "store")) (EVar "digest")) (EApp (EApp (EVar "savedHeadsFile") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler"))) (EVar "decls")))))))) (EVar "True")) (EVar "parsed"))) (DoExpr (EApp (EApp (EVar "trimFiles") (EVar "versionLimit")) (EVar "dir"))))))))
(DTypeSig true "persistBodies" (TyFun (TyCon "CheckPending") (TyFun (TyCon "PreludeInputs") (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))) (TyFun (TyApp (TyCon "List") (TyCon "ObservedAsk")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "persistBodies" ((PVar "pending") (PVar "inputs") (PVar "rows") (PVar "asks")) (EBlock (DoLet false false (PVar "store") (EFieldAccess (EVar "pending") "cpStore")) (DoLet false false (PVar "recorded") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mi")) (ETuple (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mi")))) (EApp (EVar "currentModuleInterfaces") (ELit LUnit)))) (EVar "omEmpty"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "keptModules") (EApp (EApp (EVar "foundIn") (EVar "recorded")) (EVar "rows"))) (EFieldAccess (EVar "pending") "cpGraph"))) (DoLet false true (PVar "held") (ELam ((PVar "mid")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "kept")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "pending") "cpSeeded")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "mi")) () (EBinOp "/=" (EFieldAccess (EVar "mi") "miContent") (ELit (LString "")))) (arm (PCon "None") () (EVar "False"))))))) (DoLet false false (PVar "said") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "checkStoreEnv")) (ELit (LString ""))) (ELit (LString ""))) (EVar "SayFailure") (EVar "KeepQuiet"))) (DoLet false false (PVar "bases") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") PWild (PVar "base"))) (ETuple (EFieldAccess (EVar "m") "lmId") (EVar "base")))) (EFieldAccess (EVar "pending") "cpModules"))) (EVar "omEmpty"))) (DoLet false true (PVar "identity") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "mi")) () (EApp (EVar "Some") (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))) (arm (PCon "None") () (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "pending") "cpSeeded")))))) (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "store") "stDir")) (ELit (LString "observed")))) (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EFieldAccess (EVar "store") "stDir")) (EFieldAccess (EVar "store") "stDir") (EVar "dir")))) (DoLet false false PWild (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ok") (PVar "ask")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "ask") "oaModule")) (EFieldAccess (EVar "pending") "cpContent")) (arm (PCon "Some" (PVar "digest")) ((GBool (EApp (EVar "held") (EFieldAccess (EVar "ask") "oaModule")))) (EBlock (DoLet false false (PVar "read") (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "ask") "oaModule")) (EVar "bases")) (arm (PCon "Some" (PVar "base")) () (EMatch (EApp (EApp (EVar "recordedNow") (EVar "identity")) (EVar "base")) (arm (PCon "Some" (PVar "mark")) () (EListLit (ETuple (EApp (EApp (EVar "bodiesPath") (EVar "base")) (EFieldAccess (EVar "ask") "oaTrusted")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mark"))) (ELit (LString "\n")))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeWriteCounted") (ELit (LString "modstore.bodies.write"))) (EVar "said")) (EVar "ok")) (ELam (PWild) (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "observedDigestPath") (EVar "store")) (EVar "inputs")) (EVar "ask")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "\n")))) (EVar "read"))))))) (arm PWild () (EVar "ok"))))) (EVar "True")) (EVar "asks"))) (DoExpr (EApp (EApp (EVar "trimFiles") (EVar "versionLimit")) (EVar "dir")))))
(DTypeSig false "trimFiles" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "trimFiles" ((PVar "limit") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "names")) (EVar "limit")) (EBlock (DoLet false true (PVar "age") (ELam ((PVar "name")) (EMatch (EApp (EVar "statFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mtime"))) () (EVar "mtime")) (arm (PCon "Err" PWild) () (ELit (LFloat 0.0)))))) (DoLet false false (PVar "byAge") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "age") (EVar "name")) (EVar "name")))) (EVar "names")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EApp (EApp (EVar "bestEffort") (ELit (LString "another check may have removed it"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name")))))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "names")) (EBinOp "/" (EVar "limit") (ELit (LInt 2))))) (EVar "byAge")))))) (ELit LUnit)))))
(DTypeSig false "versionLimit" (TyCon "Int"))
(DFunDef false "versionLimit" () (ELit (LInt 16384)))
(DTypeSig false "trimChecked" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "trimChecked" ((PVar "limit") (PVar "dir")) (EApp (EApp (EApp (EVar "trimVersions") (EVar "versionAge")) (EVar "limit")) (EVar "dir")))
(DTypeSig true "trimVersions" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "trimVersions" ((PVar "age") (PVar "limit") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "names")) (EVar "limit")) (EBlock (DoLet false false (PVar "dated") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "age") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (EVar "name")))) (EVar "names"))) (DoLet false false (PVar "byAge") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))) (EVar "dated"))) (DoExpr (EApp (EApp (EVar "removeVersions") (EVar "dir")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "names")) (EBinOp "/" (EVar "limit") (ELit (LInt 2))))) (EVar "byAge")))))) (ELit LUnit)))))
(DTypeSig false "versionAge" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "versionAge" ((PVar "version")) (EMatch (EApp (EVar "statFile") (EApp (EApp (EVar "joinPath") (EVar "version")) (ELit (LString "m.mdki")))) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mtime"))) () (EVar "mtime")) (arm (PCon "Err" PWild) () (ELit (LFloat 0.0)))))
(DTypeSig false "removeVersions" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeVersions" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeVersions" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "version") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (DoLet false false (PVar "files") (EMatch (EApp (EVar "listDir") (EVar "version")) (arm (PCon "Ok" (PVar "found")) () (EVar "found")) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EApp (EApp (EVar "bestEffort") (ELit (LString "another check may have removed it"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "joinPath") (EVar "version")) (EVar "file")))))) (EVar "files"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "another check may be writing it"))) (EApp (EVar "removeDir") (EVar "version")))) (DoExpr (EApp (EApp (EVar "removeVersions") (EVar "dir")) (EVar "rest")))))
(DTypeSig true "soundModules" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "soundModules" ((PVar "clean") (PVar "graph")) (EBlock (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EVar "mid") (ELit LUnit)))) (EVar "graph"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "sound") (PTuple (PVar "mid") (PVar "imports"))) (EIf (EBinOp "&&" (EApp (EVar "clean") (EVar "mid")) (EApp (EApp (EDictApp "all") (ELam ((PVar "i")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "among"))) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "sound"))))) (EVar "imports"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "sound")) (EVar "sound")))) (EVar "omEmpty")) (EVar "graph")))))
(DTypeSig true "keptModules" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Found"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "keptModules" ((PVar "found") (PVar "graph")) (EBlock (DoLet false true (PVar "clean") (ELam ((PVar "mid")) (EMatch (EApp (EVar "found") (EVar "mid")) (arm (PCon "Some" (PVar "said")) () (EFieldAccess (EVar "said") "fdClean")) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "sound") (EApp (EApp (EVar "soundModules") (EVar "clean")) (EVar "graph"))) (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EVar "mid") (ELit LUnit)))) (EVar "graph"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "kept") (PTuple (PVar "mid") (PVar "imports"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "found") (EVar "mid"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "i")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "among"))) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "sound"))))) (EVar "imports"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EVar "kept")) (EVar "kept")))) (EVar "sound")) (EVar "graph")))))
(DTypeSig false "foundIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface")) (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Found"))))))
(DFunDef false "foundIn" ((PVar "recorded") (PVar "rows") (PVar "mid")) (EApp (EApp (EVar "rows") (EVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "recorded")) (arm (PCon "Some" (PVar "mi")) () (EApp (EVar "interfaceErrors") (EVar "mi"))) (arm (PCon "None") () (EListLit)))))
(DTypeSig false "keptIdentity" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "ModuleInterface") (TyCon "String"))))
(DFunDef false "keptIdentity" ((PVar "content") (PVar "mi")) (EMatch (ETuple (EFieldAccess (EVar "mi") "miSticky") (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "content"))) (arm (PTuple (PCons PWild PWild) (PCon "Some" (PVar "decls"))) () (EApp (EApp (EApp (EVar "observedIdentity") (EVar "decls")) (EApp (EVar "observedInterfaceText") (ERecordUpdate (EVar "mi") ((fa "miSticky" (EListLit)))))) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkImports"))) (arm PWild () (EFieldAccess (EVar "mi") "miContent"))))
(DTypeSig false "persistFacts" (TyFun (TyCon "OnFailure") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleInterface")) (TyFun (TyCon "CheckPending") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Found"))) (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "LoadedModule") (TyCon "FileKey") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))))
(DFunDef false "persistFacts" ((PVar "said") (PVar "join") (PVar "recorded") (PVar "pending") (PVar "found") (PVar "writable") (PTuple (PVar "m") (PVar "key") (PVar "base"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "recorded")) (EApp (EVar "found") (EFieldAccess (EVar "m") "lmId"))) (arm (PTuple (PCon "Some" (PVar "mi")) (PCon "Some" (PRec "Found" ((rf "fdRows" (PVar "carried"))) false))) ((GBool (EBinOp "&&" (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "pending") "cpSeeded")) (EApp (EVar "Some") (EApp (EVar "moduleInterfaceIdentity") (EVar "mi")))) (EBinOp "/=" (EFieldAccess (EVar "mi") "miContent") (ELit (LString "")))))) (EBlock (DoExpr (EApp (EVar "ensureDirs") (EListLit (EApp (EVar "dirOf") (EVar "base"))))) (DoExpr (EApp (EApp (EApp (EVar "storeWriteSaying") (EVar "said")) (EVar "writable")) (ELam (PWild) (EBlock (DoLet false false (PTuple (PVar "mid") (PTuple PWild (PVar "errs") (PVar "warns"))) (EFieldAccess (EVar "mi") "miRow")) (DoLet false false (PVar "read") (ERecordUpdate (EVar "mi") ((fa "miRow" (ETuple (EVar "mid") (ETuple (EListLit) (EVar "errs") (EVar "warns")))) (fa "miBinders" (EListLit))))) (DoLet false false (PVar "sections") (EListLit (ERecordCreate "ModuleSection" ((fa "msJoins" (EListLit (EVar "join"))) (fa "msInterface" (EVar "read")))))) (DoLet false false (PVar "high") (EApp (EApp (EMethodRef "max") (EApp (EVar "highWaterOfSections") (EVar "sections"))) (EApp (EVar "interfaceHighWater") (ELit LUnit)))) (DoLet false false (PVar "facts") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileCarrying") (EVar "factsFileCodec")) (EVar "key")) (EVar "high")) (EVar "carried")) (EVar "sections"))) (DoExpr (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "i"))) (EVar "facts")) (ETuple (EApp (EVar "observedPath") (EVar "base")) (EApp (EApp (EApp (EVar "encodeObserved") (EApp (EApp (EVar "keptIdentity") (EFieldAccess (EVar "pending") "cpContent")) (EVar "mi"))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "ident"))) (EBinOp "/=" (EVar "ident") (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkImports"))) (EVar "facts"))))))))))) (arm PWild () (EVar "writable"))))
(DTypeSig false "interfaceErrors" (TyFun (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "interfaceErrors" ((PVar "mi")) (EBlock (DoLet false false (PTuple PWild (PTuple PWild (PVar "errs") PWild)) (EFieldAccess (EVar "mi") "miRow")) (DoExpr (EVar "errs"))))
(DTypeSig false "persistParse" (TyFun (TyCon "ModuleStore") (TyFun (TyCon "Bool") (TyFun (TyCon "ParsedMiss") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "persistParse" ((PVar "store") (PVar "writable") (PCon "ParsedMiss" (PVar "file") (PVar "digest") (PVar "decls"))) (EApp (EApp (EVar "storeWrite") (EVar "writable")) (ELam (PWild) (EListLit (ETuple (EVar "file") (EApp (EApp (EVar "savedSyntaxFile") (EApp (EApp (EApp (EVar "moduleDeclsKey") (ELit (LString ""))) (EVar "digest")) (EFieldAccess (EVar "store") "stCompiler"))) (EVar "decls")))))))
