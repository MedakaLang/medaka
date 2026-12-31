# META
source_lines=1276
stages=DESUGAR,MARK
# SOURCE
{- interface_cmd.mdk: `medaka interface write|show|verify`, the driver for the
   prelude interface file (`<module>.mdki`, the format of `types.interface_sexp`)
   and for the interface file of every other stdlib module (`<module>.mdki`, the
   format of `types.module_interface_sexp`).

   `write` is the prelude's judge: it type-checks the module on the
   diagnostics arm under each named target profile, and only a module that
   checks clean under all of them leaves a file.  It also elaborates the module
   once through the tree arm and writes the elaborated trees beside the
   interface (`<module>.mdke`, the format of `types.prelude_elab`), and the
   desugared declarations those trees came from (`<module>.mdkd`, the format
   of `types.prelude_decls`).  `show` prints a file's header and what it
   holds.  `verify` compares the key each file was written under with the key
   its module has now.

   A module other than the prelude is checked with the others of one `write` in
   one drive per profile; its file is the interface the drive recorded for it,
   under the key of its import closure. Its companion `.mdke` holds the marked
   declarations and evidence needed by elaboration. -}

import types.tc_state.{interfaceHighWater}
import types.tc_drive.{StepKeys(..)}
import support.path.{hostText, hostTextAt, dirOf, baseName, joinPath}
import args.{
  Args, ArgSpec, FlagSpec, spec, switch, valueList, withStrictDash, parse, flag,
  flagValues, unknownFlagMessage
}
import list.{zip, unique, unsnoc}
import string as S
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeFile}
import driver.prelude_write.{elaborateCore}
import support.replace_file.{writeAllAtomically}
import driver.interface_files.{
  PreludeInputs(..), preludeInterfaceKey, faultComponent, FileVerdict(..),
  LoadedModule(..), Probe(..), moduleInterfacePath, stdlibRootOf, moduleIdUnder,
  withProbe, loadModuleClosure, moduleFileKeys, moduleFileVerdicts, driveJoin,
  stdlibModulePaths, highWaterOfSections, savedSyntaxFile
}
import driver.diagnostic_value.{Diag}
import driver.diagnostics.{
  analyzeFrom, analyzeProjectKeyed, freshLoad, openQuery, diagIsError,
  chainKeyOf, desugaredModPairs, graphIdOf, GraphId(..), frontEnd,
  FrontDriveIn(..), FrontInput(..), FrontOutput(..), FrontPolicy(..),
  FrontProgram(..), ChainSteps(..), preludeDriveInputs, siblingPairsOf,
  rawPassRows
}
import driver.stdlib_exports.{stdlibExportsReader}
import driver.diag_text.{ppDiagCliSrc}
import driver.module_trust.{isPreludeFile, stdlibOwnership, projectTrust}
import driver.loader.{loadProgramFilesLocatedNotesE}
import driver.load_records.{idAndDecls}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.parser.{parseLocated}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omHasKey, omLookup, omFromNames
}
import support.stage_count.{failWith, stageExit}
import support.util.{joinNl, joinWith, lookupAssoc, preludeModuleId}
import types.effect_rows.{Atom, renderAtom}
import types.interface_frame.{KeyGate, noGate}
import types.module_interface.{
  FileKey(..), ModuleInterface(..), ModuleTrees(..), ModuleKey(..),
  currentModuleInterfaces, retainModuleInterfaces
}
import types.module_interface_sexp.{
  ModuleSection(..), ModuleFileCodec(..), factsFileCodec, factsFileCodecReading,
  fullSectionReader, encodeModuleFileOf, carriedText, decodeModuleFileGatedWith,
  isModuleFile, readModuleFileKeyWith
}
import types.module_tree_sexp.{treeFileCodec, treeFileTag, treePayloadOf}
import types.interface_sexp.{
  PreludeInterfaceFile(..), InterfaceSection(..), encodeInterface,
  readInterface, readInterfaceGated, renderFault, mergeSections
}
import types.prelude_elab.{
  PreludeElab(..), encodeElabFile, readElabFile, readElabFileGated, elabKeyOf,
  framedDigestOf, renderElabFault
}
import types.prelude_decls.{
  PreludeDecls(..), preludeDeclsOf, encodeDeclsFile, readDeclsFile, declsKeyOf,
  readDeclsFramedGated, acceptedDeclsBody, renderDeclsFault, moduleDeclsTag,
  moduleDeclsKey, readModuleDecls, renderModuleDeclsFault
}
import types.prelude_interface.{
  PreludeInterface(..), InterfaceKey(..), keysMatch, currentPreludeInterface
}
import types.publish.{ppPubScheme}
import types.target_profile.{TargetProfile, lookupProfile, selectedProfile}
import types.typecheck.{elaborateModulesChainReport}

-- ── help ────────────────────────────────────────────────────────────────────

export
interfaceHelpText : String
interfaceHelpText = stringConcat [
  "medaka interface — Write, show and verify the interface file of the prelude and of every other stdlib module\n",
  "\n",
  "Usage:\n",
  "  medaka interface write  (<module.mdk>... | --stdlib) [--target <profile>]...\n",
  "  medaka interface show   <file.mdki|file.mdke|file.mdkd>\n",
  "  medaka interface verify (<module.mdk>... | --stdlib)\n",
  "\n",
  "  --stdlib  names, in place of modules, every stdlib module below the stdlib\n",
  "          directory this binary resolves (MEDAKA_ROOT, else the binary's own\n",
  "          directory): core, runtime and every other module that is not a test.\n",
  "\n",
  "  write   type-checks each module under each --target profile and writes\n",
  "          <module>.mdki beside it.  Without --target the profiles are the full\n",
  "          IO join and wasmgc/browser-worker.\n",
  "          The prelude's core.mdk is checked with runtime.mdk beside it; it\n",
  "          also gets <module>.mdke, the module elaborated once with no user\n",
  "          module, and <module>.mdkd, the desugared declarations of\n",
  "          runtime.mdk and the module.  A core with a type error leaves no\n",
  "          file.\n",
  "          Any other module is checked with the others of the same command, one\n",
  "          drive per profile, below the stdlib directory that holds runtime.mdk\n",
  "          and core.mdk.  Its file holds one section per distinct interface,\n",
  "          each listing the joins it is valid under, and is keyed by the\n",
  "          module's import closure. Its .mdke companion holds the marked trees\n",
  "          and their evidence. Its .mdkd holds the located parser output.\n",
  "          A module that does not check under a\n",
  "          profile leaves no section for it; a module that checks under none,\n",
  "          or whose import does not, leaves no file, its diagnostics are\n",
  "          printed and the command exits 1; the other modules named are\n",
  "          still written.  A module that does not load (an import that\n",
  "          names no module) fails the whole command: nothing is written.\n",
  "  show    prints the header and every published row of a prelude .mdki, the\n",
  "          header and counts of a module's .mdki, or of a .mdke or .mdkd.\n",
  "  verify  prints `fresh`, `stale: <component>` or `missing`; exit 0 only on\n",
  "          `fresh`.  The prelude needs all three files fresh; any other module\n",
  "          needs its interface, trees and syntax. The verdict names what differs (module,\n",
  "          source, imports, prelude, compiler or format).  With several\n",
  "          modules each line is `<module.mdk>: <verdict>`.\n",
  "\n",
  "  -h, --help  prints this help.\n",
]

writeSpec : ArgSpec
writeSpec =
  withStrictDash
    (spec "interface write" [
      helpSwitch,
      stdlibSwitch,
      valueList
        ["--target"]
        "PROFILE"
        "a target profile whose IO join gets a section (repeatable)",
    ])

plainSpec : String -> ArgSpec
plainSpec verb = withStrictDash (spec verb [helpSwitch])

verifySpec : ArgSpec
verifySpec = withStrictDash (spec "interface verify" [helpSwitch, stdlibSwitch])

stdlibSwitch : FlagSpec
stdlibSwitch =
  switch ["--stdlib"] "every stdlib module below the stdlib directory in use"

helpSwitch : FlagSpec
helpSwitch = switch ["--help", "-h"] "print this help"

-- ── the key ─────────────────────────────────────────────────────────────────

-- What [modulePath] is checked and keyed from: its directory as the stdlib, the
-- two prelude texts, and the compiler running now.
inputsOf : String -> String -> String -> PreludeInputs
inputsOf modulePath runtimeSrc coreSrc = PreludeInputs {
  pnStdlibDir = dirOf modulePath,
  pnRuntimeSrc = runtimeSrc,
  pnCoreSrc = coreSrc,
  pnCompiler = buildFingerprint (),
}

-- The interface file is named for the module it was built from.
interfacePath : String -> String
interfacePath modulePath = modulePath ++ "i"

-- The elaborated trees are named for the module the same way.
elabPath : String -> String
elabPath modulePath = modulePath ++ "e"

-- The desugared declarations are named for the module the same way.
declsPath : String -> String
declsPath modulePath = modulePath ++ "d"

runtimePathOf : String -> String
runtimePathOf modulePath = joinPath (dirOf modulePath) "runtime.mdk"

-- ── write ───────────────────────────────────────────────────────────────────

defaultTargets : List String
defaultTargets = ["", "wasmgc/browser-worker"]

profileOfTarget : String -> Result String (Option TargetProfile)
profileOfTarget "" = Ok None
profileOfTarget name = map Some (lookupProfile name)

-- [body] run with [profile] selected, the previous selection restored after it.
withProfile : Option TargetProfile -> (Unit -> <IO> a) -> <IO> a
withProfile profile body =
  let saved = !selectedProfile
  selectedProfile := profile
  let result = body ()
  selectedProfile := saved
  result

-- The targets a write is asked for, else the default ones.
targetsOrDefault : List String -> List String
targetsOrDefault targets = if isEmpty targets then defaultTargets else targets

-- The module checked as a user file under [profile], on the diagnostics arm: the
-- verdict.  A trivial program is then driven against the same prelude, which
-- leaves the prelude's interface in the process cache under the profile's IO
-- join (a drive of the prelude's own text as the user file leaves none).
-- Errors come back rendered.
driveUnder : PreludeInputs ->
  String ->
  Option TargetProfile ->
  <IO> Result String (List (List Atom, PreludeInterface))
driveUnder inputs modulePath profile =
  let coreSrc = inputs.pnCoreSrc
  let (errors, trivial) = withProfile profile (_ => driveCore inputs)
  match (errors, length trivial)
    ([], _) => match currentPreludeInterface ()
      [] => Err "medaka interface write: the check left no prelude interface"
      sections => Ok (flatMap (s => map (j => (j, snd s)) (fst s)) sections)
    _ => Err (joinNl (map (ppDiagCliSrc coreSrc modulePath) errors))

-- The errors of the prelude's own check as a user file, and, when there are
-- none, the diagnostics of the trivial program driven after it.
driveCore : PreludeInputs -> <IO> (List Diag, List Diag)
driveCore inputs =
  let exports = stdlibExportsReader [inputs.pnStdlibDir]
  let runtimeSrc = inputs.pnRuntimeSrc
  let coreSrc = inputs.pnCoreSrc
  let errors =
    filter
      diagIsError
      (analyzeFrom
        exports
        preludeModuleId
        runtimeSrc
        coreSrc
        (parseLocated coreSrc))
  let trivial = match errors
    [] => analyzeFrom exports "" runtimeSrc coreSrc (parseLocated "x = 1\n")
    _ => []
  (errors, trivial)

-- The interface file of the prelude [modulePath] names, from its two texts, checked
-- under [targets] (profile names; none means the default targets).
buildInterfaceFileFrom : String ->
  String ->
  String ->
  List String ->
  <IO> Result String PreludeInterfaceFile
buildInterfaceFileFrom modulePath runtimeSrc coreSrc targets = do
  profiles <- traverse profileOfTarget (targetsOrDefault targets)
  let inputs = inputsOf modulePath runtimeSrc coreSrc
  drives <- traverse (driveUnder inputs modulePath) profiles
  Ok PreludeInterfaceFile {
    ifKey = preludeInterfaceKey (baseName modulePath) inputs,
    ifSections = mergeSections (flatMap (d => d) drives),
  }

-- The desugared trees the elaboration ran on, with their binder counters.  Core
-- is the process's first minting, so its first ordinal is the elaboration's.
declsOf : String -> String -> PreludeElab -> Result String PreludeDecls
declsOf runtimeSrc coreSrc elab = do
  pd <- preludeDeclsOf (desugaredPrelude runtimeSrc) (desugaredPrelude coreSrc)
  if pd.pdCore.ptBase == elab.peBinderBase then
    Ok pd
  else
    Err
      "medaka interface write: the desugared core and its elaboration disagree on the first binder ordinal"

-- The three files for [modulePath]: the interface file, the elaborated trees
-- under the same key, and the desugared declarations the trees came from.  A
-- type error shows as the interface check's diagnostic.
buildBoth : String ->
  List String ->
  <IO> Result String (PreludeInterfaceFile, PreludeElab, PreludeDecls)
buildBoth modulePath targets = match (
  readPreludeFile (runtimePathOf modulePath),
  readPreludeFile modulePath,
)
  (Ok runtimeSrc, Ok coreSrc) =>
    let elab =
      mapErr
        (e => "medaka interface write: \{e}")
        (elaborateCore runtimeSrc coreSrc)
    do
      file <- buildInterfaceFileFrom modulePath runtimeSrc coreSrc targets
      do
        e <- elab
        pd <- declsOf runtimeSrc coreSrc e
        Ok (file, e, pd)
  (Err e, _) => Err e
  (_, Err e) => Err e

-- The `show` failure for a file that could not be read.
cannotReadInterface : String -> String -> <IO> Unit
cannotReadInterface path e =
  failWith "medaka interface show: cannot read `\{path}`: \{hostTextAt path e}"

-- The refusal of a write by a compiler whose build fingerprint is [fingerprint],
-- if it has none: its files could not be told from another unstamped
-- compiler's.
unstampedRefusal : String -> Option String
unstampedRefusal "" =
  Some
    "medaka interface write: this binary carries no build fingerprint (an unstamped build), so a file it wrote could not be told from another unstamped compiler's; build with `make medaka`"
unstampedRefusal _ = None

writeCmd : String -> List String -> <IO> Unit
writeCmd modulePath targets = match unstampedRefusal (buildFingerprint ())
  Some refusal => failWith refusal
  None => match buildBoth modulePath targets
    Err e => failWith e
    Ok (file, elab, decls) => match writeAllAtomically [
      (declsPath modulePath, encodeDeclsFile (declsKeyOf file.ifKey) decls),
      (elabPath modulePath, encodeElabFile (elabKeyOf file.ifKey) elab),
      (interfacePath modulePath, encodeInterface file),
    ]
      Err e => failWith "medaka interface write: \{e}"
      Ok _ =>
        putStrLn "wrote \{interfacePath modulePath}"
        putStrLn "wrote \{elabPath modulePath}"
        putStrLn "wrote \{declsPath modulePath}"

-- ── write: the modules other than the prelude ───────────────────────────────

isCore : String -> <IO> Bool
isCore path = any (root => isPreludeFile root path) (stdlibRootOf path)

-- The stdlib directory every module of [paths] lies below, the one holding the
-- prelude texts that its modules are checked and keyed under.
rootOfAll : List String -> <IO> Result String String
rootOfAll paths = do
  roots <- traverse rootOfOne paths
  match roots
    [] => Err "no module was named"
    r :: rest =>
      if all (== r) rest then
        Ok r
      else
        Err
          "the modules lie below different stdlib directories (each stdlib directory holds runtime.mdk and core.mdk)"

rootOfOne : String -> <IO> Result String String
rootOfOne path = match stdlibRootOf path
  Some root => Ok root
  None =>
    Err
      "`\{path}` lies below no stdlib directory (one holding runtime.mdk and core.mdk)"

-- The module id of [path] under [root]: an error for a source file that is not
-- below it.
idOfOne : String -> String -> Result String String
idOfOne root path = match moduleIdUnder root path
  Some mid => Ok mid
  None => Err "`\{path}` is not below `\{root}`"

-- One profile's drive over the modules: the IO joins the profile judges under,
-- the interface recorded for each module that checked, each module's errors
-- by its source path, and the raw-tree diagnostics each module's own body gave
-- (`rawPassRows`), by its source path, as the block a file carries
-- (`carriedText`).  A drive another process made (`startDrive`) hands its
-- interfaces over written, by module id, in [prWritten], and has none in
-- [prInterfaces].
data ProfileRun = ProfileRun {
  prJoins : List (List Atom),
  prInterfaces : List ModuleInterface,
  prWritten : Option (OrdMap (List WrittenSection)),
  prErrors : List (String, List Diag),
  prCarried : List (String, String),
  prHigh : Int,
}

-- A fresh graph per profile. On a rejected resolve the front end still
-- records diagnostics interfaces for every unblocked module.
driveModules : PreludeInputs -> Probe -> Option TargetProfile -> <IO> ProfileRun
driveModules inputs probe profile = withProfile profile (_ =>
  retainModuleInterfaces []
  let buckets = probeDiagnostics inputs probe
  ProfileRun {
    prJoins = [driveJoin ()],
    prInterfaces = currentModuleInterfaces (),
    prWritten = None,
    prErrors = filter (b => not (isEmpty (snd b))) (map errorsOf buckets),
    prCarried =
      filter
        (b => snd b /= "")
        (map (b => (fst b, carriedText (rawPassRows (snd b)))) buckets),
    prHigh = interfaceHighWater (),
  })

probeDiagnostics : PreludeInputs -> Probe -> <IO> List (String, List Diag)
probeDiagnostics inputs probe =
  let exports = stdlibExportsReader probe.pbRoots
  let entry = probe.pbEntry
  let roots = probe.pbRoots
  let rt = inputs.pnRuntimeSrc
  let core = inputs.pnCoreSrc
  match loadProgramFilesLocatedNotesE (_ => None) entry roots
    Err _ =>
      snd
        (analyzeProjectKeyed
          exports
          (openQuery (freshLoad (_ => None) entry roots rt core)))
    Ok (mods, _) =>
      let pairs = map idAndDecls mods
      let (flat, owned) = stdlibOwnership entry roots inputs.pnStdlibDir pairs
      let chain = chainKeyOf entry roots
      let record =
        d =>
          elaborateModulesChainReport
            d.fdInputs
            False
            chain
            (Recording (graphIdOf d.fdMods).giSteps)
            d.fdResolved
      let (trusted, classes) = projectTrust entry roots inputs.pnStdlibDir pairs
      let result = frontEnd exports record FrontInput {
        fiInputs =
          preludeDriveInputs
            !selectedProfile
            rt
            core
            flat
            owned
            (siblingPairsOf roots mods),
        fiAllowInternal = False,
        fiTrusted = trusted,
        fiClasses = classes,
        fiRuntimeSrc = rt,
        fiCoreSrc = core,
        fiPolicy = DriveUnblocked chain RecordSteps,
        fiProgram = FrontGraph mods (desugaredModPairs mods),
      }
      result.foDiags

errorsOf : (String, List Diag) -> (String, List Diag)
errorsOf (path, diags) = (path, filter diagIsError diags)

-- The ids of the modules that have an error in [run], and every module that
-- imports one, directly or not: such a module checked beside a broken import.
taintedIds : List LoadedModule -> ProfileRun -> OrdMap Unit
taintedIds mods run =
  let broken = omFromNames (map fst run.prErrors) omEmpty
  fold
    (acc m =>
      if omHasKey m.lmPath broken || any (i => omHasKey i acc) m.lmImports then
        omInsert m.lmId () acc
      else
        acc)
    omEmpty
    mods

-- The interface of [m] under each run it checked cleanly in, written, with
-- that run's joins.
cleanSections : List LoadedModule ->
  List ProfileRun ->
  LoadedModule ->
  List WrittenSection
cleanSections mods runs m =
  flatMap
    (run =>
      if omHasKey m.lmId (taintedIds mods run) then
        []
      else
        sectionsOf run m.lmId)
    runs

-- What [run] recorded for the module [mid], written.
sectionsOf : ProfileRun -> String -> List WrittenSection
sectionsOf run mid = match run.prWritten
  Some written => optionOr [] (omLookup mid written)
  None =>
    map
      (mi => writtenSection (run.prJoins, mi))
      (filter (mi => mi.miKey.mkModule == mid) run.prInterfaces)

-- The raw-tree diagnostics of [m]'s own body: they do not depend on the IO join,
-- so the first run [m] checked cleanly in gives them.  A module `writeModule`
-- reaches has a clean section, so a clean run exists; none means no rows.
cleanCarried : List LoadedModule -> List ProfileRun -> LoadedModule -> String
cleanCarried mods runs m =
  match find (run => not (omHasKey m.lmId (taintedIds mods run))) runs
    Some run => optionOr "" (lookupAssoc m.lmPath run.prCarried)
    None => ""

-- One module's interface under one drive, written: the drive's joins, the
-- text of the interface in a facts section, that of its trees in a tree
-- section when the drive recorded them, and the high-water of its ids.  The
-- two texts are the whole cost of a file, so each is written once, and what
-- compares two sections and what fills the file both read it.
data WrittenSection = WrittenSection {
  wsJoins : List (List Atom),
  wsFacts : String,
  wsTrees : Option String,
  wsHigh : Int,
}

writtenSection : (List (List Atom), ModuleInterface) -> WrittenSection
writtenSection (joins, mi) = WrittenSection {
  wsJoins = joins,
  wsFacts = factsFileCodec.mfBody mi,
  wsTrees = treePayloadOf mi,
  wsHigh =
    highWaterOfSections [ModuleSection { msJoins = joins, msInterface = mi }],
}

sameFacts : WrittenSection -> WrittenSection -> Bool
sameFacts a b = a.wsFacts == b.wsFacts

sameFactsAndTrees : WrittenSection -> WrittenSection -> Bool
sameFactsAndTrees a b = sameFacts a b && a.wsTrees == b.wsTrees

-- [sections] with those that are written alike ([same]) made one, listing
-- every join of them: a section is addressed by its content, so equal sections
-- share one entry.
mergedSections : (WrittenSection -> WrittenSection -> Bool) ->
  List WrittenSection ->
  List WrittenSection
mergedSections same sections =
  fold (acc s => placeSection same s acc) [] sections

placeSection : (WrittenSection -> WrittenSection -> Bool) ->
  WrittenSection ->
  List WrittenSection ->
  List WrittenSection
placeSection same section acc =
  if any (same section) acc then
    map
      (kept =>
        if same section kept then
          { kept | wsJoins = kept.wsJoins ++ section.wsJoins }
        else
          kept)
      acc
  else
    acc ++ [section]

-- What [m] failed with in every run: its own errors, rendered, else the fact
-- that nothing was recorded for it.
failureLines : List LoadedModule ->
  List ProfileRun ->
  LoadedModule ->
  List String
failureLines mods runs m =
  let own =
    unique
      (flatMap
        (run =>
          flatMap
            (b => map (ppDiagCliSrc m.lmSource m.lmPath) (snd b))
            (filter (b => fst b == m.lmPath) run.prErrors))
        runs)
  if isEmpty own then [notWrittenLine mods runs m] else own

-- Why [m], with no error of its own, was not written: the import of it that
-- does not check (the errors of that import, or of one below it, were printed),
-- else that the check left no interface for it.
notWrittenLine : List LoadedModule -> List ProfileRun -> LoadedModule -> String
notWrittenLine mods runs m =
  let taints = map (taintedIds mods) runs
  match find (i => any (t => omHasKey i t) taints) m.lmImports
    Some i =>
      "medaka interface write: `\{m.lmPath}` was not written: `\{m.lmId}` imports `\{i}`, which does not check"
    None =>
      "medaka interface write: `\{m.lmPath}` was not written: the check left no interface for it"

-- The files of every module of [paths] that checked, written one by one: a module
-- that did not check leaves no file, and the others are still written.  Each
-- module's result is whether its file was written, in the order of [paths]
-- without repeats.
writtenModules : List String ->
  List String ->
  <IO, FFI "c"> Result String (List Bool)
writtenModules paths targets = do
  (inputs, mods, runs, asked) <- buildRuns paths targets
  let ids = map (m => m.lmId) mods
  let keys = zip ids (moduleFileKeys inputs mods)
  let byId = zip ids mods
  Ok
    (map
      (mid => match lookupAssoc mid byId
        Some m => writeModule keys mods runs m
        None => False)
      (unique asked))

-- `writtenModules` for the verb: it exits 1 unless every module was written.
writeModules : List String -> List String -> <IO, FFI "c"> Unit
writeModules paths targets = match unstampedRefusal (buildFingerprint ())
  Some refusal => failWith refusal
  None => match writtenModules paths targets
    Err e => failWith "medaka interface write: \{e}"
    Ok done => if all (ok => ok) done then () else stageExit 1

-- The prelude texts, the loaded modules, each profile's drive and the ids asked
-- for, over one load and one drive per profile.
buildRuns : List String ->
  List String ->
  <IO, FFI "c"> Result String (PreludeInputs, List LoadedModule, List ProfileRun, List String)
buildRuns paths targets = do
  root <- rootOfAll paths
  ids <- traverse (idOfOne root) paths
  runtimeSrc <- readPreludeFile (runtimePathOf (joinPath root "core.mdk"))
  coreSrc <- readPreludeFile (joinPath root "core.mdk")
  profiles <- traverse profileOfTarget (targetsOrDefault targets)
  let inputs = inputsOf (joinPath root "core.mdk") runtimeSrc coreSrc
  mods <- mapErr
    (e => "cannot load \{joinWith ", " paths}: \{e}")
    (loadModuleClosure root ids)
  initial <- withProbe root ids (probe => drivesOf inputs probe ids profiles)
  runs <- traverse
    ((profile, run) => completeUnblocked inputs root mods profile run)
    (zip profiles initial)
  Ok (inputs, mods, runs, ids)

-- ── a drive in a process of its own ──────────────────────────────────────────
--
-- A write checks the modules once a profile, and the drives share nothing but
-- the sources.  So every profile but the last is driven by a process of its
-- own, made before this process drives the last, which leaves what the files
-- take from its drive in a file of its own; this process reads that when its
-- own drive is done.  Under `MEDAKA_INTERFACE_JOBS=1` each such process ends
-- before the next drive starts, and the files written are the same.
--
-- Every drive then starts from the ids this process had before any drive, so
-- two profiles that judge a module alike write the same text for it, and the
-- module's file holds that text once, under both joins.
--
-- Such a process says nothing.  One whose drive has an error to report leaves
-- no file, and so does one that could not be made or did not end well: this
-- process then drives that profile itself.  That drive starts above the ids of
-- the drive before it, so its text for a module differs in them from another
-- profile's, and the module's file holds both.  The last profile stays here
-- because the default's last is the narrow one, under which some modules of
-- the stdlib do not check.

-- The runtime's fork for an attempt the maker can go on without, whose child
-- says nothing, the wait for it (0 when it ended with status 0), and an exit
-- that runs no handler (`runtime/medaka_rt.c`).
extern medakaUnitTry : Unit -> <FFI "c"> Int
extern medakaUnitTried : Int -> <FFI "c"> Int
extern medakaUnitExit : Int -> <FFI "c"> Unit

-- One drive per profile of [profiles], in their order, for the modules [ids].
drivesOf : PreludeInputs ->
  Probe ->
  List String ->
  List (Option TargetProfile) ->
  <IO, FFI "c"> List ProfileRun
drivesOf inputs probe ids profiles = match unsnoc profiles
  None => []
  Some (apart, last) =>
    let start (n, profile) =
      (profile, startDrive inputs probe ids (leftPath probe n) profile)
    let end (profile, child) = (profile, endDrive profile child)
    let orHere (profile, run) =
      optionOrElse (_ => driveModules inputs probe profile) run
    let numbered = zip [1..=length apart] apart
    if getEnv "MEDAKA_INTERFACE_JOBS" == Some "1" then
      let ended = map (one => end (start one)) numbered
      let own = driveModules inputs probe last
      map orHere ended ++ [own]
    else
      let started = map start numbered
      let own = driveModules inputs probe last
      map (end >> orHere) started ++ [own]

-- The file the [n]th process leaves, beside the probe's entry: it is no
-- module, so no drive reads it.
leftPath : Probe -> Int -> String
leftPath probe n = joinPath (dirOf probe.pbEntry) "drive\{intToString n}"

-- A process that drives [profile] and leaves its drive in [path]: its id and
-- the path, or nothing when none could be made.
startDrive : PreludeInputs ->
  Probe ->
  List String ->
  String ->
  Option TargetProfile ->
  <IO, FFI "c"> Option (Int, String)
startDrive inputs probe ids path profile =
  let pid = medakaUnitTry ()
  if pid == 0 then
    let run = driveModules inputs probe profile
    let left = isEmpty run.prErrors && isOk (writeFile path (leftText ids run))
    medakaUnitExit (if left then 0 else 1)
    None
  else if pid < 0 then
    None
  else
    Some (pid, path)

-- The drive of [profile] a started process left, once that process has ended;
-- nothing when it left none that reads.  The file is removed either way.
endDrive : Option TargetProfile ->
  Option (Int, String) ->
  <IO, FFI "c"> Option ProfileRun
endDrive _ None = None
endDrive profile (Some (pid, path)) =
  let ended = medakaUnitTried pid
  let text = readFile path
  bestEffort "a process that left no file has none to remove" (removeFile path)
  match text
    Ok left if ended == 0 =>
      leftRun (withProfile profile (_ => [driveJoin ()])) left
    _ => None

-- What a drive without an error leaves for the process that made it.  A first
-- line holds its high-water.  Then, for each of the modules [ids], a line of
-- `section`, the module's id, the section's high-water and the byte lengths of
-- its two texts (-1 for no trees), with the texts after it; and for each module
-- with a carried block a line of `carried`, its path and the block's byte
-- length, with the block after it.
leftText : List String -> ProfileRun -> String
leftText ids run =
  let asked = omFromNames ids omEmpty
  let sections =
    flatMap
      (mi =>
        if omHasKey mi.miKey.mkModule asked then
          leftSection mi.miKey.mkModule (writtenSection (run.prJoins, mi))
        else
          [])
      run.prInterfaces
  let carried =
    flatMap
      ((path, block) =>
        ["carried\t\{path}\t\{intToString (S.byteLength block)}\n", block])
      run.prCarried
  stringConcat
    ("mdk-drive-1\t\{intToString run.prHigh}\n" :: sections ++ carried)

leftSection : String -> WrittenSection -> List String
leftSection mid s =
  let trees = optionOr "" s.wsTrees
  let treeBytes = if isSome s.wsTrees then S.byteLength trees else 0 - 1
  [
    "section\t\{mid}\t\{intToString s.wsHigh}\t\{intToString (S.byteLength s.wsFacts)}\t\{intToString treeBytes}\n",
    s.wsFacts,
    trees,
  ]

-- `leftText` read back as a drive under [joins], the joins of its profile;
-- nothing for a text that is not one.
leftRun : List (List Atom) -> String -> Option ProfileRun
leftRun joins text =
  let size = S.byteLength text
  -- The line that starts at the byte [from], split at its tabs, and the byte
  -- after it.
  let lineFrom from =
    let end = stringFindBytesFrom "\n" text from
    if end < 0 then
      None
    else
      Some (S.split "\t" (stringSliceBytes from end text), end + 1)
  -- The [bytes] bytes from [from], when the text holds them.
  let bytesFrom from bytes =
    if bytes < 0 || from + bytes > size then
      None
    else
      Some (stringSliceBytes from (from + bytes) text)
  let go from run =
    if from == size then
      Some run
    else do
      (fields, start) <- lineFrom from
      match fields
        ["section", mid, h, f, t] => do
          high <- stringToInt h
          factBytes <- stringToInt f
          treeBytes <- stringToInt t
          facts <- bytesFrom start factBytes
          trees <- bytesFrom (start + factBytes) (max 0 treeBytes)
          let section = WrittenSection {
            wsJoins = joins,
            wsFacts = facts,
            wsTrees = if treeBytes < 0 then None else Some trees,
            wsHigh = high,
          }
          go (start + factBytes + max 0 treeBytes) { run |
            prWritten =
              map
                (written =>
                  omInsert
                    mid
                    (optionOr [] (omLookup mid written) ++ [section])
                    written)
                run.prWritten,
          }
        ["carried", path, b] => do
          bytes <- stringToInt b
          block <- bytesFrom start bytes
          go (start + bytes) { run |
            prCarried = run.prCarried ++ [(path, block)],
          }
        _ => None
  do
    (head, start) <- lineFrom 0
    high <- match head
      ["mdk-drive-1", h] => stringToInt h
      _ => None
    go start ProfileRun {
      prJoins = joins,
      prInterfaces = [],
      prWritten = Some omEmpty,
      prErrors = [],
      prCarried = [],
      prHigh = high,
    }

-- Resolve can reject the synthetic import graph before its tree drive runs.
-- Recheck its unaffected modules together so they still receive both files.
completeUnblocked : PreludeInputs ->
  String ->
  List LoadedModule ->
  Option TargetProfile ->
  ProfileRun ->
  <IO> Result String ProfileRun
completeUnblocked inputs root mods profile run
  | isEmpty run.prErrors = Ok run
  | otherwise =
    let blocked = taintedIds mods run
    let trees =
      omFromNames
        (map
          (mi => mi.miKey.mkModule)
          (filter (mi => isSome mi.miTrees) run.prInterfaces))
        omEmpty
    let missing =
      filter (m => not (omHasKey m.lmId blocked || omHasKey m.lmId trees)) mods
    if isEmpty missing then
      Ok run
    else do
      recovered <- withProbe root (map (m => m.lmId) missing) (probe =>
        driveModules inputs probe profile)
      let replaced = omFromNames (map (m => m.lmId) missing) omEmpty
      Ok ({ run |
        prInterfaces =
          filter
              (mi => omHasKey mi.miKey.mkModule replaced)
              recovered.prInterfaces
            ++ filter
              (mi => not (omHasKey mi.miKey.mkModule replaced))
              run.prInterfaces,
        prErrors = run.prErrors ++ recovered.prErrors,
        prCarried = recovered.prCarried ++ run.prCarried,
        prHigh = max run.prHigh recovered.prHigh,
      })

writeModule : List (String, FileKey) ->
  List LoadedModule ->
  List ProfileRun ->
  LoadedModule ->
  <IO> Bool
writeModule keys mods runs m = match lookupAssoc m.lmId keys
  None => reportFailure mods runs m
  Some key =>
    let clean = cleanSections mods runs m
    let sections = mergedSections sameFacts clean
    if isEmpty sections then
      reportFailure mods runs m
    else
      let target = moduleInterfacePath m.lmPath
      let facts = (
        target,
        encodeModuleFileOf
          factsFileCodec
          key
          (fold max 0 (map (s => s.wsHigh) sections))
          (cleanCarried mods runs m)
          (map (s => (s.wsJoins, s.wsFacts)) sections),
      )
      let trees =
        filterMap
          (s => map (payload => (s.wsJoins, payload)) s.wsTrees)
          (mergedSections
            sameFactsAndTrees
            (filter (s => isSome s.wsTrees) clean))
      let syntax = (
        declsPath m.lmPath,
        savedSyntaxFile
          (moduleDeclsKey m.lmId key.fkSource key.fkCompiler)
          (parseLocated m.lmSource),
      )
      let files =
        if isEmpty trees then
          [facts, syntax]
        else
          [
            facts,
            (
              elabPath m.lmPath,
              encodeModuleFileOf
                (treeFileCodec (snd facts))
                key
                (fold max 0 (map (r => r.prHigh) runs))
                ""
                trees,
            ),
            syntax,
          ]
      match writeAllAtomically files
        Err e =>
          ePutStrLn "medaka interface write: \{e}"
          False
        Ok _ =>
          each (f => putStrLn "wrote \{fst f}") files
          True

reportFailure : List LoadedModule ->
  List ProfileRun ->
  LoadedModule ->
  <IO> Bool
reportFailure mods runs m =
  each ePutStrLn (failureLines mods runs m)
  False

-- ── show ────────────────────────────────────────────────────────────────────

joinView : List Atom -> String
joinView j = joinWith "," (map renderAtom j)

sectionLines : Int -> Int -> InterfaceSection -> List String
sectionLines n total s =
  ["section \{n} of \{total}"]
    ++ map (j => "  join \{joinView j}") s.isJoins
    ++ map
      (row => "  row \{fst row} : \{ppPubScheme (snd row)}")
      s.isInterface.piCore

-- What every framed file's show opens with, then [middle], then the file's own
-- [digest].
showHeaderLines : InterfaceKey -> List String -> String -> List String
showHeaderLines key middle digest =
  ["format \{key.ikFormat}"]
    ++ map (s => "source \{fst s} sha256 \{snd s}") key.ikSources
    ++ ["compiler \{key.ikCompiler}"]
    ++ middle
    ++ ["digest \{digest}"]

-- The header and every section of a decoded file; [digest] is the file's own.
showLines : String -> PreludeInterfaceFile -> List String
showLines digest f =
  let total = length f.ifSections
  showHeaderLines f.ifKey ["sections \{total}"] digest
    ++ flatMap
      (p => sectionLines (fst p) total (snd p))
      (zip [1..=total] f.ifSections)

showCmd : String -> <IO> Unit
showCmd path
  | S.endsWith ".mdk" path =
    failWith
      "medaka interface show: `\{path}` is a source file; show takes the `.mdki`, `.mdke` or `.mdkd` that `medaka interface write` wrote beside it (`\{interfacePath path}`, `\{elabPath path}`, `\{declsPath path}`)"
  | S.endsWith ".mdke" path = showElabFile path
  | S.endsWith ".mdkd" path = showDeclsFile path
  | otherwise = showFile path

-- The header and counts of a desugared-declarations file; [digest] is the
-- file's own.
showDeclsLines : String -> InterfaceKey -> PreludeDecls -> List String
showDeclsLines digest key pd =
  showHeaderLines
    key
    [
      "runtime decls \{length pd.pdRuntime.ptDecls}",
      "core decls \{length pd.pdCore.ptDecls}",
      "binders \{pd.pdRuntime.ptBinders + pd.pdCore.ptBinders}",
      "Nr \{pd.pdRuntime.ptBinders}",
      "B0r \{pd.pdRuntime.ptBase}",
      "Nc \{pd.pdCore.ptBinders}",
      "B0c \{pd.pdCore.ptBase}",
    ]
    digest

showDeclsFile : String -> <IO> Unit
showDeclsFile path = match readFile path
  Err e => cannotReadInterface path e
  Ok text if S.startsWith
    "(\{moduleDeclsTag} "
    text => match readModuleDecls noGate text
    Err fault =>
      failWith
        "medaka interface show: `\{path}`: \{renderModuleDeclsFault fault}"
    Ok (key, decls) =>
      putStrLn
        (joinNl
          (showHeaderLines key ["decls \{length decls}"] (framedDigestOf text)))
  Ok text => match readDeclsFile text
    Err fault =>
      failWith "medaka interface show: `\{path}`: \{renderDeclsFault fault}"
    Ok (key, pd) =>
      putStrLn (joinNl (showDeclsLines (framedDigestOf text) key pd))

-- The header and counts of an elaborated-trees file; [digest] is the file's own.
showElabLines : String -> InterfaceKey -> PreludeElab -> List String
showElabLines digest key pe =
  showHeaderLines
    key
    [
      "decls \{length pe.peDecls}",
      "evidence \{length pe.peEvidence}",
      "binder rows \{length pe.peBinders}",
      "K \{pe.peEvCounter}",
      "L \{pe.peLocalCounter}",
      "N \{pe.peBinderCount}",
      "B0 \{pe.peBinderBase}",
    ]
    digest

showElabFile : String -> <IO> Unit
showElabFile path = match readFile path
  Err e => cannotReadInterface path e
  Ok text if S.startsWith "(\{treeFileTag} " text =>
    let companion = "\{S.take (S.length path - 1) path}i"
    match readFile companion
      Err e => cannotReadInterface companion e
      Ok facts => showModuleFile (treeFileCodec facts) path text
  Ok text => match readElabFile text
    Err fault =>
      failWith "medaka interface show: `\{path}`: \{renderElabFault fault}"
    Ok (key, pe) =>
      putStrLn (joinNl (showElabLines (framedDigestOf text) key pe))

showFile : String -> <IO> Unit
showFile path = match readFile path
  Err e => cannotReadInterface path e
  Ok text =>
    if isModuleFile text then
      showModuleFile (factsFileCodecReading fullSectionReader) path text
    else match readInterface text
      Err fault =>
        failWith "medaka interface show: `\{path}`: \{renderFault fault}"
      Ok (f, digest) => putStrLn (joinNl (showLines digest f))

-- The header of a module's file and the counts of each of its sections.
moduleShowLines : String -> FileKey -> Int -> List ModuleSection -> List String
moduleShowLines digest key high sections =
  let total = length sections
  [
      "format \{key.fkFormat}",
      "module \{key.fkModule}",
      "source sha256 \{key.fkSource}",
    ]
    ++ map (i => "import \{fst i} sha256 \{snd i}") key.fkImports
    ++ map (d => "prelude sha256 \{d}") key.fkPrelude
    ++ [
      "compiler \{key.fkCompiler}",
      "high-water \{high}",
      "sections \{total}",
      "digest \{digest}",
    ]
    ++ flatMap
      (p => moduleSectionLines (fst p) total (snd p))
      (zip [1..=total] sections)

moduleSectionLines : Int -> Int -> ModuleSection -> List String
moduleSectionLines n total s =
  let mi = s.msInterface
  ["section \{n} of \{total}"]
    ++ map (j => "  join \{joinView j}") s.msJoins
    ++ [
      "  exports \{length mi.miExports}",
      "  data types \{length mi.miDataCtors}",
      "  binders \{length mi.miBinders}",
      "  method grants \{length mi.miMethodGrants}",
      "  sticky diagnostics \{length mi.miSticky}",
    ]
    ++ (match mi.miTrees
      None => []
      Some trees => [
        "  marked declarations \{length trees.mtMarked}",
        "  evidence cells \{length trees.mtEvidence}",
        "  grant occurrences \{length trees.mtGrantOccs}",
      ])

-- A module's file, read under the key it claims for itself, so its show is
-- what the file says and not a verdict against the module's sources now.
showModuleFile : ModuleFileCodec -> String -> String -> <IO> Unit
showModuleFile codec path text = match readModuleFileKeyWith codec text
  Err fault => failWith "medaka interface show: `\{path}`: \{renderFault fault}"
  Ok key =>
    let receiver = ModuleKey {
      mkModule = key.fkModule,
      mkSource = "",
      mkImports = [],
      mkGraph = "",
    }
    match decodeModuleFileGatedWith codec (_ => None) receiver text
      Err fault =>
        failWith "medaka interface show: `\{path}`: \{renderFault fault}"
      Ok (high, sections) =>
        putStrLn
          (joinNl (moduleShowLines (framedDigestOf text) key high sections))

-- ── verify ──────────────────────────────────────────────────────────────────

public export data Verdict = Fresh | Stale String | Missing

verdictText : Verdict -> String
verdictText Fresh = "fresh"
verdictText (Stale component) = "stale: \{component}"
verdictText Missing = "missing"

-- The gate a file written under a key of its own format has to pass to stand
-- fresh against [modulePath]'s sources now: [shape] puts the current key in the
-- file's format.  Sources that cannot be read leave nothing fresh.
gateOf : String -> (InterfaceKey -> InterfaceKey) -> <IO> KeyGate
gateOf modulePath shape = match (
  readFile (runtimePathOf modulePath),
  readFile modulePath,
)
  (Ok runtimeSrc, Ok coreSrc) =>
    let current =
      shape
        (preludeInterfaceKey
          (baseName modulePath)
          (inputsOf modulePath runtimeSrc coreSrc))
    stored => keysMatch stored current
  _ => _ => Some "sources"

interfaceVerdictOf : String -> <IO> Verdict
interfaceVerdictOf modulePath = match readFile (interfacePath modulePath)
  Err _ => Missing
  Ok text => match readInterfaceGated (gateOf modulePath (k => k)) text
    Err fault => Stale (faultComponent fault)
    Ok _ => Fresh

-- `verify` is the one command that reads the whole file: the version, the header,
-- the key, the digest, the body and the counters against their rows.  The hot
-- parents read the header alone (`readElabKeyGated`), so a digest-valid file
-- whose counters lie reads as fresh to them; `verify` is where it is called
-- stale.  A stale key is named before any body is decoded.
elabVerdictOf : String -> <IO> Verdict
elabVerdictOf modulePath = match readFile (elabPath modulePath)
  Err _ => Missing
  Ok text => match readElabFileGated (gateOf modulePath elabKeyOf) text
    Err fault => Stale (faultComponent fault)
    Ok _ => Fresh

declsVerdictOf : String -> <IO> Verdict
declsVerdictOf modulePath = match readFile (declsPath modulePath)
  Err _ => Missing
  Ok text => match readDeclsFramedGated (gateOf modulePath declsKeyOf) text
    Err fault => Stale (faultComponent fault)
    Ok (_, covered) => match acceptedDeclsBody covered
      Err fault => Stale (faultComponent fault)
      Ok _ => Fresh

-- How [modulePath]'s three files stand against the module's sources now: fresh
-- only when all are, and a stale or missing elaborated-trees or declarations
-- file is named as such.
verdictOf : String -> <IO> Verdict
verdictOf modulePath = match interfaceVerdictOf modulePath
  Fresh => match elabVerdictOf modulePath
    Fresh => match declsVerdictOf modulePath
      Fresh => Fresh
      Missing => Stale "declarations (.mdkd) missing"
      Stale component => Stale "declarations (.mdkd) \{component}"
    Missing => Stale "elaborated trees (.mdke) missing"
    Stale component => Stale "elaborated trees (.mdke) \{component}"
  other => other

-- The verdict a module's file stands in.
verdictOfModule : FileVerdict -> Verdict
verdictOfModule FileMissing = Missing
verdictOfModule (FileStale component) = Stale component
verdictOfModule _ = Fresh

-- The verdict of each of [paths], in order: the prelude's by its three files,
-- every other module's by its one file against the key of its closure.
verdictsOf : List String -> <IO> Result String (List (String, Verdict))
verdictsOf paths =
  let others = filter (p => not (isCore p)) paths
  match others
    [] => Ok (map (p => (p, verdictOf p)) paths)
    _ => do
      root <- rootOfAll others
      runtimeSrc <- mapErr hostText (readFile (joinPath root "runtime.mdk"))
      coreSrc <- mapErr hostText (readFile (joinPath root "core.mdk"))
      let inputs = inputsOf (joinPath root "core.mdk") runtimeSrc coreSrc
      let moduleVerdicts = moduleFileVerdicts inputs root others
      Ok
        (map
          (p =>
            if isCore p then
              (p, verdictOf p)
            else match lookupAssoc p moduleVerdicts
              Some v => (p, verdictOfModule v)
              None => (p, Missing))
          paths)

verifyCmd : List String -> <IO> Unit
verifyCmd paths = match verdictsOf paths
  Err e => failWith "medaka interface verify: \{e}"
  Ok verdicts =>
    each (v => putStrLn (verdictLine paths v)) verdicts
    if all (v => isFresh (snd v)) verdicts then () else stageExit 1

-- One module prints its verdict alone; several print it after the module.
verdictLine : List String -> (String, Verdict) -> String
verdictLine [_] (_, verdict) = verdictText verdict
verdictLine _ (path, verdict) = "\{path}: \{verdictText verdict}"

isFresh : Verdict -> Bool
isFresh Fresh = True
isFresh _ = False

-- ── dispatch ────────────────────────────────────────────────────────────────

printHelp : Unit -> <IO> Unit
printHelp _ =
  putStrLn interfaceHelpText
  stageExit 0

-- [argv] parsed under [sp], then [run] over the parse; a parse that asks for help
-- prints it instead.
withArgs : ArgSpec -> List String -> (Args -> <IO | e> Unit) -> <IO | e> Unit
withArgs sp argv run = match parse sp argv
  Err m => failWith m
  Ok a => if flag "--help" a then printHelp () else run a

oneModule : ArgSpec -> List String -> (String -> <IO> Unit) -> <IO> Unit
oneModule sp argv run = withArgs sp argv (a => match a.positionals
  [path] => run path
  [] => failWith "usage: \{sp.verb} <path>"
  _ :: extra :: _ => failWith (unknownFlagMessage sp extra))

verifyArgs : List String -> <IO> Unit
verifyArgs argv = withArgs verifySpec argv (a => match askedModules verifySpec a
  Err e => failWith e
  Ok paths => verifyCmd paths)

-- The module sources [a] asks [sp]'s verb for: those named, or with `--stdlib`
-- every stdlib module below the stdlib directory this binary resolves.
askedModules : ArgSpec -> Args -> <IO> Result String (List String)
askedModules sp a = match (flag "--stdlib" a, a.positionals)
  (True, []) => Ok (stdlibModulePaths (installedRoot () ++ "/stdlib"))
  (True, extra :: _) =>
    Err "medaka \{sp.verb}: `--stdlib` takes no module, got `\{extra}`"
  (False, []) => Err "usage: medaka \{sp.verb} (<module.mdk>... | --stdlib)"
  (False, paths) => Ok paths

-- The prelude's core is written first, as the process's first drive, whatever
-- the order of the arguments; the other modules follow in one drive per profile.
writeArgs : List String -> <IO, FFI "c"> Unit
writeArgs argv = withArgs writeSpec argv (a => match askedModules writeSpec a
  Err e => failWith e
  Ok paths =>
    let targets = flagValues "--target" a
    each (p => writeCmd p targets) (filter isCore paths)
    match filter (p => not (isCore p)) paths
      [] => ()
      others => writeModules others targets)

{- | `medaka interface <write|show|verify> …`. -}
export
runInterfaceCmd : List String -> <IO, FFI "c"> Unit
runInterfaceCmd [] =
  failWith
    "usage: medaka interface write|verify (<module.mdk>... | --stdlib), medaka interface show <file.mdki>"
runInterfaceCmd ("write" :: rest) = writeArgs rest
runInterfaceCmd ("show" :: rest) =
  oneModule (plainSpec "interface show") rest showCmd
runInterfaceCmd ("verify" :: rest) = verifyArgs rest
runInterfaceCmd (sub :: _) =
  failWith
    "medaka interface: unknown subcommand '\{sub}' (expected: write, show, verify)"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_state") ((mem "interfaceHighWater" false))))
(DUse false (UseGroup ("types" "tc_drive") ((mem "StepKeys" true))))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "hostTextAt" false) (mem "dirOf" false) (mem "baseName" false) (mem "joinPath" false))))
(DUse false (UseGroup ("args") ((mem "Args" false) (mem "ArgSpec" false) (mem "FlagSpec" false) (mem "spec" false) (mem "switch" false) (mem "valueList" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValues" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("list") ((mem "zip" false) (mem "unique" false) (mem "unsnoc" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeFile" false))))
(DUse false (UseGroup ("driver" "prelude_write") ((mem "elaborateCore" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "preludeInterfaceKey" false) (mem "faultComponent" false) (mem "FileVerdict" true) (mem "LoadedModule" true) (mem "Probe" true) (mem "moduleInterfacePath" false) (mem "stdlibRootOf" false) (mem "moduleIdUnder" false) (mem "withProbe" false) (mem "loadModuleClosure" false) (mem "moduleFileKeys" false) (mem "moduleFileVerdicts" false) (mem "driveJoin" false) (mem "stdlibModulePaths" false) (mem "highWaterOfSections" false) (mem "savedSyntaxFile" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "analyzeFrom" false) (mem "analyzeProjectKeyed" false) (mem "freshLoad" false) (mem "openQuery" false) (mem "diagIsError" false) (mem "chainKeyOf" false) (mem "desugaredModPairs" false) (mem "graphIdOf" false) (mem "GraphId" true) (mem "frontEnd" false) (mem "FrontDriveIn" true) (mem "FrontInput" true) (mem "FrontOutput" true) (mem "FrontPolicy" true) (mem "FrontProgram" true) (mem "ChainSteps" true) (mem "preludeDriveInputs" false) (mem "siblingPairsOf" false) (mem "rawPassRows" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliSrc" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "isPreludeFile" false) (mem "stdlibOwnership" false) (mem "projectTrust" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedNotesE" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "idAndDecls" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "failWith" false) (mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "renderAtom" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "KeyGate" false) (mem "noGate" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "ModuleInterface" true) (mem "ModuleTrees" true) (mem "ModuleKey" true) (mem "currentModuleInterfaces" false) (mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "ModuleSection" true) (mem "ModuleFileCodec" true) (mem "factsFileCodec" false) (mem "factsFileCodecReading" false) (mem "fullSectionReader" false) (mem "encodeModuleFileOf" false) (mem "carriedText" false) (mem "decodeModuleFileGatedWith" false) (mem "isModuleFile" false) (mem "readModuleFileKeyWith" false))))
(DUse false (UseGroup ("types" "module_tree_sexp") ((mem "treeFileCodec" false) (mem "treeFileTag" false) (mem "treePayloadOf" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "PreludeInterfaceFile" true) (mem "InterfaceSection" true) (mem "encodeInterface" false) (mem "readInterface" false) (mem "readInterfaceGated" false) (mem "renderFault" false) (mem "mergeSections" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" true) (mem "encodeElabFile" false) (mem "readElabFile" false) (mem "readElabFileGated" false) (mem "elabKeyOf" false) (mem "framedDigestOf" false) (mem "renderElabFault" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "PreludeDecls" true) (mem "preludeDeclsOf" false) (mem "encodeDeclsFile" false) (mem "readDeclsFile" false) (mem "declsKeyOf" false) (mem "readDeclsFramedGated" false) (mem "acceptedDeclsBody" false) (mem "renderDeclsFault" false) (mem "moduleDeclsTag" false) (mem "moduleDeclsKey" false) (mem "readModuleDecls" false) (mem "renderModuleDeclsFault" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "PreludeInterface" true) (mem "InterfaceKey" true) (mem "keysMatch" false) (mem "currentPreludeInterface" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ppPubScheme" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "lookupProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesChainReport" false))))
(DTypeSig true "interfaceHelpText" (TyCon "String"))
(DFunDef false "interfaceHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka interface — Write, show and verify the interface file of the prelude and of every other stdlib module\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka interface write  (<module.mdk>... | --stdlib) [--target <profile>]...\n")) (ELit (LString "  medaka interface show   <file.mdki|file.mdke|file.mdkd>\n")) (ELit (LString "  medaka interface verify (<module.mdk>... | --stdlib)\n")) (ELit (LString "\n")) (ELit (LString "  --stdlib  names, in place of modules, every stdlib module below the stdlib\n")) (ELit (LString "          directory this binary resolves (MEDAKA_ROOT, else the binary's own\n")) (ELit (LString "          directory): core, runtime and every other module that is not a test.\n")) (ELit (LString "\n")) (ELit (LString "  write   type-checks each module under each --target profile and writes\n")) (ELit (LString "          <module>.mdki beside it.  Without --target the profiles are the full\n")) (ELit (LString "          IO join and wasmgc/browser-worker.\n")) (ELit (LString "          The prelude's core.mdk is checked with runtime.mdk beside it; it\n")) (ELit (LString "          also gets <module>.mdke, the module elaborated once with no user\n")) (ELit (LString "          module, and <module>.mdkd, the desugared declarations of\n")) (ELit (LString "          runtime.mdk and the module.  A core with a type error leaves no\n")) (ELit (LString "          file.\n")) (ELit (LString "          Any other module is checked with the others of the same command, one\n")) (ELit (LString "          drive per profile, below the stdlib directory that holds runtime.mdk\n")) (ELit (LString "          and core.mdk.  Its file holds one section per distinct interface,\n")) (ELit (LString "          each listing the joins it is valid under, and is keyed by the\n")) (ELit (LString "          module's import closure. Its .mdke companion holds the marked trees\n")) (ELit (LString "          and their evidence. Its .mdkd holds the located parser output.\n")) (ELit (LString "          A module that does not check under a\n")) (ELit (LString "          profile leaves no section for it; a module that checks under none,\n")) (ELit (LString "          or whose import does not, leaves no file, its diagnostics are\n")) (ELit (LString "          printed and the command exits 1; the other modules named are\n")) (ELit (LString "          still written.  A module that does not load (an import that\n")) (ELit (LString "          names no module) fails the whole command: nothing is written.\n")) (ELit (LString "  show    prints the header and every published row of a prelude .mdki, the\n")) (ELit (LString "          header and counts of a module's .mdki, or of a .mdke or .mdkd.\n")) (ELit (LString "  verify  prints `fresh`, `stale: <component>` or `missing`; exit 0 only on\n")) (ELit (LString "          `fresh`.  The prelude needs all three files fresh; any other module\n")) (ELit (LString "          needs its interface, trees and syntax. The verdict names what differs (module,\n")) (ELit (LString "          source, imports, prelude, compiler or format).  With several\n")) (ELit (LString "          modules each line is `<module.mdk>: <verdict>`.\n")) (ELit (LString "\n")) (ELit (LString "  -h, --help  prints this help.\n")))))
(DTypeSig false "writeSpec" (TyCon "ArgSpec"))
(DFunDef false "writeSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "interface write"))) (EListLit (EVar "helpSwitch") (EVar "stdlibSwitch") (EApp (EApp (EApp (EVar "valueList") (EListLit (ELit (LString "--target")))) (ELit (LString "PROFILE"))) (ELit (LString "a target profile whose IO join gets a section (repeatable)")))))))
(DTypeSig false "plainSpec" (TyFun (TyCon "String") (TyCon "ArgSpec")))
(DFunDef false "plainSpec" ((PVar "verb")) (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (EVar "verb")) (EListLit (EVar "helpSwitch")))))
(DTypeSig false "verifySpec" (TyCon "ArgSpec"))
(DFunDef false "verifySpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "interface verify"))) (EListLit (EVar "helpSwitch") (EVar "stdlibSwitch")))))
(DTypeSig false "stdlibSwitch" (TyCon "FlagSpec"))
(DFunDef false "stdlibSwitch" () (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stdlib")))) (ELit (LString "every stdlib module below the stdlib directory in use"))))
(DTypeSig false "helpSwitch" (TyCon "FlagSpec"))
(DFunDef false "helpSwitch" () (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--help")) (ELit (LString "-h")))) (ELit (LString "print this help"))))
(DTypeSig false "inputsOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "inputsOf" ((PVar "modulePath") (PVar "runtimeSrc") (PVar "coreSrc")) (ERecordCreate "PreludeInputs" ((fa "pnStdlibDir" (EApp (EVar "dirOf") (EVar "modulePath"))) (fa "pnRuntimeSrc" (EVar "runtimeSrc")) (fa "pnCoreSrc" (EVar "coreSrc")) (fa "pnCompiler" (EApp (EVar "buildFingerprint") (ELit LUnit))))))
(DTypeSig false "interfacePath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "interfacePath" ((PVar "modulePath")) (EBinOp "++" (EVar "modulePath") (ELit (LString "i"))))
(DTypeSig false "elabPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "elabPath" ((PVar "modulePath")) (EBinOp "++" (EVar "modulePath") (ELit (LString "e"))))
(DTypeSig false "declsPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "declsPath" ((PVar "modulePath")) (EBinOp "++" (EVar "modulePath") (ELit (LString "d"))))
(DTypeSig false "runtimePathOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "runtimePathOf" ((PVar "modulePath")) (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "modulePath"))) (ELit (LString "runtime.mdk"))))
(DTypeSig false "defaultTargets" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "defaultTargets" () (EListLit (ELit (LString "")) (ELit (LString "wasmgc/browser-worker"))))
(DTypeSig false "profileOfTarget" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "TargetProfile")))))
(DFunDef false "profileOfTarget" ((PLit (LString ""))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "profileOfTarget" ((PVar "name")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EVar "lookupProfile") (EVar "name"))))
(DTypeSig false "withProfile" (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))
(DFunDef false "withProfile" ((PVar "profile") (PVar "body")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "selectedProfile"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "profile"))) (DoLet false false (PVar "result") (EApp (EVar "body") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "saved"))) (DoExpr (EVar "result"))))
(DTypeSig false "targetsOrDefault" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "targetsOrDefault" ((PVar "targets")) (EIf (EApp (EVar "isEmpty") (EVar "targets")) (EVar "defaultTargets") (EVar "targets")))
(DTypeSig false "driveUnder" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "PreludeInterface")))))))))
(DFunDef false "driveUnder" ((PVar "inputs") (PVar "modulePath") (PVar "profile")) (EBlock (DoLet false false (PVar "coreSrc") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (DoLet false false (PTuple (PVar "errors") (PVar "trivial")) (EApp (EApp (EVar "withProfile") (EVar "profile")) (ELam (PWild) (EApp (EVar "driveCore") (EVar "inputs"))))) (DoExpr (EMatch (ETuple (EVar "errors") (EApp (EVar "length") (EVar "trivial"))) (arm (PTuple (PList) PWild) () (EMatch (EApp (EVar "currentPreludeInterface") (ELit LUnit)) (arm (PList) () (EApp (EVar "Err") (ELit (LString "medaka interface write: the check left no prelude interface")))) (arm (PVar "sections") () (EApp (EVar "Ok") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "j")) (ETuple (EVar "j") (EApp (EVar "snd") (EVar "s"))))) (EApp (EVar "fst") (EVar "s"))))) (EVar "sections")))))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliSrc") (EVar "coreSrc")) (EVar "modulePath"))) (EVar "errors")))))))))
(DTypeSig false "driveCore" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "driveCore" ((PVar "inputs")) (EBlock (DoLet false false (PVar "exports") (EApp (EVar "stdlibExportsReader") (EListLit (EFieldAccess (EVar "inputs") "pnStdlibDir")))) (DoLet false false (PVar "runtimeSrc") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (DoLet false false (PVar "coreSrc") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (DoLet false false (PVar "errors") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeFrom") (EVar "exports")) (EVar "preludeModuleId")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EVar "parseLocated") (EVar "coreSrc"))))) (DoLet false false (PVar "trivial") (EMatch (EVar "errors") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "analyzeFrom") (EVar "exports")) (ELit (LString ""))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EVar "parseLocated") (ELit (LString "x = 1\n"))))) (arm PWild () (EListLit)))) (DoExpr (ETuple (EVar "errors") (EVar "trivial")))))
(DTypeSig false "buildInterfaceFileFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInterfaceFile"))))))))
(DFunDef false "buildInterfaceFileFrom" ((PVar "modulePath") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "targets")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "profileOfTarget")) (EApp (EVar "targetsOrDefault") (EVar "targets")))) (ELam ((PVar "profiles")) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "inputsOf") (EVar "modulePath")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EApp (EApp (EVar "driveUnder") (EVar "inputs")) (EVar "modulePath"))) (EVar "profiles"))) (ELam ((PVar "drives")) (EApp (EVar "Ok") (ERecordCreate "PreludeInterfaceFile" ((fa "ifKey" (EApp (EApp (EVar "preludeInterfaceKey") (EApp (EVar "baseName") (EVar "modulePath"))) (EVar "inputs"))) (fa "ifSections" (EApp (EVar "mergeSections") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EVar "d"))) (EVar "drives")))))))))))))
(DTypeSig false "declsOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PreludeElab") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeDecls"))))))
(DFunDef false "declsOf" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "elab")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "preludeDeclsOf") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (EApp (EVar "desugaredPrelude") (EVar "coreSrc")))) (ELam ((PVar "pd")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBase") (EFieldAccess (EVar "elab") "peBinderBase")) (EApp (EVar "Ok") (EVar "pd")) (EApp (EVar "Err") (ELit (LString "medaka interface write: the desugared core and its elaboration disagree on the first binder ordinal")))))))
(DTypeSig false "buildBoth" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreludeInterfaceFile") (TyCon "PreludeElab") (TyCon "PreludeDecls")))))))
(DFunDef false "buildBoth" ((PVar "modulePath") (PVar "targets")) (EMatch (ETuple (EApp (EVar "readPreludeFile") (EApp (EVar "runtimePathOf") (EVar "modulePath"))) (EApp (EVar "readPreludeFile") (EVar "modulePath"))) (arm (PTuple (PCon "Ok" (PVar "runtimeSrc")) (PCon "Ok" (PVar "coreSrc"))) () (EBlock (DoLet false false (PVar "elab") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "elaborateCore") (EVar "runtimeSrc")) (EVar "coreSrc")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "buildInterfaceFileFrom") (EVar "modulePath")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "targets"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EVar "elab")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "declsOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "e"))) (ELam ((PVar "pd")) (EApp (EVar "Ok") (ETuple (EVar "file") (EVar "e") (EVar "pd")))))))))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "Err") (EVar "e"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig false "cannotReadInterface" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "cannotReadInterface" ((PVar "path") (PVar "e")) (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: cannot read `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "")))))
(DTypeSig false "unstampedRefusal" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unstampedRefusal" ((PLit (LString ""))) (EApp (EVar "Some") (ELit (LString "medaka interface write: this binary carries no build fingerprint (an unstamped build), so a file it wrote could not be told from another unstamped compiler's; build with `make medaka`"))))
(DFunDef false "unstampedRefusal" (PWild) (EVar "None"))
(DTypeSig false "writeCmd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeCmd" ((PVar "modulePath") (PVar "targets")) (EMatch (EApp (EVar "unstampedRefusal") (EApp (EVar "buildFingerprint") (ELit LUnit))) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "failWith") (EVar "refusal"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "buildBoth") (EVar "modulePath")) (EVar "targets")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EVar "e"))) (arm (PCon "Ok" (PTuple (PVar "file") (PVar "elab") (PVar "decls"))) () (EMatch (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EApp (EVar "declsPath") (EVar "modulePath")) (EApp (EApp (EVar "encodeDeclsFile") (EApp (EVar "declsKeyOf") (EFieldAccess (EVar "file") "ifKey"))) (EVar "decls"))) (ETuple (EApp (EVar "elabPath") (EVar "modulePath")) (EApp (EApp (EVar "encodeElabFile") (EApp (EVar "elabKeyOf") (EFieldAccess (EVar "file") "ifKey"))) (EVar "elab"))) (ETuple (EApp (EVar "interfacePath") (EVar "modulePath")) (EApp (EVar "encodeInterface") (EVar "file"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EApp (EVar "interfacePath") (EVar "modulePath")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EApp (EVar "elabPath") (EVar "modulePath")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EApp (EVar "declsPath") (EVar "modulePath")))) (ELit (LString "")))))))))))))
(DTypeSig false "isCore" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isCore" ((PVar "path")) (EApp (EApp (EVar "any") (ELam ((PVar "root")) (EApp (EApp (EVar "isPreludeFile") (EVar "root")) (EVar "path")))) (EApp (EVar "stdlibRootOf") (EVar "path"))))
(DTypeSig false "rootOfAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "rootOfAll" ((PVar "paths")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "rootOfOne")) (EVar "paths"))) (ELam ((PVar "roots")) (EMatch (EVar "roots") (arm (PList) () (EApp (EVar "Err") (ELit (LString "no module was named")))) (arm (PCons (PVar "r") (PVar "rest")) () (EIf (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "r")))) (EVar "rest")) (EApp (EVar "Ok") (EVar "r")) (EApp (EVar "Err") (ELit (LString "the modules lie below different stdlib directories (each stdlib directory holds runtime.mdk and core.mdk)")))))))))
(DTypeSig false "rootOfOne" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "rootOfOne" ((PVar "path")) (EMatch (EApp (EVar "stdlibRootOf") (EVar "path")) (arm (PCon "Some" (PVar "root")) () (EApp (EVar "Ok") (EVar "root"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` lies below no stdlib directory (one holding runtime.mdk and core.mdk)")))))))
(DTypeSig false "idOfOne" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "idOfOne" ((PVar "root") (PVar "path")) (EMatch (EApp (EApp (EVar "moduleIdUnder") (EVar "root")) (EVar "path")) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "Ok") (EVar "mid"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` is not below `"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "`")))))))
(DData Private "ProfileRun" () ((variant "ProfileRun" (ConNamed (field "prJoins" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom")))) (field "prInterfaces" (TyApp (TyCon "List") (TyCon "ModuleInterface"))) (field "prWritten" (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "WrittenSection"))))) (field "prErrors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "prCarried" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "prHigh" (TyCon "Int"))))) ())
(DTypeSig false "driveModules" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Probe") (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyEffect ("IO") None (TyCon "ProfileRun"))))))
(DFunDef false "driveModules" ((PVar "inputs") (PVar "probe") (PVar "profile")) (EApp (EApp (EVar "withProfile") (EVar "profile")) (ELam (PWild) (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EListLit))) (DoLet false false (PVar "buckets") (EApp (EApp (EVar "probeDiagnostics") (EVar "inputs")) (EVar "probe"))) (DoExpr (ERecordCreate "ProfileRun" ((fa "prJoins" (EListLit (EApp (EVar "driveJoin") (ELit LUnit)))) (fa "prInterfaces" (EApp (EVar "currentModuleInterfaces") (ELit LUnit))) (fa "prWritten" (EVar "None")) (fa "prErrors" (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "snd") (EVar "b")))))) (EApp (EApp (EVar "map") (EVar "errorsOf")) (EVar "buckets")))) (fa "prCarried" (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "/=" (EApp (EVar "snd") (EVar "b")) (ELit (LString ""))))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "carriedText") (EApp (EVar "rawPassRows") (EApp (EVar "snd") (EVar "b"))))))) (EVar "buckets")))) (fa "prHigh" (EApp (EVar "interfaceHighWater") (ELit LUnit))))))))))
(DTypeSig false "probeDiagnostics" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Probe") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "probeDiagnostics" ((PVar "inputs") (PVar "probe")) (EBlock (DoLet false false (PVar "exports") (EApp (EVar "stdlibExportsReader") (EFieldAccess (EVar "probe") "pbRoots"))) (DoLet false false (PVar "entry") (EFieldAccess (EVar "probe") "pbEntry")) (DoLet false false (PVar "roots") (EFieldAccess (EVar "probe") "pbRoots")) (DoLet false false (PVar "rt") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (DoLet false false (PVar "core") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedNotesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EApp (EVar "snd") (EApp (EApp (EVar "analyzeProjectKeyed") (EVar "exports")) (EApp (EVar "openQuery") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (EVar "rt")) (EVar "core")))))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "pairs"))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "chainKeyOf") (EVar "entry")) (EVar "roots"))) (DoLet false false (PVar "record") (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EFieldAccess (EVar "d") "fdInputs")) (EVar "False")) (EVar "chain")) (EApp (EVar "Recording") (EFieldAccess (EApp (EVar "graphIdOf") (EFieldAccess (EVar "d") "fdMods")) "giSteps"))) (EFieldAccess (EVar "d") "fdResolved")))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "entry")) (EVar "roots")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "pairs"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "frontEnd") (EVar "exports")) (EVar "record")) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "preludeDriveInputs") (EUnOp "!" (EVar "selectedProfile"))) (EVar "rt")) (EVar "core")) (EVar "flat")) (EVar "owned")) (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods")))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rt")) (fa "fiCoreSrc" (EVar "core")) (fa "fiPolicy" (EApp (EApp (EVar "DriveUnblocked") (EVar "chain")) (EVar "RecordSteps"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (EFieldAccess (EVar "result") "foDiags"))))))))
(DTypeSig false "errorsOf" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "errorsOf" ((PTuple (PVar "path") (PVar "diags"))) (ETuple (EVar "path") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig false "taintedIds" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyCon "ProfileRun") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "taintedIds" ((PVar "mods") (PVar "run")) (EBlock (DoLet false false (PVar "broken") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "run") "prErrors"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmPath")) (EVar "broken")) (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "acc")))) (EFieldAccess (EVar "m") "lmImports"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmId")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods")))))
(DTypeSig false "cleanSections" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyApp (TyCon "List") (TyCon "WrittenSection"))))))
(DFunDef false "cleanSections" ((PVar "mods") (PVar "runs") (PVar "m")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "run")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EApp (EApp (EVar "taintedIds") (EVar "mods")) (EVar "run"))) (EListLit) (EApp (EApp (EVar "sectionsOf") (EVar "run")) (EFieldAccess (EVar "m") "lmId"))))) (EVar "runs")))
(DTypeSig false "sectionsOf" (TyFun (TyCon "ProfileRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "WrittenSection")))))
(DFunDef false "sectionsOf" ((PVar "run") (PVar "mid")) (EMatch (EFieldAccess (EVar "run") "prWritten") (arm (PCon "Some" (PVar "written")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "written")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "mi")) (EApp (EVar "writtenSection") (ETuple (EFieldAccess (EVar "run") "prJoins") (EVar "mi"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "mi")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mid")))) (EFieldAccess (EVar "run") "prInterfaces"))))))
(DTypeSig false "cleanCarried" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyCon "String")))))
(DFunDef false "cleanCarried" ((PVar "mods") (PVar "runs") (PVar "m")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "run")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EApp (EApp (EVar "taintedIds") (EVar "mods")) (EVar "run")))))) (EVar "runs")) (arm (PCon "Some" (PVar "run")) () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "run") "prCarried")))) (arm (PCon "None") () (ELit (LString "")))))
(DData Private "WrittenSection" () ((variant "WrittenSection" (ConNamed (field "wsJoins" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom")))) (field "wsFacts" (TyCon "String")) (field "wsTrees" (TyApp (TyCon "Option") (TyCon "String"))) (field "wsHigh" (TyCon "Int"))))) ())
(DTypeSig false "writtenSection" (TyFun (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "ModuleInterface")) (TyCon "WrittenSection")))
(DFunDef false "writtenSection" ((PTuple (PVar "joins") (PVar "mi"))) (ERecordCreate "WrittenSection" ((fa "wsJoins" (EVar "joins")) (fa "wsFacts" (EApp (EFieldAccess (EVar "factsFileCodec") "mfBody") (EVar "mi"))) (fa "wsTrees" (EApp (EVar "treePayloadOf") (EVar "mi"))) (fa "wsHigh" (EApp (EVar "highWaterOfSections") (EListLit (ERecordCreate "ModuleSection" ((fa "msJoins" (EVar "joins")) (fa "msInterface" (EVar "mi"))))))))))
(DTypeSig false "sameFacts" (TyFun (TyCon "WrittenSection") (TyFun (TyCon "WrittenSection") (TyCon "Bool"))))
(DFunDef false "sameFacts" ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "wsFacts") (EFieldAccess (EVar "b") "wsFacts")))
(DTypeSig false "sameFactsAndTrees" (TyFun (TyCon "WrittenSection") (TyFun (TyCon "WrittenSection") (TyCon "Bool"))))
(DFunDef false "sameFactsAndTrees" ((PVar "a") (PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "sameFacts") (EVar "a")) (EVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "wsTrees") (EFieldAccess (EVar "b") "wsTrees"))))
(DTypeSig false "mergedSections" (TyFun (TyFun (TyCon "WrittenSection") (TyFun (TyCon "WrittenSection") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "WrittenSection")) (TyApp (TyCon "List") (TyCon "WrittenSection")))))
(DFunDef false "mergedSections" ((PVar "same") (PVar "sections")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EVar "placeSection") (EVar "same")) (EVar "s")) (EVar "acc")))) (EListLit)) (EVar "sections")))
(DTypeSig false "placeSection" (TyFun (TyFun (TyCon "WrittenSection") (TyFun (TyCon "WrittenSection") (TyCon "Bool"))) (TyFun (TyCon "WrittenSection") (TyFun (TyApp (TyCon "List") (TyCon "WrittenSection")) (TyApp (TyCon "List") (TyCon "WrittenSection"))))))
(DFunDef false "placeSection" ((PVar "same") (PVar "section") (PVar "acc")) (EIf (EApp (EApp (EVar "any") (EApp (EVar "same") (EVar "section"))) (EVar "acc")) (EApp (EApp (EVar "map") (ELam ((PVar "kept")) (EIf (EApp (EApp (EVar "same") (EVar "section")) (EVar "kept")) (ERecordUpdate (EVar "kept") ((fa "wsJoins" (EBinOp "++" (EFieldAccess (EVar "kept") "wsJoins") (EFieldAccess (EVar "section") "wsJoins"))))) (EVar "kept")))) (EVar "acc")) (EBinOp "++" (EVar "acc") (EListLit (EVar "section")))))
(DTypeSig false "failureLines" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "failureLines" ((PVar "mods") (PVar "runs") (PVar "m")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (ELam ((PVar "run")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliSrc") (EFieldAccess (EVar "m") "lmSource")) (EFieldAccess (EVar "m") "lmPath"))) (EApp (EVar "snd") (EVar "b"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EFieldAccess (EVar "m") "lmPath")))) (EFieldAccess (EVar "run") "prErrors"))))) (EVar "runs")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "own")) (EListLit (EApp (EApp (EApp (EVar "notWrittenLine") (EVar "mods")) (EVar "runs")) (EVar "m"))) (EVar "own")))))
(DTypeSig false "notWrittenLine" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyCon "String")))))
(DFunDef false "notWrittenLine" ((PVar "mods") (PVar "runs") (PVar "m")) (EBlock (DoLet false false (PVar "taints") (EApp (EApp (EVar "map") (EApp (EVar "taintedIds") (EVar "mods"))) (EVar "runs"))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "i")) (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "t")))) (EVar "taints")))) (EFieldAccess (EVar "m") "lmImports")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "lmPath"))) (ELit (LString "` was not written: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "lmId"))) (ELit (LString "` imports `"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "`, which does not check")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "lmPath"))) (ELit (LString "` was not written: the check left no interface for it"))))))))
(DTypeSig false "writtenModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Bool")))))))
(DFunDef false "writtenModules" ((PVar "paths") (PVar "targets")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "buildRuns") (EVar "paths")) (EVar "targets"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "inputs") (PVar "mods") (PVar "runs") (PVar "asked")) () (ELet false (PVar "ids") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "mods")) (ELet false (PVar "keys") (EApp (EApp (EVar "zip") (EVar "ids")) (EApp (EApp (EVar "moduleFileKeys") (EVar "inputs")) (EVar "mods"))) (ELet false (PVar "byId") (EApp (EApp (EVar "zip") (EVar "ids")) (EVar "mods")) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "byId")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EApp (EApp (EVar "writeModule") (EVar "keys")) (EVar "mods")) (EVar "runs")) (EVar "m"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "unique") (EVar "asked"))))))))))))
(DTypeSig false "writeModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))
(DFunDef false "writeModules" ((PVar "paths") (PVar "targets")) (EMatch (EApp (EVar "unstampedRefusal") (EApp (EVar "buildFingerprint") (ELit LUnit))) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "failWith") (EVar "refusal"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "writtenModules") (EVar "paths")) (EVar "targets")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "done")) () (EIf (EApp (EApp (EVar "all") (ELam ((PVar "ok")) (EVar "ok"))) (EVar "done")) (ELit LUnit) (EApp (EVar "stageExit") (ELit (LInt 1)))))))))
(DTypeSig false "buildRuns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreludeInputs") (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "buildRuns" ((PVar "paths") (PVar "targets")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "rootOfAll") (EVar "paths"))) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EApp (EVar "idOfOne") (EVar "root"))) (EVar "paths"))) (ELam ((PVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeFile") (EApp (EVar "runtimePathOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk")))))) (ELam ((PVar "runtimeSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk"))))) (ELam ((PVar "coreSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "profileOfTarget")) (EApp (EVar "targetsOrDefault") (EVar "targets")))) (ELam ((PVar "profiles")) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "inputsOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk")))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot load ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "paths")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "loadModuleClosure") (EVar "root")) (EVar "ids")))) (ELam ((PVar "mods")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "withProbe") (EVar "root")) (EVar "ids")) (ELam ((PVar "probe")) (EApp (EApp (EApp (EApp (EVar "drivesOf") (EVar "inputs")) (EVar "probe")) (EVar "ids")) (EVar "profiles"))))) (ELam ((PVar "initial")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PTuple (PVar "profile") (PVar "run"))) (EApp (EApp (EApp (EApp (EApp (EVar "completeUnblocked") (EVar "inputs")) (EVar "root")) (EVar "mods")) (EVar "profile")) (EVar "run")))) (EApp (EApp (EVar "zip") (EVar "profiles")) (EVar "initial")))) (ELam ((PVar "runs")) (EApp (EVar "Ok") (ETuple (EVar "inputs") (EVar "mods") (EVar "runs") (EVar "ids")))))))))))))))))))))
(DExtern false "medakaUnitTry" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitTried" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig false "drivesOf" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Probe") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "TargetProfile"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyCon "List") (TyCon "ProfileRun"))))))))
(DFunDef false "drivesOf" ((PVar "inputs") (PVar "probe") (PVar "ids") (PVar "profiles")) (EMatch (EApp (EVar "unsnoc") (EVar "profiles")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "apart") (PVar "last"))) () (EBlock (DoLet false true (PVar "start") (ELam ((PTuple (PVar "n") (PVar "profile"))) (ETuple (EVar "profile") (EApp (EApp (EApp (EApp (EApp (EVar "startDrive") (EVar "inputs")) (EVar "probe")) (EVar "ids")) (EApp (EApp (EVar "leftPath") (EVar "probe")) (EVar "n"))) (EVar "profile"))))) (DoLet false true (PVar "end") (ELam ((PTuple (PVar "profile") (PVar "child"))) (ETuple (EVar "profile") (EApp (EApp (EVar "endDrive") (EVar "profile")) (EVar "child"))))) (DoLet false true (PVar "orHere") (ELam ((PTuple (PVar "profile") (PVar "run"))) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "profile")))) (EVar "run")))) (DoLet false false (PVar "numbered") (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 1)) (EApp (EVar "length") (EVar "apart")) true)) (EVar "apart"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_INTERFACE_JOBS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBlock (DoLet false false (PVar "ended") (EApp (EApp (EVar "map") (ELam ((PVar "one")) (EApp (EVar "end") (EApp (EVar "start") (EVar "one"))))) (EVar "numbered"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "last"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "orHere")) (EVar "ended")) (EListLit (EVar "own"))))) (EBlock (DoLet false false (PVar "started") (EApp (EApp (EVar "map") (EVar "start")) (EVar "numbered"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "last"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "end") (EVar "orHere"))) (EVar "started")) (EListLit (EVar "own")))))))))))
(DTypeSig false "leftPath" (TyFun (TyCon "Probe") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "leftPath" ((PVar "probe") (PVar "n")) (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EFieldAccess (EVar "probe") "pbEntry"))) (EBinOp "++" (EBinOp "++" (ELit (LString "drive")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))
(DTypeSig false "startDrive" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Probe") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))))))
(DFunDef false "startDrive" ((PVar "inputs") (PVar "probe") (PVar "ids") (PVar "path") (PVar "profile")) (EBlock (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitTry") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "run") (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "profile"))) (DoLet false false (PVar "left") (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "run") "prErrors")) (EApp (EVar "isOk") (EApp (EApp (EVar "writeFile") (EVar "path")) (EApp (EApp (EVar "leftText") (EVar "ids")) (EVar "run")))))) (DoExpr (EApp (EVar "medakaUnitExit") (EIf (EVar "left") (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EVar "None"))) (EIf (EBinOp "<" (EVar "pid") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "pid") (EVar "path"))))))))
(DTypeSig false "endDrive" (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyCon "Option") (TyCon "ProfileRun"))))))
(DFunDef false "endDrive" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "endDrive" ((PVar "profile") (PCon "Some" (PTuple (PVar "pid") (PVar "path")))) (EBlock (DoLet false false (PVar "ended") (EApp (EVar "medakaUnitTried") (EVar "pid"))) (DoLet false false (PVar "text") (EApp (EVar "readFile") (EVar "path"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a process that left no file has none to remove"))) (EApp (EVar "removeFile") (EVar "path")))) (DoExpr (EMatch (EVar "text") (arm (PCon "Ok" (PVar "left")) ((GBool (EBinOp "==" (EVar "ended") (ELit (LInt 0))))) (EApp (EApp (EVar "leftRun") (EApp (EApp (EVar "withProfile") (EVar "profile")) (ELam (PWild) (EListLit (EApp (EVar "driveJoin") (ELit LUnit)))))) (EVar "left"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "leftText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProfileRun") (TyCon "String"))))
(DFunDef false "leftText" ((PVar "ids") (PVar "run")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "omFromNames") (EVar "ids")) (EVar "omEmpty"))) (DoLet false false (PVar "sections") (EApp (EApp (EVar "flatMap") (ELam ((PVar "mi")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "asked")) (EApp (EApp (EVar "leftSection") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EApp (EVar "writtenSection") (ETuple (EFieldAccess (EVar "run") "prJoins") (EVar "mi")))) (EListLit)))) (EFieldAccess (EVar "run") "prInterfaces"))) (DoLet false false (PVar "carried") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "path") (PVar "block"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "carried\t")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "S.byteLength") (EVar "block"))))) (ELit (LString "\n"))) (EVar "block")))) (EFieldAccess (EVar "run") "prCarried"))) (DoExpr (EApp (EVar "stringConcat") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk-drive-1\t")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "run") "prHigh")))) (ELit (LString "\n"))) (EBinOp "++" (EVar "sections") (EVar "carried")))))))
(DTypeSig false "leftSection" (TyFun (TyCon "String") (TyFun (TyCon "WrittenSection") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "leftSection" ((PVar "mid") (PVar "s")) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "wsTrees"))) (DoLet false false (PVar "treeBytes") (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "s") "wsTrees")) (EApp (EVar "S.byteLength") (EVar "trees")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "section\t")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "wsHigh")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "S.byteLength") (EFieldAccess (EVar "s") "wsFacts"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "treeBytes")))) (ELit (LString "\n"))) (EFieldAccess (EVar "s") "wsFacts") (EVar "trees")))))
(DTypeSig false "leftRun" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ProfileRun")))))
(DFunDef false "leftRun" ((PVar "joins") (PVar "text")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "S.byteLength") (EVar "text"))) (DoLet false true (PVar "lineFrom") (ELam ((PVar "from")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\n"))) (EVar "text")) (EVar "from"))) (DoExpr (EIf (EBinOp "<" (EVar "end") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "S.split") (ELit (LString "\t"))) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "from")) (EVar "end")) (EVar "text"))) (EBinOp "+" (EVar "end") (ELit (LInt 1)))))))))) (DoLet false true (PVar "bytesFrom") (ELam ((PVar "from")) (ELam ((PVar "bytes")) (EIf (EBinOp "||" (EBinOp "<" (EVar "bytes") (ELit (LInt 0))) (EBinOp ">" (EBinOp "+" (EVar "from") (EVar "bytes")) (EVar "size"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "from")) (EBinOp "+" (EVar "from") (EVar "bytes"))) (EVar "text"))))))) (DoLet false true (PVar "go") (ELam ((PVar "from")) (ELam ((PVar "run")) (EIf (EBinOp "==" (EVar "from") (EVar "size")) (EApp (EVar "Some") (EVar "run")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lineFrom") (EVar "from"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "fields") (PVar "start")) () (EMatch (EVar "fields") (arm (PList (PLit (LString "section")) (PVar "mid") (PVar "h") (PVar "f") (PVar "t")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stringToInt") (EVar "h"))) (ELam ((PVar "high")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stringToInt") (EVar "f"))) (ELam ((PVar "factBytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stringToInt") (EVar "t"))) (ELam ((PVar "treeBytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bytesFrom") (EVar "start")) (EVar "factBytes"))) (ELam ((PVar "facts")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bytesFrom") (EBinOp "+" (EVar "start") (EVar "factBytes"))) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EVar "treeBytes")))) (ELam ((PVar "trees")) (ELet false (PVar "section") (ERecordCreate "WrittenSection" ((fa "wsJoins" (EVar "joins")) (fa "wsFacts" (EVar "facts")) (fa "wsTrees" (EIf (EBinOp "<" (EVar "treeBytes") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "trees")))) (fa "wsHigh" (EVar "high")))) (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "start") (EVar "factBytes")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EVar "treeBytes")))) (ERecordUpdate (EVar "run") ((fa "prWritten" (EApp (EApp (EVar "map") (ELam ((PVar "written")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "written"))) (EListLit (EVar "section")))) (EVar "written")))) (EFieldAccess (EVar "run") "prWritten")))))))))))))))))) (arm (PList (PLit (LString "carried")) (PVar "path") (PVar "b")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stringToInt") (EVar "b"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bytesFrom") (EVar "start")) (EVar "bytes"))) (ELam ((PVar "block")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "start") (EVar "bytes"))) (ERecordUpdate (EVar "run") ((fa "prCarried" (EBinOp "++" (EFieldAccess (EVar "run") "prCarried") (EListLit (ETuple (EVar "path") (EVar "block"))))))))))))) (arm PWild () (EVar "None"))))))))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lineFrom") (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "head") (PVar "start")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "head") (arm (PList (PLit (LString "mdk-drive-1")) (PVar "h")) () (EApp (EVar "stringToInt") (EVar "h"))) (arm PWild () (EVar "None")))) (ELam ((PVar "high")) (EApp (EApp (EVar "go") (EVar "start")) (ERecordCreate "ProfileRun" ((fa "prJoins" (EVar "joins")) (fa "prInterfaces" (EListLit)) (fa "prWritten" (EApp (EVar "Some") (EVar "omEmpty"))) (fa "prErrors" (EListLit)) (fa "prCarried" (EListLit)) (fa "prHigh" (EVar "high"))))))))))))))
(DTypeSig false "completeUnblocked" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyFun (TyCon "ProfileRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProfileRun")))))))))
(DFunDef false "completeUnblocked" ((PVar "inputs") (PVar "root") (PVar "mods") (PVar "profile") (PVar "run")) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "run") "prErrors")) (EApp (EVar "Ok") (EVar "run")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "blocked") (EApp (EApp (EVar "taintedIds") (EVar "mods")) (EVar "run"))) (DoLet false false (PVar "trees") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "mi")) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule"))) (EApp (EApp (EVar "filter") (ELam ((PVar "mi")) (EApp (EVar "isSome") (EFieldAccess (EVar "mi") "miTrees")))) (EFieldAccess (EVar "run") "prInterfaces")))) (EVar "omEmpty"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "blocked")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "trees")))))) (EVar "mods"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "missing")) (EApp (EVar "Ok") (EVar "run")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "withProbe") (EVar "root")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "missing"))) (ELam ((PVar "probe")) (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "profile"))))) (ELam ((PVar "recovered")) (ELet false (PVar "replaced") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "missing"))) (EVar "omEmpty")) (EApp (EVar "Ok") (ERecordUpdate (EVar "run") ((fa "prInterfaces" (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "mi")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "replaced")))) (EFieldAccess (EVar "recovered") "prInterfaces")) (EApp (EApp (EVar "filter") (ELam ((PVar "mi")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "replaced"))))) (EFieldAccess (EVar "run") "prInterfaces")))) (fa "prErrors" (EBinOp "++" (EFieldAccess (EVar "run") "prErrors") (EFieldAccess (EVar "recovered") "prErrors"))) (fa "prCarried" (EBinOp "++" (EFieldAccess (EVar "recovered") "prCarried") (EFieldAccess (EVar "run") "prCarried"))) (fa "prHigh" (EApp (EApp (EVar "max") (EFieldAccess (EVar "run") "prHigh")) (EFieldAccess (EVar "recovered") "prHigh")))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "writeModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKey"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "writeModule" ((PVar "keys") (PVar "mods") (PVar "runs") (PVar "m")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "m") "lmId")) (EVar "keys")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "reportFailure") (EVar "mods")) (EVar "runs")) (EVar "m"))) (arm (PCon "Some" (PVar "key")) () (EBlock (DoLet false false (PVar "clean") (EApp (EApp (EApp (EVar "cleanSections") (EVar "mods")) (EVar "runs")) (EVar "m"))) (DoLet false false (PVar "sections") (EApp (EApp (EVar "mergedSections") (EVar "sameFacts")) (EVar "clean"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "sections")) (EApp (EApp (EApp (EVar "reportFailure") (EVar "mods")) (EVar "runs")) (EVar "m")) (EBlock (DoLet false false (PVar "target") (EApp (EVar "moduleInterfacePath") (EFieldAccess (EVar "m") "lmPath"))) (DoLet false false (PVar "facts") (ETuple (EVar "target") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileOf") (EVar "factsFileCodec")) (EVar "key")) (EApp (EApp (EApp (EVar "fold") (EVar "max")) (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "wsHigh"))) (EVar "sections")))) (EApp (EApp (EApp (EVar "cleanCarried") (EVar "mods")) (EVar "runs")) (EVar "m"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "wsJoins") (EFieldAccess (EVar "s") "wsFacts")))) (EVar "sections"))))) (DoLet false false (PVar "trees") (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "payload")) (ETuple (EFieldAccess (EVar "s") "wsJoins") (EVar "payload")))) (EFieldAccess (EVar "s") "wsTrees")))) (EApp (EApp (EVar "mergedSections") (EVar "sameFactsAndTrees")) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "isSome") (EFieldAccess (EVar "s") "wsTrees")))) (EVar "clean"))))) (DoLet false false (PVar "syntax") (ETuple (EApp (EVar "declsPath") (EFieldAccess (EVar "m") "lmPath")) (EApp (EApp (EVar "savedSyntaxFile") (EApp (EApp (EApp (EVar "moduleDeclsKey") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "key") "fkSource")) (EFieldAccess (EVar "key") "fkCompiler"))) (EApp (EVar "parseLocated") (EFieldAccess (EVar "m") "lmSource"))))) (DoLet false false (PVar "files") (EIf (EApp (EVar "isEmpty") (EVar "trees")) (EListLit (EVar "facts") (EVar "syntax")) (EListLit (EVar "facts") (ETuple (EApp (EVar "elabPath") (EFieldAccess (EVar "m") "lmPath")) (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileOf") (EApp (EVar "treeFileCodec") (EApp (EVar "snd") (EVar "facts")))) (EVar "key")) (EApp (EApp (EApp (EVar "fold") (EVar "max")) (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prHigh"))) (EVar "runs")))) (ELit (LString ""))) (EVar "trees"))) (EVar "syntax")))) (DoExpr (EMatch (EApp (EVar "writeAllAtomically") (EVar "files")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "f")))) (ELit (LString "")))))) (EVar "files"))) (DoExpr (EVar "True")))))))))))))
(DTypeSig false "reportFailure" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "reportFailure" ((PVar "mods") (PVar "runs") (PVar "m")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EApp (EApp (EApp (EVar "failureLines") (EVar "mods")) (EVar "runs")) (EVar "m")))) (DoExpr (EVar "False"))))
(DTypeSig false "joinView" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "joinView" ((PVar "j")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "renderAtom")) (EVar "j"))))
(DTypeSig false "sectionLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "InterfaceSection") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sectionLines" ((PVar "n") (PVar "total") (PVar "s")) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "section ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString "")))) (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EBinOp "++" (EBinOp "++" (ELit (LString "  join ")) (EApp (EVar "$core.display") (EApp (EVar "joinView") (EVar "j")))) (ELit (LString ""))))) (EFieldAccess (EVar "s") "isJoins"))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  row ")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "row")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EApp (EVar "snd") (EVar "row"))))) (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "s") "isInterface") "piCore"))))
(DTypeSig false "showHeaderLines" (TyFun (TyCon "InterfaceKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "showHeaderLines" ((PVar "key") (PVar "middle") (PVar "digest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "format ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "ikFormat"))) (ELit (LString "")))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "source ")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "s")))) (ELit (LString " sha256 "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "s")))) (ELit (LString ""))))) (EFieldAccess (EVar "key") "ikSources"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "compiler ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "ikCompiler"))) (ELit (LString ""))))) (EVar "middle")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "digest ")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))))
(DTypeSig false "showLines" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInterfaceFile") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "showLines" ((PVar "digest") (PVar "f")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "length") (EFieldAccess (EVar "f") "ifSections"))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "showHeaderLines") (EFieldAccess (EVar "f") "ifKey")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "sections ")) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString ""))))) (EVar "digest")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "sectionLines") (EApp (EVar "fst") (EVar "p"))) (EVar "total")) (EApp (EVar "snd") (EVar "p"))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 1)) (EVar "total") true)) (EFieldAccess (EVar "f") "ifSections")))))))
(DTypeSig false "showCmd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "showCmd" ((PVar "path")) (EIf (EApp (EApp (EVar "S.endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` is a source file; show takes the `.mdki`, `.mdke` or `.mdkd` that `medaka interface write` wrote beside it (`"))) (EApp (EVar "$core.display") (EApp (EVar "interfacePath") (EVar "path")))) (ELit (LString "`, `"))) (EApp (EVar "$core.display") (EApp (EVar "elabPath") (EVar "path")))) (ELit (LString "`, `"))) (EApp (EVar "$core.display") (EApp (EVar "declsPath") (EVar "path")))) (ELit (LString "`)")))) (EIf (EApp (EApp (EVar "S.endsWith") (ELit (LString ".mdke"))) (EVar "path")) (EApp (EVar "showElabFile") (EVar "path")) (EIf (EApp (EApp (EVar "S.endsWith") (ELit (LString ".mdkd"))) (EVar "path")) (EApp (EVar "showDeclsFile") (EVar "path")) (EIf (EVar "otherwise") (EApp (EVar "showFile") (EVar "path")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "showDeclsLines" (TyFun (TyCon "String") (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeDecls") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "showDeclsLines" ((PVar "digest") (PVar "key") (PVar "pd")) (EApp (EApp (EApp (EVar "showHeaderLines") (EVar "key")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "runtime decls ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptDecls")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "core decls ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptDecls")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "binders ")) (EApp (EVar "$core.display") (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBinders") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBinders")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "Nr ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBinders"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "B0r ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBase"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "Nc ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBinders"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "B0c ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBase"))) (ELit (LString ""))))) (EVar "digest")))
(DTypeSig false "showDeclsFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "showDeclsFile" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "cannotReadInterface") (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "text")) ((GBool (EApp (EApp (EVar "S.startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "moduleDeclsTag"))) (ELit (LString " ")))) (EVar "text")))) (EMatch (EApp (EApp (EVar "readModuleDecls") (EVar "noGate")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderModuleDeclsFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "decls"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "showHeaderLines") (EVar "key")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "decls ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "decls")))) (ELit (LString ""))))) (EApp (EVar "framedDigestOf") (EVar "text")))))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readDeclsFile") (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderDeclsFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "pd"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "showDeclsLines") (EApp (EVar "framedDigestOf") (EVar "text"))) (EVar "key")) (EVar "pd")))))))))
(DTypeSig false "showElabLines" (TyFun (TyCon "String") (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeElab") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "showElabLines" ((PVar "digest") (PVar "key") (PVar "pe")) (EApp (EApp (EApp (EVar "showHeaderLines") (EVar "key")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "decls ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "pe") "peDecls")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "evidence ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "pe") "peEvidence")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "binder rows ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "pe") "peBinders")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "K ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pe") "peEvCounter"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "L ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pe") "peLocalCounter"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "N ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pe") "peBinderCount"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "B0 ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pe") "peBinderBase"))) (ELit (LString ""))))) (EVar "digest")))
(DTypeSig false "showElabFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "showElabFile" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "cannotReadInterface") (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "text")) ((GBool (EApp (EApp (EVar "S.startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "treeFileTag"))) (ELit (LString " ")))) (EVar "text")))) (EBlock (DoLet false false (PVar "companion") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.take") (EBinOp "-" (EApp (EVar "S.length") (EVar "path")) (ELit (LInt 1)))) (EVar "path")))) (ELit (LString "i")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "companion")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "cannotReadInterface") (EVar "companion")) (EVar "e"))) (arm (PCon "Ok" (PVar "facts")) () (EApp (EApp (EApp (EVar "showModuleFile") (EApp (EVar "treeFileCodec") (EVar "facts"))) (EVar "path")) (EVar "text"))))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readElabFile") (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderElabFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "pe"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "showElabLines") (EApp (EVar "framedDigestOf") (EVar "text"))) (EVar "key")) (EVar "pe")))))))))
(DTypeSig false "showFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "showFile" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "cannotReadInterface") (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "text")) () (EIf (EApp (EVar "isModuleFile") (EVar "text")) (EApp (EApp (EApp (EVar "showModuleFile") (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader"))) (EVar "path")) (EVar "text")) (EMatch (EApp (EVar "readInterface") (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "f") (PVar "digest"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "showLines") (EVar "digest")) (EVar "f"))))))))))
(DTypeSig false "moduleShowLines" (TyFun (TyCon "String") (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleShowLines" ((PVar "digest") (PVar "key") (PVar "high") (PVar "sections")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "length") (EVar "sections"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "format ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkFormat"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "module ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkModule"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "source sha256 ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkSource"))) (ELit (LString "")))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "i")))) (ELit (LString " sha256 "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "i")))) (ELit (LString ""))))) (EFieldAccess (EVar "key") "fkImports"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "prelude sha256 ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (EFieldAccess (EVar "key") "fkPrelude"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "compiler ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkCompiler"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "high-water ")) (EApp (EVar "$core.display") (EVar "high"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "sections ")) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "digest ")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "moduleSectionLines") (EApp (EVar "fst") (EVar "p"))) (EVar "total")) (EApp (EVar "snd") (EVar "p"))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 1)) (EVar "total") true)) (EVar "sections")))))))
(DTypeSig false "moduleSectionLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ModuleSection") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "moduleSectionLines" ((PVar "n") (PVar "total") (PVar "s")) (EBlock (DoLet false false (PVar "mi") (EFieldAccess (EVar "s") "msInterface")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "section ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString "")))) (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EBinOp "++" (EBinOp "++" (ELit (LString "  join ")) (EApp (EVar "$core.display") (EApp (EVar "joinView") (EVar "j")))) (ELit (LString ""))))) (EFieldAccess (EVar "s") "msJoins"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  exports ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "mi") "miExports")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  data types ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "mi") "miDataCtors")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  binders ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "mi") "miBinders")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  method grants ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "mi") "miMethodGrants")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  sticky diagnostics ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "mi") "miSticky")))) (ELit (LString ""))))) (EMatch (EFieldAccess (EVar "mi") "miTrees") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "trees")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  marked declarations ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "trees") "mtMarked")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  evidence cells ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "trees") "mtEvidence")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  grant occurrences ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "trees") "mtGrantOccs")))) (ELit (LString ""))))))))))
(DTypeSig false "showModuleFile" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "showModuleFile" ((PVar "codec") (PVar "path") (PVar "text")) (EMatch (EApp (EApp (EVar "readModuleFileKeyWith") (EVar "codec")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "key")) () (EBlock (DoLet false false (PVar "receiver") (ERecordCreate "ModuleKey" ((fa "mkModule" (EFieldAccess (EVar "key") "fkModule")) (fa "mkSource" (ELit (LString ""))) (fa "mkImports" (EListLit)) (fa "mkGraph" (ELit (LString "")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "decodeModuleFileGatedWith") (EVar "codec")) (ELam (PWild) (EVar "None"))) (EVar "receiver")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "high") (PVar "sections"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EApp (EApp (EVar "moduleShowLines") (EApp (EVar "framedDigestOf") (EVar "text"))) (EVar "key")) (EVar "high")) (EVar "sections")))))))))))
(DData Public "Verdict" () ((variant "Fresh" (ConPos)) (variant "Stale" (ConPos (TyCon "String"))) (variant "Missing" (ConPos))) ())
(DTypeSig false "verdictText" (TyFun (TyCon "Verdict") (TyCon "String")))
(DFunDef false "verdictText" ((PCon "Fresh")) (ELit (LString "fresh")))
(DFunDef false "verdictText" ((PCon "Stale" (PVar "component"))) (EBinOp "++" (EBinOp "++" (ELit (LString "stale: ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ""))))
(DFunDef false "verdictText" ((PCon "Missing")) (ELit (LString "missing")))
(DTypeSig false "gateOf" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")) (TyEffect ("IO") None (TyCon "KeyGate")))))
(DFunDef false "gateOf" ((PVar "modulePath") (PVar "shape")) (EMatch (ETuple (EApp (EVar "readFile") (EApp (EVar "runtimePathOf") (EVar "modulePath"))) (EApp (EVar "readFile") (EVar "modulePath"))) (arm (PTuple (PCon "Ok" (PVar "runtimeSrc")) (PCon "Ok" (PVar "coreSrc"))) () (EBlock (DoLet false false (PVar "current") (EApp (EVar "shape") (EApp (EApp (EVar "preludeInterfaceKey") (EApp (EVar "baseName") (EVar "modulePath"))) (EApp (EApp (EApp (EVar "inputsOf") (EVar "modulePath")) (EVar "runtimeSrc")) (EVar "coreSrc"))))) (DoExpr (ELam ((PVar "stored")) (EApp (EApp (EVar "keysMatch") (EVar "stored")) (EVar "current")))))) (arm PWild () (ELam (PWild) (EApp (EVar "Some") (ELit (LString "sources")))))))
(DTypeSig false "interfaceVerdictOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Verdict"))))
(DFunDef false "interfaceVerdictOf" ((PVar "modulePath")) (EMatch (EApp (EVar "readFile") (EApp (EVar "interfacePath") (EVar "modulePath"))) (arm (PCon "Err" PWild) () (EVar "Missing")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readInterfaceGated") (EApp (EApp (EVar "gateOf") (EVar "modulePath")) (ELam ((PVar "k")) (EVar "k")))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Stale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" PWild) () (EVar "Fresh"))))))
(DTypeSig false "elabVerdictOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Verdict"))))
(DFunDef false "elabVerdictOf" ((PVar "modulePath")) (EMatch (EApp (EVar "readFile") (EApp (EVar "elabPath") (EVar "modulePath"))) (arm (PCon "Err" PWild) () (EVar "Missing")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readElabFileGated") (EApp (EApp (EVar "gateOf") (EVar "modulePath")) (EVar "elabKeyOf"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Stale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" PWild) () (EVar "Fresh"))))))
(DTypeSig false "declsVerdictOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Verdict"))))
(DFunDef false "declsVerdictOf" ((PVar "modulePath")) (EMatch (EApp (EVar "readFile") (EApp (EVar "declsPath") (EVar "modulePath"))) (arm (PCon "Err" PWild) () (EVar "Missing")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readDeclsFramedGated") (EApp (EApp (EVar "gateOf") (EVar "modulePath")) (EVar "declsKeyOf"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Stale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" (PTuple PWild (PVar "covered"))) () (EMatch (EApp (EVar "acceptedDeclsBody") (EVar "covered")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Stale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" PWild) () (EVar "Fresh"))))))))
(DTypeSig false "verdictOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Verdict"))))
(DFunDef false "verdictOf" ((PVar "modulePath")) (EMatch (EApp (EVar "interfaceVerdictOf") (EVar "modulePath")) (arm (PCon "Fresh") () (EMatch (EApp (EVar "elabVerdictOf") (EVar "modulePath")) (arm (PCon "Fresh") () (EMatch (EApp (EVar "declsVerdictOf") (EVar "modulePath")) (arm (PCon "Fresh") () (EVar "Fresh")) (arm (PCon "Missing") () (EApp (EVar "Stale") (ELit (LString "declarations (.mdkd) missing")))) (arm (PCon "Stale" (PVar "component")) () (EApp (EVar "Stale") (EBinOp "++" (EBinOp "++" (ELit (LString "declarations (.mdkd) ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ""))))))) (arm (PCon "Missing") () (EApp (EVar "Stale") (ELit (LString "elaborated trees (.mdke) missing")))) (arm (PCon "Stale" (PVar "component")) () (EApp (EVar "Stale") (EBinOp "++" (EBinOp "++" (ELit (LString "elaborated trees (.mdke) ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ""))))))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "verdictOfModule" (TyFun (TyCon "FileVerdict") (TyCon "Verdict")))
(DFunDef false "verdictOfModule" ((PCon "FileMissing")) (EVar "Missing"))
(DFunDef false "verdictOfModule" ((PCon "FileStale" (PVar "component"))) (EApp (EVar "Stale") (EVar "component")))
(DFunDef false "verdictOfModule" (PWild) (EVar "Fresh"))
(DTypeSig false "verdictsOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Verdict")))))))
(DFunDef false "verdictsOf" ((PVar "paths")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isCore") (EVar "p"))))) (EVar "paths"))) (DoExpr (EMatch (EVar "others") (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EVar "verdictOf") (EVar "p"))))) (EVar "paths")))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "rootOfAll") (EVar "others"))) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime.mdk")))))) (ELam ((PVar "runtimeSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk")))))) (ELam ((PVar "coreSrc")) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "inputsOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk")))) (EVar "runtimeSrc")) (EVar "coreSrc")) (ELet false (PVar "moduleVerdicts") (EApp (EApp (EApp (EVar "moduleFileVerdicts") (EVar "inputs")) (EVar "root")) (EVar "others")) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EIf (EApp (EVar "isCore") (EVar "p")) (ETuple (EVar "p") (EApp (EVar "verdictOf") (EVar "p"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "moduleVerdicts")) (arm (PCon "Some" (PVar "v")) () (ETuple (EVar "p") (EApp (EVar "verdictOfModule") (EVar "v")))) (arm (PCon "None") () (ETuple (EVar "p") (EVar "Missing"))))))) (EVar "paths"))))))))))))))))
(DTypeSig false "verifyCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "verifyCmd" ((PVar "paths")) (EMatch (EApp (EVar "verdictsOf") (EVar "paths")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface verify: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "verdicts")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "v")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "verdictLine") (EVar "paths")) (EVar "v"))))) (EVar "verdicts"))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PVar "v")) (EApp (EVar "isFresh") (EApp (EVar "snd") (EVar "v"))))) (EVar "verdicts")) (ELit LUnit) (EApp (EVar "stageExit") (ELit (LInt 1)))))))))
(DTypeSig false "verdictLine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "Verdict")) (TyCon "String"))))
(DFunDef false "verdictLine" ((PList PWild) (PTuple PWild (PVar "verdict"))) (EApp (EVar "verdictText") (EVar "verdict")))
(DFunDef false "verdictLine" (PWild (PTuple (PVar "path") (PVar "verdict"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "verdictText") (EVar "verdict")))) (ELit (LString ""))))
(DTypeSig false "isFresh" (TyFun (TyCon "Verdict") (TyCon "Bool")))
(DFunDef false "isFresh" ((PCon "Fresh")) (EVar "True"))
(DFunDef false "isFresh" (PWild) (EVar "False"))
(DTypeSig false "printHelp" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printHelp" (PWild) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "interfaceHelpText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DTypeSig false "withArgs" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Args") (TyEffect ("IO") (Some "e") (TyCon "Unit"))) (TyEffect ("IO") (Some "e") (TyCon "Unit"))))))
(DFunDef false "withArgs" ((PVar "sp") (PVar "argv") (PVar "run")) (EMatch (EApp (EApp (EVar "parse") (EVar "sp")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "failWith") (EVar "m"))) (arm (PCon "Ok" (PVar "a")) () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--help"))) (EVar "a")) (EApp (EVar "printHelp") (ELit LUnit)) (EApp (EVar "run") (EVar "a"))))))
(DTypeSig false "oneModule" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "oneModule" ((PVar "sp") (PVar "argv") (PVar "run")) (EApp (EApp (EApp (EVar "withArgs") (EVar "sp")) (EVar "argv")) (ELam ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList (PVar "path")) () (EApp (EVar "run") (EVar "path"))) (arm (PList) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "usage: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sp") "verb"))) (ELit (LString " <path>"))))) (arm (PCons PWild (PCons (PVar "extra") PWild)) () (EApp (EVar "failWith") (EApp (EApp (EVar "unknownFlagMessage") (EVar "sp")) (EVar "extra"))))))))
(DTypeSig false "verifyArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "verifyArgs" ((PVar "argv")) (EApp (EApp (EApp (EVar "withArgs") (EVar "verifySpec")) (EVar "argv")) (ELam ((PVar "a")) (EMatch (EApp (EApp (EVar "askedModules") (EVar "verifySpec")) (EVar "a")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EVar "e"))) (arm (PCon "Ok" (PVar "paths")) () (EApp (EVar "verifyCmd") (EVar "paths")))))))
(DTypeSig false "askedModules" (TyFun (TyCon "ArgSpec") (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "askedModules" ((PVar "sp") (PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flag") (ELit (LString "--stdlib"))) (EVar "a")) (EFieldAccess (EVar "a") "positionals")) (arm (PTuple (PCon "True") (PList)) () (EApp (EVar "Ok") (EApp (EVar "stdlibModulePaths") (EBinOp "++" (EApp (EVar "installedRoot") (ELit LUnit)) (ELit (LString "/stdlib")))))) (arm (PTuple (PCon "True") (PCons (PVar "extra") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sp") "verb"))) (ELit (LString ": `--stdlib` takes no module, got `"))) (EApp (EVar "$core.display") (EVar "extra"))) (ELit (LString "`"))))) (arm (PTuple (PCon "False") (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "usage: medaka ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sp") "verb"))) (ELit (LString " (<module.mdk>... | --stdlib)"))))) (arm (PTuple (PCon "False") (PVar "paths")) () (EApp (EVar "Ok") (EVar "paths")))))
(DTypeSig false "writeArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "writeArgs" ((PVar "argv")) (EApp (EApp (EApp (EVar "withArgs") (EVar "writeSpec")) (EVar "argv")) (ELam ((PVar "a")) (EMatch (EApp (EApp (EVar "askedModules") (EVar "writeSpec")) (EVar "a")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EVar "e"))) (arm (PCon "Ok" (PVar "paths")) () (EBlock (DoLet false false (PVar "targets") (EApp (EApp (EVar "flagValues") (ELit (LString "--target"))) (EVar "a"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EVar "writeCmd") (EVar "p")) (EVar "targets")))) (EApp (EApp (EVar "filter") (EVar "isCore")) (EVar "paths")))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isCore") (EVar "p"))))) (EVar "paths")) (arm (PList) () (ELit LUnit)) (arm (PVar "others") () (EApp (EApp (EVar "writeModules") (EVar "others")) (EVar "targets")))))))))))
(DTypeSig true "runInterfaceCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runInterfaceCmd" ((PList)) (EApp (EVar "failWith") (ELit (LString "usage: medaka interface write|verify (<module.mdk>... | --stdlib), medaka interface show <file.mdki>"))))
(DFunDef false "runInterfaceCmd" ((PCons (PLit (LString "write")) (PVar "rest"))) (EApp (EVar "writeArgs") (EVar "rest")))
(DFunDef false "runInterfaceCmd" ((PCons (PLit (LString "show")) (PVar "rest"))) (EApp (EApp (EApp (EVar "oneModule") (EApp (EVar "plainSpec") (ELit (LString "interface show")))) (EVar "rest")) (EVar "showCmd")))
(DFunDef false "runInterfaceCmd" ((PCons (PLit (LString "verify")) (PVar "rest"))) (EApp (EVar "verifyArgs") (EVar "rest")))
(DFunDef false "runInterfaceCmd" ((PCons (PVar "sub") PWild)) (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface: unknown subcommand '")) (EApp (EVar "$core.display") (EVar "sub"))) (ELit (LString "' (expected: write, show, verify)")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_state") ((mem "interfaceHighWater" false))))
(DUse false (UseGroup ("types" "tc_drive") ((mem "StepKeys" true))))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "hostTextAt" false) (mem "dirOf" false) (mem "baseName" false) (mem "joinPath" false))))
(DUse false (UseGroup ("args") ((mem "Args" false) (mem "ArgSpec" false) (mem "FlagSpec" false) (mem "spec" false) (mem "switch" false) (mem "valueList" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValues" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("list") ((mem "zip" false) (mem "unique" false) (mem "unsnoc" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeFile" false))))
(DUse false (UseGroup ("driver" "prelude_write") ((mem "elaborateCore" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "preludeInterfaceKey" false) (mem "faultComponent" false) (mem "FileVerdict" true) (mem "LoadedModule" true) (mem "Probe" true) (mem "moduleInterfacePath" false) (mem "stdlibRootOf" false) (mem "moduleIdUnder" false) (mem "withProbe" false) (mem "loadModuleClosure" false) (mem "moduleFileKeys" false) (mem "moduleFileVerdicts" false) (mem "driveJoin" false) (mem "stdlibModulePaths" false) (mem "highWaterOfSections" false) (mem "savedSyntaxFile" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "analyzeFrom" false) (mem "analyzeProjectKeyed" false) (mem "freshLoad" false) (mem "openQuery" false) (mem "diagIsError" false) (mem "chainKeyOf" false) (mem "desugaredModPairs" false) (mem "graphIdOf" false) (mem "GraphId" true) (mem "frontEnd" false) (mem "FrontDriveIn" true) (mem "FrontInput" true) (mem "FrontOutput" true) (mem "FrontPolicy" true) (mem "FrontProgram" true) (mem "ChainSteps" true) (mem "preludeDriveInputs" false) (mem "siblingPairsOf" false) (mem "rawPassRows" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliSrc" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "isPreludeFile" false) (mem "stdlibOwnership" false) (mem "projectTrust" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedNotesE" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "idAndDecls" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "failWith" false) (mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "renderAtom" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "KeyGate" false) (mem "noGate" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "ModuleInterface" true) (mem "ModuleTrees" true) (mem "ModuleKey" true) (mem "currentModuleInterfaces" false) (mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "ModuleSection" true) (mem "ModuleFileCodec" true) (mem "factsFileCodec" false) (mem "factsFileCodecReading" false) (mem "fullSectionReader" false) (mem "encodeModuleFileOf" false) (mem "carriedText" false) (mem "decodeModuleFileGatedWith" false) (mem "isModuleFile" false) (mem "readModuleFileKeyWith" false))))
(DUse false (UseGroup ("types" "module_tree_sexp") ((mem "treeFileCodec" false) (mem "treeFileTag" false) (mem "treePayloadOf" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "PreludeInterfaceFile" true) (mem "InterfaceSection" true) (mem "encodeInterface" false) (mem "readInterface" false) (mem "readInterfaceGated" false) (mem "renderFault" false) (mem "mergeSections" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" true) (mem "encodeElabFile" false) (mem "readElabFile" false) (mem "readElabFileGated" false) (mem "elabKeyOf" false) (mem "framedDigestOf" false) (mem "renderElabFault" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "PreludeDecls" true) (mem "preludeDeclsOf" false) (mem "encodeDeclsFile" false) (mem "readDeclsFile" false) (mem "declsKeyOf" false) (mem "readDeclsFramedGated" false) (mem "acceptedDeclsBody" false) (mem "renderDeclsFault" false) (mem "moduleDeclsTag" false) (mem "moduleDeclsKey" false) (mem "readModuleDecls" false) (mem "renderModuleDeclsFault" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "PreludeInterface" true) (mem "InterfaceKey" true) (mem "keysMatch" false) (mem "currentPreludeInterface" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ppPubScheme" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "lookupProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesChainReport" false))))
(DTypeSig true "interfaceHelpText" (TyCon "String"))
(DFunDef false "interfaceHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka interface — Write, show and verify the interface file of the prelude and of every other stdlib module\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka interface write  (<module.mdk>... | --stdlib) [--target <profile>]...\n")) (ELit (LString "  medaka interface show   <file.mdki|file.mdke|file.mdkd>\n")) (ELit (LString "  medaka interface verify (<module.mdk>... | --stdlib)\n")) (ELit (LString "\n")) (ELit (LString "  --stdlib  names, in place of modules, every stdlib module below the stdlib\n")) (ELit (LString "          directory this binary resolves (MEDAKA_ROOT, else the binary's own\n")) (ELit (LString "          directory): core, runtime and every other module that is not a test.\n")) (ELit (LString "\n")) (ELit (LString "  write   type-checks each module under each --target profile and writes\n")) (ELit (LString "          <module>.mdki beside it.  Without --target the profiles are the full\n")) (ELit (LString "          IO join and wasmgc/browser-worker.\n")) (ELit (LString "          The prelude's core.mdk is checked with runtime.mdk beside it; it\n")) (ELit (LString "          also gets <module>.mdke, the module elaborated once with no user\n")) (ELit (LString "          module, and <module>.mdkd, the desugared declarations of\n")) (ELit (LString "          runtime.mdk and the module.  A core with a type error leaves no\n")) (ELit (LString "          file.\n")) (ELit (LString "          Any other module is checked with the others of the same command, one\n")) (ELit (LString "          drive per profile, below the stdlib directory that holds runtime.mdk\n")) (ELit (LString "          and core.mdk.  Its file holds one section per distinct interface,\n")) (ELit (LString "          each listing the joins it is valid under, and is keyed by the\n")) (ELit (LString "          module's import closure. Its .mdke companion holds the marked trees\n")) (ELit (LString "          and their evidence. Its .mdkd holds the located parser output.\n")) (ELit (LString "          A module that does not check under a\n")) (ELit (LString "          profile leaves no section for it; a module that checks under none,\n")) (ELit (LString "          or whose import does not, leaves no file, its diagnostics are\n")) (ELit (LString "          printed and the command exits 1; the other modules named are\n")) (ELit (LString "          still written.  A module that does not load (an import that\n")) (ELit (LString "          names no module) fails the whole command: nothing is written.\n")) (ELit (LString "  show    prints the header and every published row of a prelude .mdki, the\n")) (ELit (LString "          header and counts of a module's .mdki, or of a .mdke or .mdkd.\n")) (ELit (LString "  verify  prints `fresh`, `stale: <component>` or `missing`; exit 0 only on\n")) (ELit (LString "          `fresh`.  The prelude needs all three files fresh; any other module\n")) (ELit (LString "          needs its interface, trees and syntax. The verdict names what differs (module,\n")) (ELit (LString "          source, imports, prelude, compiler or format).  With several\n")) (ELit (LString "          modules each line is `<module.mdk>: <verdict>`.\n")) (ELit (LString "\n")) (ELit (LString "  -h, --help  prints this help.\n")))))
(DTypeSig false "writeSpec" (TyCon "ArgSpec"))
(DFunDef false "writeSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "interface write"))) (EListLit (EVar "helpSwitch") (EVar "stdlibSwitch") (EApp (EApp (EApp (EVar "valueList") (EListLit (ELit (LString "--target")))) (ELit (LString "PROFILE"))) (ELit (LString "a target profile whose IO join gets a section (repeatable)")))))))
(DTypeSig false "plainSpec" (TyFun (TyCon "String") (TyCon "ArgSpec")))
(DFunDef false "plainSpec" ((PVar "verb")) (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (EVar "verb")) (EListLit (EVar "helpSwitch")))))
(DTypeSig false "verifySpec" (TyCon "ArgSpec"))
(DFunDef false "verifySpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "interface verify"))) (EListLit (EVar "helpSwitch") (EVar "stdlibSwitch")))))
(DTypeSig false "stdlibSwitch" (TyCon "FlagSpec"))
(DFunDef false "stdlibSwitch" () (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stdlib")))) (ELit (LString "every stdlib module below the stdlib directory in use"))))
(DTypeSig false "helpSwitch" (TyCon "FlagSpec"))
(DFunDef false "helpSwitch" () (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--help")) (ELit (LString "-h")))) (ELit (LString "print this help"))))
(DTypeSig false "inputsOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "inputsOf" ((PVar "modulePath") (PVar "runtimeSrc") (PVar "coreSrc")) (ERecordCreate "PreludeInputs" ((fa "pnStdlibDir" (EApp (EVar "dirOf") (EVar "modulePath"))) (fa "pnRuntimeSrc" (EVar "runtimeSrc")) (fa "pnCoreSrc" (EVar "coreSrc")) (fa "pnCompiler" (EApp (EVar "buildFingerprint") (ELit LUnit))))))
(DTypeSig false "interfacePath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "interfacePath" ((PVar "modulePath")) (EBinOp "++" (EVar "modulePath") (ELit (LString "i"))))
(DTypeSig false "elabPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "elabPath" ((PVar "modulePath")) (EBinOp "++" (EVar "modulePath") (ELit (LString "e"))))
(DTypeSig false "declsPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "declsPath" ((PVar "modulePath")) (EBinOp "++" (EVar "modulePath") (ELit (LString "d"))))
(DTypeSig false "runtimePathOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "runtimePathOf" ((PVar "modulePath")) (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "modulePath"))) (ELit (LString "runtime.mdk"))))
(DTypeSig false "defaultTargets" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "defaultTargets" () (EListLit (ELit (LString "")) (ELit (LString "wasmgc/browser-worker"))))
(DTypeSig false "profileOfTarget" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "TargetProfile")))))
(DFunDef false "profileOfTarget" ((PLit (LString ""))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "profileOfTarget" ((PVar "name")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EVar "lookupProfile") (EVar "name"))))
(DTypeSig false "withProfile" (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))
(DFunDef false "withProfile" ((PVar "profile") (PVar "body")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "selectedProfile"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "profile"))) (DoLet false false (PVar "result") (EApp (EVar "body") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "saved"))) (DoExpr (EVar "result"))))
(DTypeSig false "targetsOrDefault" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "targetsOrDefault" ((PVar "targets")) (EIf (EApp (EMethodRef "isEmpty") (EVar "targets")) (EVar "defaultTargets") (EVar "targets")))
(DTypeSig false "driveUnder" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "PreludeInterface")))))))))
(DFunDef false "driveUnder" ((PVar "inputs") (PVar "modulePath") (PVar "profile")) (EBlock (DoLet false false (PVar "coreSrc") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (DoLet false false (PTuple (PVar "errors") (PVar "trivial")) (EApp (EApp (EVar "withProfile") (EVar "profile")) (ELam (PWild) (EApp (EVar "driveCore") (EVar "inputs"))))) (DoExpr (EMatch (ETuple (EVar "errors") (EApp (EMethodRef "length") (EVar "trivial"))) (arm (PTuple (PList) PWild) () (EMatch (EApp (EVar "currentPreludeInterface") (ELit LUnit)) (arm (PList) () (EApp (EVar "Err") (ELit (LString "medaka interface write: the check left no prelude interface")))) (arm (PVar "sections") () (EApp (EVar "Ok") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (ETuple (EVar "j") (EApp (EVar "snd") (EVar "s"))))) (EApp (EVar "fst") (EVar "s"))))) (EVar "sections")))))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliSrc") (EVar "coreSrc")) (EVar "modulePath"))) (EVar "errors")))))))))
(DTypeSig false "driveCore" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "driveCore" ((PVar "inputs")) (EBlock (DoLet false false (PVar "exports") (EApp (EVar "stdlibExportsReader") (EListLit (EFieldAccess (EVar "inputs") "pnStdlibDir")))) (DoLet false false (PVar "runtimeSrc") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (DoLet false false (PVar "coreSrc") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (DoLet false false (PVar "errors") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeFrom") (EVar "exports")) (EVar "preludeModuleId")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EVar "parseLocated") (EVar "coreSrc"))))) (DoLet false false (PVar "trivial") (EMatch (EVar "errors") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "analyzeFrom") (EVar "exports")) (ELit (LString ""))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EVar "parseLocated") (ELit (LString "x = 1\n"))))) (arm PWild () (EListLit)))) (DoExpr (ETuple (EVar "errors") (EVar "trivial")))))
(DTypeSig false "buildInterfaceFileFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInterfaceFile"))))))))
(DFunDef false "buildInterfaceFileFrom" ((PVar "modulePath") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "targets")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "profileOfTarget")) (EApp (EVar "targetsOrDefault") (EVar "targets")))) (ELam ((PVar "profiles")) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "inputsOf") (EVar "modulePath")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EApp (EApp (EVar "driveUnder") (EVar "inputs")) (EVar "modulePath"))) (EVar "profiles"))) (ELam ((PVar "drives")) (EApp (EVar "Ok") (ERecordCreate "PreludeInterfaceFile" ((fa "ifKey" (EApp (EApp (EVar "preludeInterfaceKey") (EApp (EVar "baseName") (EVar "modulePath"))) (EVar "inputs"))) (fa "ifSections" (EApp (EVar "mergeSections") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EVar "d"))) (EVar "drives")))))))))))))
(DTypeSig false "declsOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PreludeElab") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeDecls"))))))
(DFunDef false "declsOf" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "elab")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "preludeDeclsOf") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (EApp (EVar "desugaredPrelude") (EVar "coreSrc")))) (ELam ((PVar "pd")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBase") (EFieldAccess (EVar "elab") "peBinderBase")) (EApp (EVar "Ok") (EVar "pd")) (EApp (EVar "Err") (ELit (LString "medaka interface write: the desugared core and its elaboration disagree on the first binder ordinal")))))))
(DTypeSig false "buildBoth" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreludeInterfaceFile") (TyCon "PreludeElab") (TyCon "PreludeDecls")))))))
(DFunDef false "buildBoth" ((PVar "modulePath") (PVar "targets")) (EMatch (ETuple (EApp (EVar "readPreludeFile") (EApp (EVar "runtimePathOf") (EVar "modulePath"))) (EApp (EVar "readPreludeFile") (EVar "modulePath"))) (arm (PTuple (PCon "Ok" (PVar "runtimeSrc")) (PCon "Ok" (PVar "coreSrc"))) () (EBlock (DoLet false false (PVar "elab") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "elaborateCore") (EVar "runtimeSrc")) (EVar "coreSrc")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "buildInterfaceFileFrom") (EVar "modulePath")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "targets"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EVar "elab")) (ELam ((PVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "declsOf") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "e"))) (ELam ((PVar "pd")) (EApp (EVar "Ok") (ETuple (EVar "file") (EVar "e") (EVar "pd")))))))))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "Err") (EVar "e"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig false "cannotReadInterface" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "cannotReadInterface" ((PVar "path") (PVar "e")) (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: cannot read `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "")))))
(DTypeSig false "unstampedRefusal" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unstampedRefusal" ((PLit (LString ""))) (EApp (EVar "Some") (ELit (LString "medaka interface write: this binary carries no build fingerprint (an unstamped build), so a file it wrote could not be told from another unstamped compiler's; build with `make medaka`"))))
(DFunDef false "unstampedRefusal" (PWild) (EVar "None"))
(DTypeSig false "writeCmd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeCmd" ((PVar "modulePath") (PVar "targets")) (EMatch (EApp (EVar "unstampedRefusal") (EApp (EVar "buildFingerprint") (ELit LUnit))) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "failWith") (EVar "refusal"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "buildBoth") (EVar "modulePath")) (EVar "targets")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EVar "e"))) (arm (PCon "Ok" (PTuple (PVar "file") (PVar "elab") (PVar "decls"))) () (EMatch (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EApp (EVar "declsPath") (EVar "modulePath")) (EApp (EApp (EVar "encodeDeclsFile") (EApp (EVar "declsKeyOf") (EFieldAccess (EVar "file") "ifKey"))) (EVar "decls"))) (ETuple (EApp (EVar "elabPath") (EVar "modulePath")) (EApp (EApp (EVar "encodeElabFile") (EApp (EVar "elabKeyOf") (EFieldAccess (EVar "file") "ifKey"))) (EVar "elab"))) (ETuple (EApp (EVar "interfacePath") (EVar "modulePath")) (EApp (EVar "encodeInterface") (EVar "file"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EApp (EVar "interfacePath") (EVar "modulePath")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EApp (EVar "elabPath") (EVar "modulePath")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EApp (EVar "declsPath") (EVar "modulePath")))) (ELit (LString "")))))))))))))
(DTypeSig false "isCore" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isCore" ((PVar "path")) (EApp (EApp (EDictApp "any") (ELam ((PVar "root")) (EApp (EApp (EVar "isPreludeFile") (EVar "root")) (EVar "path")))) (EApp (EVar "stdlibRootOf") (EVar "path"))))
(DTypeSig false "rootOfAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "rootOfAll" ((PVar "paths")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "rootOfOne")) (EVar "paths"))) (ELam ((PVar "roots")) (EMatch (EVar "roots") (arm (PList) () (EApp (EVar "Err") (ELit (LString "no module was named")))) (arm (PCons (PVar "r") (PVar "rest")) () (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "r")))) (EVar "rest")) (EApp (EVar "Ok") (EVar "r")) (EApp (EVar "Err") (ELit (LString "the modules lie below different stdlib directories (each stdlib directory holds runtime.mdk and core.mdk)")))))))))
(DTypeSig false "rootOfOne" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "rootOfOne" ((PVar "path")) (EMatch (EApp (EVar "stdlibRootOf") (EVar "path")) (arm (PCon "Some" (PVar "root")) () (EApp (EVar "Ok") (EVar "root"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` lies below no stdlib directory (one holding runtime.mdk and core.mdk)")))))))
(DTypeSig false "idOfOne" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "idOfOne" ((PVar "root") (PVar "path")) (EMatch (EApp (EApp (EVar "moduleIdUnder") (EVar "root")) (EVar "path")) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "Ok") (EVar "mid"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` is not below `"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "`")))))))
(DData Private "ProfileRun" () ((variant "ProfileRun" (ConNamed (field "prJoins" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom")))) (field "prInterfaces" (TyApp (TyCon "List") (TyCon "ModuleInterface"))) (field "prWritten" (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "WrittenSection"))))) (field "prErrors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))) (field "prCarried" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "prHigh" (TyCon "Int"))))) ())
(DTypeSig false "driveModules" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Probe") (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyEffect ("IO") None (TyCon "ProfileRun"))))))
(DFunDef false "driveModules" ((PVar "inputs") (PVar "probe") (PVar "profile")) (EApp (EApp (EVar "withProfile") (EVar "profile")) (ELam (PWild) (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EListLit))) (DoLet false false (PVar "buckets") (EApp (EApp (EVar "probeDiagnostics") (EVar "inputs")) (EVar "probe"))) (DoExpr (ERecordCreate "ProfileRun" ((fa "prJoins" (EListLit (EApp (EVar "driveJoin") (ELit LUnit)))) (fa "prInterfaces" (EApp (EVar "currentModuleInterfaces") (ELit LUnit))) (fa "prWritten" (EVar "None")) (fa "prErrors" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "snd") (EVar "b")))))) (EApp (EApp (EMethodRef "map") (EVar "errorsOf")) (EVar "buckets")))) (fa "prCarried" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "/=" (EApp (EVar "snd") (EVar "b")) (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "carriedText") (EApp (EVar "rawPassRows") (EApp (EVar "snd") (EVar "b"))))))) (EVar "buckets")))) (fa "prHigh" (EApp (EVar "interfaceHighWater") (ELit LUnit))))))))))
(DTypeSig false "probeDiagnostics" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Probe") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "probeDiagnostics" ((PVar "inputs") (PVar "probe")) (EBlock (DoLet false false (PVar "exports") (EApp (EVar "stdlibExportsReader") (EFieldAccess (EVar "probe") "pbRoots"))) (DoLet false false (PVar "entry") (EFieldAccess (EVar "probe") "pbEntry")) (DoLet false false (PVar "roots") (EFieldAccess (EVar "probe") "pbRoots")) (DoLet false false (PVar "rt") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (DoLet false false (PVar "core") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedNotesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EApp (EVar "snd") (EApp (EApp (EVar "analyzeProjectKeyed") (EVar "exports")) (EApp (EVar "openQuery") (EApp (EApp (EApp (EApp (EApp (EVar "freshLoad") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (EVar "rt")) (EVar "core")))))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flat") (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "pairs"))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "chainKeyOf") (EVar "entry")) (EVar "roots"))) (DoLet false false (PVar "record") (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EFieldAccess (EVar "d") "fdInputs")) (EVar "False")) (EVar "chain")) (EApp (EVar "Recording") (EFieldAccess (EApp (EVar "graphIdOf") (EFieldAccess (EVar "d") "fdMods")) "giSteps"))) (EFieldAccess (EVar "d") "fdResolved")))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "entry")) (EVar "roots")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "pairs"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "frontEnd") (EVar "exports")) (EVar "record")) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "preludeDriveInputs") (EUnOp "!" (EVar "selectedProfile"))) (EVar "rt")) (EVar "core")) (EDictApp "flat")) (EVar "owned")) (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods")))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rt")) (fa "fiCoreSrc" (EVar "core")) (fa "fiPolicy" (EApp (EApp (EVar "DriveUnblocked") (EVar "chain")) (EVar "RecordSteps"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (EFieldAccess (EVar "result") "foDiags"))))))))
(DTypeSig false "errorsOf" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "errorsOf" ((PTuple (PVar "path") (PVar "diags"))) (ETuple (EVar "path") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig false "taintedIds" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyCon "ProfileRun") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "taintedIds" ((PVar "mods") (PVar "run")) (EBlock (DoLet false false (PVar "broken") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "run") "prErrors"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmPath")) (EVar "broken")) (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "acc")))) (EFieldAccess (EVar "m") "lmImports"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmId")) (ELit LUnit)) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods")))))
(DTypeSig false "cleanSections" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyApp (TyCon "List") (TyCon "WrittenSection"))))))
(DFunDef false "cleanSections" ((PVar "mods") (PVar "runs") (PVar "m")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "run")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EApp (EApp (EVar "taintedIds") (EVar "mods")) (EVar "run"))) (EListLit) (EApp (EApp (EVar "sectionsOf") (EVar "run")) (EFieldAccess (EVar "m") "lmId"))))) (EVar "runs")))
(DTypeSig false "sectionsOf" (TyFun (TyCon "ProfileRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "WrittenSection")))))
(DFunDef false "sectionsOf" ((PVar "run") (PVar "mid")) (EMatch (EFieldAccess (EVar "run") "prWritten") (arm (PCon "Some" (PVar "written")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "written")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "mi")) (EApp (EVar "writtenSection") (ETuple (EFieldAccess (EVar "run") "prJoins") (EVar "mi"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mi")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule") (EVar "mid")))) (EFieldAccess (EVar "run") "prInterfaces"))))))
(DTypeSig false "cleanCarried" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyCon "String")))))
(DFunDef false "cleanCarried" ((PVar "mods") (PVar "runs") (PVar "m")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "run")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EApp (EApp (EVar "taintedIds") (EVar "mods")) (EVar "run")))))) (EVar "runs")) (arm (PCon "Some" (PVar "run")) () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "run") "prCarried")))) (arm (PCon "None") () (ELit (LString "")))))
(DData Private "WrittenSection" () ((variant "WrittenSection" (ConNamed (field "wsJoins" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom")))) (field "wsFacts" (TyCon "String")) (field "wsTrees" (TyApp (TyCon "Option") (TyCon "String"))) (field "wsHigh" (TyCon "Int"))))) ())
(DTypeSig false "writtenSection" (TyFun (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyCon "ModuleInterface")) (TyCon "WrittenSection")))
(DFunDef false "writtenSection" ((PTuple (PVar "joins") (PVar "mi"))) (ERecordCreate "WrittenSection" ((fa "wsJoins" (EVar "joins")) (fa "wsFacts" (EApp (EFieldAccess (EVar "factsFileCodec") "mfBody") (EVar "mi"))) (fa "wsTrees" (EApp (EVar "treePayloadOf") (EVar "mi"))) (fa "wsHigh" (EApp (EVar "highWaterOfSections") (EListLit (ERecordCreate "ModuleSection" ((fa "msJoins" (EVar "joins")) (fa "msInterface" (EVar "mi"))))))))))
(DTypeSig false "sameFacts" (TyFun (TyCon "WrittenSection") (TyFun (TyCon "WrittenSection") (TyCon "Bool"))))
(DFunDef false "sameFacts" ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "wsFacts") (EFieldAccess (EVar "b") "wsFacts")))
(DTypeSig false "sameFactsAndTrees" (TyFun (TyCon "WrittenSection") (TyFun (TyCon "WrittenSection") (TyCon "Bool"))))
(DFunDef false "sameFactsAndTrees" ((PVar "a") (PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "sameFacts") (EVar "a")) (EVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "wsTrees") (EFieldAccess (EVar "b") "wsTrees"))))
(DTypeSig false "mergedSections" (TyFun (TyFun (TyCon "WrittenSection") (TyFun (TyCon "WrittenSection") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "WrittenSection")) (TyApp (TyCon "List") (TyCon "WrittenSection")))))
(DFunDef false "mergedSections" ((PVar "same") (PVar "sections")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EVar "placeSection") (EVar "same")) (EVar "s")) (EVar "acc")))) (EListLit)) (EVar "sections")))
(DTypeSig false "placeSection" (TyFun (TyFun (TyCon "WrittenSection") (TyFun (TyCon "WrittenSection") (TyCon "Bool"))) (TyFun (TyCon "WrittenSection") (TyFun (TyApp (TyCon "List") (TyCon "WrittenSection")) (TyApp (TyCon "List") (TyCon "WrittenSection"))))))
(DFunDef false "placeSection" ((PVar "same") (PVar "section") (PVar "acc")) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "same") (EVar "section"))) (EVar "acc")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "kept")) (EIf (EApp (EApp (EVar "same") (EVar "section")) (EVar "kept")) (ERecordUpdate (EVar "kept") ((fa "wsJoins" (EBinOp "++" (EFieldAccess (EVar "kept") "wsJoins") (EFieldAccess (EVar "section") "wsJoins"))))) (EVar "kept")))) (EVar "acc")) (EBinOp "++" (EVar "acc") (EListLit (EVar "section")))))
(DTypeSig false "failureLines" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "failureLines" ((PVar "mods") (PVar "runs") (PVar "m")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "run")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliSrc") (EFieldAccess (EVar "m") "lmSource")) (EFieldAccess (EVar "m") "lmPath"))) (EApp (EVar "snd") (EVar "b"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EFieldAccess (EVar "m") "lmPath")))) (EFieldAccess (EVar "run") "prErrors"))))) (EVar "runs")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "own")) (EListLit (EApp (EApp (EApp (EVar "notWrittenLine") (EVar "mods")) (EVar "runs")) (EVar "m"))) (EVar "own")))))
(DTypeSig false "notWrittenLine" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyCon "String")))))
(DFunDef false "notWrittenLine" ((PVar "mods") (PVar "runs") (PVar "m")) (EBlock (DoLet false false (PVar "taints") (EApp (EApp (EMethodRef "map") (EApp (EVar "taintedIds") (EVar "mods"))) (EVar "runs"))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "i")) (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "t")))) (EVar "taints")))) (EFieldAccess (EVar "m") "lmImports")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "lmPath"))) (ELit (LString "` was not written: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "lmId"))) (ELit (LString "` imports `"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "`, which does not check")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "lmPath"))) (ELit (LString "` was not written: the check left no interface for it"))))))))
(DTypeSig false "writtenModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Bool")))))))
(DFunDef false "writtenModules" ((PVar "paths") (PVar "targets")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "buildRuns") (EVar "paths")) (EVar "targets"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "inputs") (PVar "mods") (PVar "runs") (PVar "asked")) () (ELet false (PVar "ids") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "mods")) (ELet false (PVar "keys") (EApp (EApp (EVar "zip") (EVar "ids")) (EApp (EApp (EVar "moduleFileKeys") (EVar "inputs")) (EVar "mods"))) (ELet false (PVar "byId") (EApp (EApp (EVar "zip") (EVar "ids")) (EVar "mods")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "byId")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EApp (EApp (EVar "writeModule") (EVar "keys")) (EVar "mods")) (EVar "runs")) (EVar "m"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "unique") (EVar "asked"))))))))))))
(DTypeSig false "writeModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))
(DFunDef false "writeModules" ((PVar "paths") (PVar "targets")) (EMatch (EApp (EVar "unstampedRefusal") (EApp (EVar "buildFingerprint") (ELit LUnit))) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "failWith") (EVar "refusal"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "writtenModules") (EVar "paths")) (EVar "targets")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "done")) () (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "ok")) (EVar "ok"))) (EVar "done")) (ELit LUnit) (EApp (EVar "stageExit") (ELit (LInt 1)))))))))
(DTypeSig false "buildRuns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreludeInputs") (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "buildRuns" ((PVar "paths") (PVar "targets")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "rootOfAll") (EVar "paths"))) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EApp (EVar "idOfOne") (EVar "root"))) (EVar "paths"))) (ELam ((PVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeFile") (EApp (EVar "runtimePathOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk")))))) (ELam ((PVar "runtimeSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk"))))) (ELam ((PVar "coreSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "profileOfTarget")) (EApp (EVar "targetsOrDefault") (EVar "targets")))) (ELam ((PVar "profiles")) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "inputsOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk")))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot load ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "paths")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "loadModuleClosure") (EVar "root")) (EVar "ids")))) (ELam ((PVar "mods")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "withProbe") (EVar "root")) (EVar "ids")) (ELam ((PVar "probe")) (EApp (EApp (EApp (EApp (EVar "drivesOf") (EVar "inputs")) (EVar "probe")) (EVar "ids")) (EVar "profiles"))))) (ELam ((PVar "initial")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PTuple (PVar "profile") (PVar "run"))) (EApp (EApp (EApp (EApp (EApp (EVar "completeUnblocked") (EVar "inputs")) (EVar "root")) (EVar "mods")) (EVar "profile")) (EVar "run")))) (EApp (EApp (EVar "zip") (EVar "profiles")) (EVar "initial")))) (ELam ((PVar "runs")) (EApp (EVar "Ok") (ETuple (EVar "inputs") (EVar "mods") (EVar "runs") (EVar "ids")))))))))))))))))))))
(DExtern false "medakaUnitTry" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitTried" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig false "drivesOf" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Probe") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "TargetProfile"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyCon "List") (TyCon "ProfileRun"))))))))
(DFunDef false "drivesOf" ((PVar "inputs") (PVar "probe") (PVar "ids") (PVar "profiles")) (EMatch (EApp (EVar "unsnoc") (EVar "profiles")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "apart") (PVar "last"))) () (EBlock (DoLet false true (PVar "start") (ELam ((PTuple (PVar "n") (PVar "profile"))) (ETuple (EVar "profile") (EApp (EApp (EApp (EApp (EApp (EVar "startDrive") (EVar "inputs")) (EVar "probe")) (EVar "ids")) (EApp (EApp (EVar "leftPath") (EVar "probe")) (EVar "n"))) (EVar "profile"))))) (DoLet false true (PVar "end") (ELam ((PTuple (PVar "profile") (PVar "child"))) (ETuple (EVar "profile") (EApp (EApp (EVar "endDrive") (EVar "profile")) (EVar "child"))))) (DoLet false true (PVar "orHere") (ELam ((PTuple (PVar "profile") (PVar "run"))) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "profile")))) (EVar "run")))) (DoLet false false (PVar "numbered") (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 1)) (EApp (EMethodRef "length") (EVar "apart")) true)) (EVar "apart"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_INTERFACE_JOBS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBlock (DoLet false false (PVar "ended") (EApp (EApp (EMethodRef "map") (ELam ((PVar "one")) (EApp (EVar "end") (EApp (EVar "start") (EVar "one"))))) (EVar "numbered"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "last"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "orHere")) (EVar "ended")) (EListLit (EVar "own"))))) (EBlock (DoLet false false (PVar "started") (EApp (EApp (EMethodRef "map") (EVar "start")) (EVar "numbered"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "last"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "end") (EVar "orHere"))) (EVar "started")) (EListLit (EVar "own")))))))))))
(DTypeSig false "leftPath" (TyFun (TyCon "Probe") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "leftPath" ((PVar "probe") (PVar "n")) (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EFieldAccess (EVar "probe") "pbEntry"))) (EBinOp "++" (EBinOp "++" (ELit (LString "drive")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))
(DTypeSig false "startDrive" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Probe") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))))))
(DFunDef false "startDrive" ((PVar "inputs") (PVar "probe") (PVar "ids") (PVar "path") (PVar "profile")) (EBlock (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitTry") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "run") (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "profile"))) (DoLet false false (PVar "left") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "run") "prErrors")) (EApp (EVar "isOk") (EApp (EApp (EVar "writeFile") (EVar "path")) (EApp (EApp (EVar "leftText") (EVar "ids")) (EVar "run")))))) (DoExpr (EApp (EVar "medakaUnitExit") (EIf (EVar "left") (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EVar "None"))) (EIf (EBinOp "<" (EVar "pid") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "pid") (EVar "path"))))))))
(DTypeSig false "endDrive" (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyApp (TyCon "Option") (TyCon "ProfileRun"))))))
(DFunDef false "endDrive" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "endDrive" ((PVar "profile") (PCon "Some" (PTuple (PVar "pid") (PVar "path")))) (EBlock (DoLet false false (PVar "ended") (EApp (EVar "medakaUnitTried") (EVar "pid"))) (DoLet false false (PVar "text") (EApp (EVar "readFile") (EVar "path"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a process that left no file has none to remove"))) (EApp (EVar "removeFile") (EVar "path")))) (DoExpr (EMatch (EVar "text") (arm (PCon "Ok" (PVar "left")) ((GBool (EBinOp "==" (EVar "ended") (ELit (LInt 0))))) (EApp (EApp (EVar "leftRun") (EApp (EApp (EVar "withProfile") (EVar "profile")) (ELam (PWild) (EListLit (EApp (EVar "driveJoin") (ELit LUnit)))))) (EVar "left"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "leftText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProfileRun") (TyCon "String"))))
(DFunDef false "leftText" ((PVar "ids") (PVar "run")) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "omFromNames") (EVar "ids")) (EVar "omEmpty"))) (DoLet false false (PVar "sections") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "mi")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "asked")) (EApp (EApp (EVar "leftSection") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EApp (EVar "writtenSection") (ETuple (EFieldAccess (EVar "run") "prJoins") (EVar "mi")))) (EListLit)))) (EFieldAccess (EVar "run") "prInterfaces"))) (DoLet false false (PVar "carried") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "path") (PVar "block"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "carried\t")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "S.byteLength") (EVar "block"))))) (ELit (LString "\n"))) (EVar "block")))) (EFieldAccess (EVar "run") "prCarried"))) (DoExpr (EApp (EVar "stringConcat") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk-drive-1\t")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "run") "prHigh")))) (ELit (LString "\n"))) (EBinOp "++" (EVar "sections") (EVar "carried")))))))
(DTypeSig false "leftSection" (TyFun (TyCon "String") (TyFun (TyCon "WrittenSection") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "leftSection" ((PVar "mid") (PVar "s")) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "s") "wsTrees"))) (DoLet false false (PVar "treeBytes") (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "s") "wsTrees")) (EApp (EVar "S.byteLength") (EVar "trees")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "section\t")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "wsHigh")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "S.byteLength") (EFieldAccess (EVar "s") "wsFacts"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "treeBytes")))) (ELit (LString "\n"))) (EFieldAccess (EVar "s") "wsFacts") (EVar "trees")))))
(DTypeSig false "leftRun" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ProfileRun")))))
(DFunDef false "leftRun" ((PVar "joins") (PVar "text")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "S.byteLength") (EVar "text"))) (DoLet false true (PVar "lineFrom") (ELam ((PVar "from")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\n"))) (EVar "text")) (EVar "from"))) (DoExpr (EIf (EBinOp "<" (EVar "end") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "S.split") (ELit (LString "\t"))) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "from")) (EVar "end")) (EVar "text"))) (EBinOp "+" (EVar "end") (ELit (LInt 1)))))))))) (DoLet false true (PVar "bytesFrom") (ELam ((PVar "from")) (ELam ((PVar "bytes")) (EIf (EBinOp "||" (EBinOp "<" (EVar "bytes") (ELit (LInt 0))) (EBinOp ">" (EBinOp "+" (EVar "from") (EVar "bytes")) (EVar "size"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "from")) (EBinOp "+" (EVar "from") (EVar "bytes"))) (EVar "text"))))))) (DoLet false true (PVar "go") (ELam ((PVar "from")) (ELam ((PVar "run")) (EIf (EBinOp "==" (EVar "from") (EVar "size")) (EApp (EVar "Some") (EVar "run")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lineFrom") (EVar "from"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "fields") (PVar "start")) () (EMatch (EVar "fields") (arm (PList (PLit (LString "section")) (PVar "mid") (PVar "h") (PVar "f") (PVar "t")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stringToInt") (EVar "h"))) (ELam ((PVar "high")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stringToInt") (EVar "f"))) (ELam ((PVar "factBytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stringToInt") (EVar "t"))) (ELam ((PVar "treeBytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bytesFrom") (EVar "start")) (EVar "factBytes"))) (ELam ((PVar "facts")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bytesFrom") (EBinOp "+" (EVar "start") (EVar "factBytes"))) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EVar "treeBytes")))) (ELam ((PVar "trees")) (ELet false (PVar "section") (ERecordCreate "WrittenSection" ((fa "wsJoins" (EVar "joins")) (fa "wsFacts" (EVar "facts")) (fa "wsTrees" (EIf (EBinOp "<" (EVar "treeBytes") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "trees")))) (fa "wsHigh" (EVar "high")))) (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "start") (EVar "factBytes")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EVar "treeBytes")))) (ERecordUpdate (EVar "run") ((fa "prWritten" (EApp (EApp (EMethodRef "map") (ELam ((PVar "written")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "written"))) (EListLit (EVar "section")))) (EVar "written")))) (EFieldAccess (EVar "run") "prWritten")))))))))))))))))) (arm (PList (PLit (LString "carried")) (PVar "path") (PVar "b")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stringToInt") (EVar "b"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bytesFrom") (EVar "start")) (EVar "bytes"))) (ELam ((PVar "block")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "start") (EVar "bytes"))) (ERecordUpdate (EVar "run") ((fa "prCarried" (EBinOp "++" (EFieldAccess (EVar "run") "prCarried") (EListLit (ETuple (EVar "path") (EVar "block"))))))))))))) (arm PWild () (EVar "None"))))))))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "lineFrom") (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "head") (PVar "start")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "head") (arm (PList (PLit (LString "mdk-drive-1")) (PVar "h")) () (EApp (EVar "stringToInt") (EVar "h"))) (arm PWild () (EVar "None")))) (ELam ((PVar "high")) (EApp (EApp (EVar "go") (EVar "start")) (ERecordCreate "ProfileRun" ((fa "prJoins" (EVar "joins")) (fa "prInterfaces" (EListLit)) (fa "prWritten" (EApp (EVar "Some") (EVar "omEmpty"))) (fa "prErrors" (EListLit)) (fa "prCarried" (EListLit)) (fa "prHigh" (EVar "high"))))))))))))))
(DTypeSig false "completeUnblocked" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "Option") (TyCon "TargetProfile")) (TyFun (TyCon "ProfileRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProfileRun")))))))))
(DFunDef false "completeUnblocked" ((PVar "inputs") (PVar "root") (PVar "mods") (PVar "profile") (PVar "run")) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "run") "prErrors")) (EApp (EVar "Ok") (EVar "run")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "blocked") (EApp (EApp (EVar "taintedIds") (EVar "mods")) (EVar "run"))) (DoLet false false (PVar "trees") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "mi")) (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mi")) (EApp (EVar "isSome") (EFieldAccess (EVar "mi") "miTrees")))) (EFieldAccess (EVar "run") "prInterfaces")))) (EVar "omEmpty"))) (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "blocked")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "trees")))))) (EVar "mods"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "missing")) (EApp (EVar "Ok") (EVar "run")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "withProbe") (EVar "root")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "missing"))) (ELam ((PVar "probe")) (EApp (EApp (EApp (EVar "driveModules") (EVar "inputs")) (EVar "probe")) (EVar "profile"))))) (ELam ((PVar "recovered")) (ELet false (PVar "replaced") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "missing"))) (EVar "omEmpty")) (EApp (EVar "Ok") (ERecordUpdate (EVar "run") ((fa "prInterfaces" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mi")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "replaced")))) (EFieldAccess (EVar "recovered") "prInterfaces")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mi")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EVar "replaced"))))) (EFieldAccess (EVar "run") "prInterfaces")))) (fa "prErrors" (EBinOp "++" (EFieldAccess (EVar "run") "prErrors") (EFieldAccess (EVar "recovered") "prErrors"))) (fa "prCarried" (EBinOp "++" (EFieldAccess (EVar "recovered") "prCarried") (EFieldAccess (EVar "run") "prCarried"))) (fa "prHigh" (EApp (EApp (EMethodRef "max") (EFieldAccess (EVar "run") "prHigh")) (EFieldAccess (EVar "recovered") "prHigh")))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "writeModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKey"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "writeModule" ((PVar "keys") (PVar "mods") (PVar "runs") (PVar "m")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "m") "lmId")) (EVar "keys")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "reportFailure") (EVar "mods")) (EVar "runs")) (EVar "m"))) (arm (PCon "Some" (PVar "key")) () (EBlock (DoLet false false (PVar "clean") (EApp (EApp (EApp (EVar "cleanSections") (EVar "mods")) (EVar "runs")) (EVar "m"))) (DoLet false false (PVar "sections") (EApp (EApp (EVar "mergedSections") (EVar "sameFacts")) (EVar "clean"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "sections")) (EApp (EApp (EApp (EVar "reportFailure") (EVar "mods")) (EVar "runs")) (EVar "m")) (EBlock (DoLet false false (PVar "target") (EApp (EVar "moduleInterfacePath") (EFieldAccess (EVar "m") "lmPath"))) (DoLet false false (PVar "facts") (ETuple (EVar "target") (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileOf") (EVar "factsFileCodec")) (EVar "key")) (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "max")) (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "wsHigh"))) (EVar "sections")))) (EApp (EApp (EApp (EVar "cleanCarried") (EVar "mods")) (EVar "runs")) (EVar "m"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "wsJoins") (EFieldAccess (EVar "s") "wsFacts")))) (EVar "sections"))))) (DoLet false false (PVar "trees") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "payload")) (ETuple (EFieldAccess (EVar "s") "wsJoins") (EVar "payload")))) (EFieldAccess (EVar "s") "wsTrees")))) (EApp (EApp (EVar "mergedSections") (EVar "sameFactsAndTrees")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "isSome") (EFieldAccess (EVar "s") "wsTrees")))) (EVar "clean"))))) (DoLet false false (PVar "syntax") (ETuple (EApp (EVar "declsPath") (EFieldAccess (EVar "m") "lmPath")) (EApp (EApp (EVar "savedSyntaxFile") (EApp (EApp (EApp (EVar "moduleDeclsKey") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "key") "fkSource")) (EFieldAccess (EVar "key") "fkCompiler"))) (EApp (EVar "parseLocated") (EFieldAccess (EVar "m") "lmSource"))))) (DoLet false false (PVar "files") (EIf (EApp (EMethodRef "isEmpty") (EVar "trees")) (EListLit (EVar "facts") (EVar "syntax")) (EListLit (EVar "facts") (ETuple (EApp (EVar "elabPath") (EFieldAccess (EVar "m") "lmPath")) (EApp (EApp (EApp (EApp (EApp (EVar "encodeModuleFileOf") (EApp (EVar "treeFileCodec") (EApp (EVar "snd") (EVar "facts")))) (EVar "key")) (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "max")) (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prHigh"))) (EVar "runs")))) (ELit (LString ""))) (EVar "trees"))) (EVar "syntax")))) (DoExpr (EMatch (EApp (EVar "writeAllAtomically") (EVar "files")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface write: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "f")))) (ELit (LString "")))))) (EVar "files"))) (DoExpr (EVar "True")))))))))))))
(DTypeSig false "reportFailure" (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyFun (TyApp (TyCon "List") (TyCon "ProfileRun")) (TyFun (TyCon "LoadedModule") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "reportFailure" ((PVar "mods") (PVar "runs") (PVar "m")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EApp (EApp (EApp (EVar "failureLines") (EVar "mods")) (EVar "runs")) (EVar "m")))) (DoExpr (EVar "False"))))
(DTypeSig false "joinView" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "joinView" ((PVar "j")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "renderAtom")) (EVar "j"))))
(DTypeSig false "sectionLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "InterfaceSection") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sectionLines" ((PVar "n") (PVar "total") (PVar "s")) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "section ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EBinOp "++" (EBinOp "++" (ELit (LString "  join ")) (EApp (EVar "$core.display") (EApp (EVar "joinView") (EVar "j")))) (ELit (LString ""))))) (EFieldAccess (EVar "s") "isJoins"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  row ")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "row")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EApp (EVar "snd") (EVar "row"))))) (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "s") "isInterface") "piCore"))))
(DTypeSig false "showHeaderLines" (TyFun (TyCon "InterfaceKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "showHeaderLines" ((PVar "key") (PVar "middle") (PVar "digest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "format ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "ikFormat"))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "source ")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "s")))) (ELit (LString " sha256 "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "s")))) (ELit (LString ""))))) (EFieldAccess (EVar "key") "ikSources"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "compiler ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "ikCompiler"))) (ELit (LString ""))))) (EVar "middle")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "digest ")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))))
(DTypeSig false "showLines" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInterfaceFile") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "showLines" ((PVar "digest") (PVar "f")) (EBlock (DoLet false false (PVar "total") (EApp (EMethodRef "length") (EFieldAccess (EVar "f") "ifSections"))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "showHeaderLines") (EFieldAccess (EVar "f") "ifKey")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "sections ")) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString ""))))) (EVar "digest")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "sectionLines") (EApp (EVar "fst") (EVar "p"))) (EVar "total")) (EApp (EVar "snd") (EVar "p"))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 1)) (EVar "total") true)) (EFieldAccess (EVar "f") "ifSections")))))))
(DTypeSig false "showCmd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "showCmd" ((PVar "path")) (EIf (EApp (EApp (EVar "S.endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` is a source file; show takes the `.mdki`, `.mdke` or `.mdkd` that `medaka interface write` wrote beside it (`"))) (EApp (EVar "$core.display") (EApp (EVar "interfacePath") (EVar "path")))) (ELit (LString "`, `"))) (EApp (EVar "$core.display") (EApp (EVar "elabPath") (EVar "path")))) (ELit (LString "`, `"))) (EApp (EVar "$core.display") (EApp (EVar "declsPath") (EVar "path")))) (ELit (LString "`)")))) (EIf (EApp (EApp (EVar "S.endsWith") (ELit (LString ".mdke"))) (EVar "path")) (EApp (EVar "showElabFile") (EVar "path")) (EIf (EApp (EApp (EVar "S.endsWith") (ELit (LString ".mdkd"))) (EVar "path")) (EApp (EVar "showDeclsFile") (EVar "path")) (EIf (EVar "otherwise") (EApp (EVar "showFile") (EVar "path")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "showDeclsLines" (TyFun (TyCon "String") (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeDecls") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "showDeclsLines" ((PVar "digest") (PVar "key") (PVar "pd")) (EApp (EApp (EApp (EVar "showHeaderLines") (EVar "key")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "runtime decls ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptDecls")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "core decls ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptDecls")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "binders ")) (EApp (EVar "$core.display") (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBinders") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBinders")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "Nr ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBinders"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "B0r ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBase"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "Nc ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBinders"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "B0c ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBase"))) (ELit (LString ""))))) (EVar "digest")))
(DTypeSig false "showDeclsFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "showDeclsFile" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "cannotReadInterface") (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "text")) ((GBool (EApp (EApp (EVar "S.startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "moduleDeclsTag"))) (ELit (LString " ")))) (EVar "text")))) (EMatch (EApp (EApp (EVar "readModuleDecls") (EVar "noGate")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderModuleDeclsFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "decls"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "showHeaderLines") (EVar "key")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "decls ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "decls")))) (ELit (LString ""))))) (EApp (EVar "framedDigestOf") (EVar "text")))))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readDeclsFile") (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderDeclsFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "pd"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "showDeclsLines") (EApp (EVar "framedDigestOf") (EVar "text"))) (EVar "key")) (EVar "pd")))))))))
(DTypeSig false "showElabLines" (TyFun (TyCon "String") (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeElab") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "showElabLines" ((PVar "digest") (PVar "key") (PVar "pe")) (EApp (EApp (EApp (EVar "showHeaderLines") (EVar "key")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "decls ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "pe") "peDecls")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "evidence ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "pe") "peEvidence")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "binder rows ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "pe") "peBinders")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "K ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pe") "peEvCounter"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "L ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pe") "peLocalCounter"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "N ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pe") "peBinderCount"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "B0 ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pe") "peBinderBase"))) (ELit (LString ""))))) (EVar "digest")))
(DTypeSig false "showElabFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "showElabFile" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "cannotReadInterface") (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "text")) ((GBool (EApp (EApp (EVar "S.startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "treeFileTag"))) (ELit (LString " ")))) (EVar "text")))) (EBlock (DoLet false false (PVar "companion") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.take") (EBinOp "-" (EApp (EVar "S.length") (EVar "path")) (ELit (LInt 1)))) (EVar "path")))) (ELit (LString "i")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "companion")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "cannotReadInterface") (EVar "companion")) (EVar "e"))) (arm (PCon "Ok" (PVar "facts")) () (EApp (EApp (EApp (EVar "showModuleFile") (EApp (EVar "treeFileCodec") (EVar "facts"))) (EVar "path")) (EVar "text"))))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readElabFile") (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderElabFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "pe"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "showElabLines") (EApp (EVar "framedDigestOf") (EVar "text"))) (EVar "key")) (EVar "pe")))))))))
(DTypeSig false "showFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "showFile" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "cannotReadInterface") (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "text")) () (EIf (EApp (EVar "isModuleFile") (EVar "text")) (EApp (EApp (EApp (EVar "showModuleFile") (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader"))) (EVar "path")) (EVar "text")) (EMatch (EApp (EVar "readInterface") (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "f") (PVar "digest"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "showLines") (EVar "digest")) (EVar "f"))))))))))
(DTypeSig false "moduleShowLines" (TyFun (TyCon "String") (TyFun (TyCon "FileKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleShowLines" ((PVar "digest") (PVar "key") (PVar "high") (PVar "sections")) (EBlock (DoLet false false (PVar "total") (EApp (EMethodRef "length") (EVar "sections"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "format ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkFormat"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "module ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkModule"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "source sha256 ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkSource"))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "i")))) (ELit (LString " sha256 "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "i")))) (ELit (LString ""))))) (EFieldAccess (EVar "key") "fkImports"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "prelude sha256 ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (EFieldAccess (EVar "key") "fkPrelude"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "compiler ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "key") "fkCompiler"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "high-water ")) (EApp (EVar "$core.display") (EVar "high"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "sections ")) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "digest ")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "moduleSectionLines") (EApp (EVar "fst") (EVar "p"))) (EVar "total")) (EApp (EVar "snd") (EVar "p"))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 1)) (EVar "total") true)) (EVar "sections")))))))
(DTypeSig false "moduleSectionLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ModuleSection") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "moduleSectionLines" ((PVar "n") (PVar "total") (PVar "s")) (EBlock (DoLet false false (PVar "mi") (EFieldAccess (EVar "s") "msInterface")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "section ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EBinOp "++" (EBinOp "++" (ELit (LString "  join ")) (EApp (EVar "$core.display") (EApp (EVar "joinView") (EVar "j")))) (ELit (LString ""))))) (EFieldAccess (EVar "s") "msJoins"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  exports ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "mi") "miExports")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  data types ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "mi") "miDataCtors")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  binders ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "mi") "miBinders")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  method grants ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "mi") "miMethodGrants")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  sticky diagnostics ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "mi") "miSticky")))) (ELit (LString ""))))) (EMatch (EFieldAccess (EVar "mi") "miTrees") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "trees")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  marked declarations ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "trees") "mtMarked")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  evidence cells ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "trees") "mtEvidence")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  grant occurrences ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "trees") "mtGrantOccs")))) (ELit (LString ""))))))))))
(DTypeSig false "showModuleFile" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "showModuleFile" ((PVar "codec") (PVar "path") (PVar "text")) (EMatch (EApp (EApp (EVar "readModuleFileKeyWith") (EVar "codec")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "key")) () (EBlock (DoLet false false (PVar "receiver") (ERecordCreate "ModuleKey" ((fa "mkModule" (EFieldAccess (EVar "key") "fkModule")) (fa "mkSource" (ELit (LString ""))) (fa "mkImports" (EListLit)) (fa "mkGraph" (ELit (LString "")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "decodeModuleFileGatedWith") (EVar "codec")) (ELam (PWild) (EVar "None"))) (EVar "receiver")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface show: `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "renderFault") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "high") (PVar "sections"))) () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EApp (EApp (EVar "moduleShowLines") (EApp (EVar "framedDigestOf") (EVar "text"))) (EVar "key")) (EVar "high")) (EVar "sections")))))))))))
(DData Public "Verdict" () ((variant "Fresh" (ConPos)) (variant "Stale" (ConPos (TyCon "String"))) (variant "Missing" (ConPos))) ())
(DTypeSig false "verdictText" (TyFun (TyCon "Verdict") (TyCon "String")))
(DFunDef false "verdictText" ((PCon "Fresh")) (ELit (LString "fresh")))
(DFunDef false "verdictText" ((PCon "Stale" (PVar "component"))) (EBinOp "++" (EBinOp "++" (ELit (LString "stale: ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ""))))
(DFunDef false "verdictText" ((PCon "Missing")) (ELit (LString "missing")))
(DTypeSig false "gateOf" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")) (TyEffect ("IO") None (TyCon "KeyGate")))))
(DFunDef false "gateOf" ((PVar "modulePath") (PVar "shape")) (EMatch (ETuple (EApp (EVar "readFile") (EApp (EVar "runtimePathOf") (EVar "modulePath"))) (EApp (EVar "readFile") (EVar "modulePath"))) (arm (PTuple (PCon "Ok" (PVar "runtimeSrc")) (PCon "Ok" (PVar "coreSrc"))) () (EBlock (DoLet false false (PVar "current") (EApp (EVar "shape") (EApp (EApp (EVar "preludeInterfaceKey") (EApp (EVar "baseName") (EVar "modulePath"))) (EApp (EApp (EApp (EVar "inputsOf") (EVar "modulePath")) (EVar "runtimeSrc")) (EVar "coreSrc"))))) (DoExpr (ELam ((PVar "stored")) (EApp (EApp (EVar "keysMatch") (EVar "stored")) (EVar "current")))))) (arm PWild () (ELam (PWild) (EApp (EVar "Some") (ELit (LString "sources")))))))
(DTypeSig false "interfaceVerdictOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Verdict"))))
(DFunDef false "interfaceVerdictOf" ((PVar "modulePath")) (EMatch (EApp (EVar "readFile") (EApp (EVar "interfacePath") (EVar "modulePath"))) (arm (PCon "Err" PWild) () (EVar "Missing")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readInterfaceGated") (EApp (EApp (EVar "gateOf") (EVar "modulePath")) (ELam ((PVar "k")) (EVar "k")))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Stale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" PWild) () (EVar "Fresh"))))))
(DTypeSig false "elabVerdictOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Verdict"))))
(DFunDef false "elabVerdictOf" ((PVar "modulePath")) (EMatch (EApp (EVar "readFile") (EApp (EVar "elabPath") (EVar "modulePath"))) (arm (PCon "Err" PWild) () (EVar "Missing")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readElabFileGated") (EApp (EApp (EVar "gateOf") (EVar "modulePath")) (EVar "elabKeyOf"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Stale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" PWild) () (EVar "Fresh"))))))
(DTypeSig false "declsVerdictOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Verdict"))))
(DFunDef false "declsVerdictOf" ((PVar "modulePath")) (EMatch (EApp (EVar "readFile") (EApp (EVar "declsPath") (EVar "modulePath"))) (arm (PCon "Err" PWild) () (EVar "Missing")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readDeclsFramedGated") (EApp (EApp (EVar "gateOf") (EVar "modulePath")) (EVar "declsKeyOf"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Stale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" (PTuple PWild (PVar "covered"))) () (EMatch (EApp (EVar "acceptedDeclsBody") (EVar "covered")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Stale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" PWild) () (EVar "Fresh"))))))))
(DTypeSig false "verdictOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Verdict"))))
(DFunDef false "verdictOf" ((PVar "modulePath")) (EMatch (EApp (EVar "interfaceVerdictOf") (EVar "modulePath")) (arm (PCon "Fresh") () (EMatch (EApp (EVar "elabVerdictOf") (EVar "modulePath")) (arm (PCon "Fresh") () (EMatch (EApp (EVar "declsVerdictOf") (EVar "modulePath")) (arm (PCon "Fresh") () (EVar "Fresh")) (arm (PCon "Missing") () (EApp (EVar "Stale") (ELit (LString "declarations (.mdkd) missing")))) (arm (PCon "Stale" (PVar "component")) () (EApp (EVar "Stale") (EBinOp "++" (EBinOp "++" (ELit (LString "declarations (.mdkd) ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ""))))))) (arm (PCon "Missing") () (EApp (EVar "Stale") (ELit (LString "elaborated trees (.mdke) missing")))) (arm (PCon "Stale" (PVar "component")) () (EApp (EVar "Stale") (EBinOp "++" (EBinOp "++" (ELit (LString "elaborated trees (.mdke) ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ""))))))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "verdictOfModule" (TyFun (TyCon "FileVerdict") (TyCon "Verdict")))
(DFunDef false "verdictOfModule" ((PCon "FileMissing")) (EVar "Missing"))
(DFunDef false "verdictOfModule" ((PCon "FileStale" (PVar "component"))) (EApp (EVar "Stale") (EVar "component")))
(DFunDef false "verdictOfModule" (PWild) (EVar "Fresh"))
(DTypeSig false "verdictsOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Verdict")))))))
(DFunDef false "verdictsOf" ((PVar "paths")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isCore") (EVar "p"))))) (EVar "paths"))) (DoExpr (EMatch (EVar "others") (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EVar "verdictOf") (EVar "p"))))) (EVar "paths")))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "rootOfAll") (EVar "others"))) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime.mdk")))))) (ELam ((PVar "runtimeSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk")))))) (ELam ((PVar "coreSrc")) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "inputsOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "core.mdk")))) (EVar "runtimeSrc")) (EVar "coreSrc")) (ELet false (PVar "moduleVerdicts") (EApp (EApp (EApp (EVar "moduleFileVerdicts") (EVar "inputs")) (EVar "root")) (EVar "others")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EIf (EApp (EVar "isCore") (EVar "p")) (ETuple (EVar "p") (EApp (EVar "verdictOf") (EVar "p"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "moduleVerdicts")) (arm (PCon "Some" (PVar "v")) () (ETuple (EVar "p") (EApp (EVar "verdictOfModule") (EVar "v")))) (arm (PCon "None") () (ETuple (EVar "p") (EVar "Missing"))))))) (EVar "paths"))))))))))))))))
(DTypeSig false "verifyCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "verifyCmd" ((PVar "paths")) (EMatch (EApp (EVar "verdictsOf") (EVar "paths")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface verify: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "verdicts")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "v")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "verdictLine") (EVar "paths")) (EVar "v"))))) (EVar "verdicts"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "v")) (EApp (EVar "isFresh") (EApp (EVar "snd") (EVar "v"))))) (EVar "verdicts")) (ELit LUnit) (EApp (EVar "stageExit") (ELit (LInt 1)))))))))
(DTypeSig false "verdictLine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "Verdict")) (TyCon "String"))))
(DFunDef false "verdictLine" ((PList PWild) (PTuple PWild (PVar "verdict"))) (EApp (EVar "verdictText") (EVar "verdict")))
(DFunDef false "verdictLine" (PWild (PTuple (PVar "path") (PVar "verdict"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "verdictText") (EVar "verdict")))) (ELit (LString ""))))
(DTypeSig false "isFresh" (TyFun (TyCon "Verdict") (TyCon "Bool")))
(DFunDef false "isFresh" ((PCon "Fresh")) (EVar "True"))
(DFunDef false "isFresh" (PWild) (EVar "False"))
(DTypeSig false "printHelp" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printHelp" (PWild) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "interfaceHelpText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DTypeSig false "withArgs" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Args") (TyEffect ("IO") (Some "e") (TyCon "Unit"))) (TyEffect ("IO") (Some "e") (TyCon "Unit"))))))
(DFunDef false "withArgs" ((PVar "sp") (PVar "argv") (PVar "run")) (EMatch (EApp (EApp (EVar "parse") (EVar "sp")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "failWith") (EVar "m"))) (arm (PCon "Ok" (PVar "a")) () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--help"))) (EVar "a")) (EApp (EVar "printHelp") (ELit LUnit)) (EApp (EVar "run") (EVar "a"))))))
(DTypeSig false "oneModule" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "oneModule" ((PVar "sp") (PVar "argv") (PVar "run")) (EApp (EApp (EApp (EVar "withArgs") (EVar "sp")) (EVar "argv")) (ELam ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList (PVar "path")) () (EApp (EVar "run") (EVar "path"))) (arm (PList) () (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "usage: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sp") "verb"))) (ELit (LString " <path>"))))) (arm (PCons PWild (PCons (PVar "extra") PWild)) () (EApp (EVar "failWith") (EApp (EApp (EVar "unknownFlagMessage") (EVar "sp")) (EVar "extra"))))))))
(DTypeSig false "verifyArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "verifyArgs" ((PVar "argv")) (EApp (EApp (EApp (EVar "withArgs") (EVar "verifySpec")) (EVar "argv")) (ELam ((PVar "a")) (EMatch (EApp (EApp (EVar "askedModules") (EVar "verifySpec")) (EVar "a")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EVar "e"))) (arm (PCon "Ok" (PVar "paths")) () (EApp (EVar "verifyCmd") (EVar "paths")))))))
(DTypeSig false "askedModules" (TyFun (TyCon "ArgSpec") (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "askedModules" ((PVar "sp") (PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flag") (ELit (LString "--stdlib"))) (EVar "a")) (EFieldAccess (EVar "a") "positionals")) (arm (PTuple (PCon "True") (PList)) () (EApp (EVar "Ok") (EApp (EVar "stdlibModulePaths") (EBinOp "++" (EApp (EVar "installedRoot") (ELit LUnit)) (ELit (LString "/stdlib")))))) (arm (PTuple (PCon "True") (PCons (PVar "extra") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sp") "verb"))) (ELit (LString ": `--stdlib` takes no module, got `"))) (EApp (EVar "$core.display") (EVar "extra"))) (ELit (LString "`"))))) (arm (PTuple (PCon "False") (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "usage: medaka ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sp") "verb"))) (ELit (LString " (<module.mdk>... | --stdlib)"))))) (arm (PTuple (PCon "False") (PVar "paths")) () (EApp (EVar "Ok") (EVar "paths")))))
(DTypeSig false "writeArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "writeArgs" ((PVar "argv")) (EApp (EApp (EApp (EVar "withArgs") (EVar "writeSpec")) (EVar "argv")) (ELam ((PVar "a")) (EMatch (EApp (EApp (EVar "askedModules") (EVar "writeSpec")) (EVar "a")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failWith") (EVar "e"))) (arm (PCon "Ok" (PVar "paths")) () (EBlock (DoLet false false (PVar "targets") (EApp (EApp (EVar "flagValues") (ELit (LString "--target"))) (EVar "a"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EVar "writeCmd") (EVar "p")) (EVar "targets")))) (EApp (EApp (EMethodRef "filter") (EVar "isCore")) (EVar "paths")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isCore") (EVar "p"))))) (EVar "paths")) (arm (PList) () (ELit LUnit)) (arm (PVar "others") () (EApp (EApp (EVar "writeModules") (EVar "others")) (EVar "targets")))))))))))
(DTypeSig true "runInterfaceCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runInterfaceCmd" ((PList)) (EApp (EVar "failWith") (ELit (LString "usage: medaka interface write|verify (<module.mdk>... | --stdlib), medaka interface show <file.mdki>"))))
(DFunDef false "runInterfaceCmd" ((PCons (PLit (LString "write")) (PVar "rest"))) (EApp (EVar "writeArgs") (EVar "rest")))
(DFunDef false "runInterfaceCmd" ((PCons (PLit (LString "show")) (PVar "rest"))) (EApp (EApp (EApp (EVar "oneModule") (EApp (EVar "plainSpec") (ELit (LString "interface show")))) (EVar "rest")) (EVar "showCmd")))
(DFunDef false "runInterfaceCmd" ((PCons (PLit (LString "verify")) (PVar "rest"))) (EApp (EVar "verifyArgs") (EVar "rest")))
(DFunDef false "runInterfaceCmd" ((PCons (PVar "sub") PWild)) (EApp (EVar "failWith") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka interface: unknown subcommand '")) (EApp (EVar "$core.display") (EMethodRef "sub"))) (ELit (LString "' (expected: write, show, verify)")))))
