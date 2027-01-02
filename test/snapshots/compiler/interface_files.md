# META
source_lines=1871
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/interface_files.mdk: which interface files a process reads for
-- its stdlib modules, their verdicts and stale lines, and the caches they seed.

import types.tc_decls_types.{populateEffectDomainsGraph}
import types.tc_state.{probeGraphCtx, raiseHighWaterTo, reserveModuleEvidence}
import types.tc_drive.{DriveInputs(..)}
import list.{take, zip, reverse, last}
import string as S
import support.path.{joinPath, dirOf, stripMdk, hostTextAt, canonicalOrSelf}
import support.ordmap.{
  OrdMap, omEmpty, omLookup, omInsert, omHasKey, omFromNames, omFromPairs,
  omKeys, omDelete
}
import support.util.{
  lookupAssoc, envOr, dedup, joinNl, joinWith, initList, anyList
}
import driver.load_records.{
  LoadedDecls(..), idAndDecls, loadedSourceOf, loadedSourceDigest
}
import driver.loader.{
  ModuleParser, JudgedLoad(..), loadProgramFilesLocatedCachedSourcesJudgedE
}
import driver.load_error.{loadErrorMessage}
import driver.missing_module.{availableModuleIds}
import io.{runCommandOk}
import frontend.visibility.{declUseIds, exportedValueNames, useModuleIds}
import types.effect_rows.{Atom}
import types.module_interface.{
  FileKey(..), ModuleKey(..), ModuleInterface(..), ModuleTrees(..),
  fileKeysFromDigests, moduleInterfaceIdentity, moduleSourceKey,
  seedModuleInterfaces, forgetModuleInterfaces, moduleKeyText, fileKeyText
}
import types.module_interface_sexp.{
  moduleFormatVersion, keyDifference, ModuleFileCodec(..), ModuleSection(..),
  factsFileCodec, factsFileCodecReading, factsSectionReader, fullSectionReader,
  decodeModuleSectionCarriedWith, decodeModuleFileGatedWith,
  readModuleFileKeyWith
}
import types.module_tree_ids.{relocateTreeInterface}
import types.module_tree_sexp.{treeFileCodec}
import types.target_profile.{selectedProfile}
import types.typecheck.{driveInputsFor, ioJoinAtoms}
import frontend.desugar_cache.{
  desugaredPrelude, preludeGeneration, registerPreludeDecls
}
import frontend.desugar.{reserveBinderOrdinals}
import frontend.ast.{Decl, noBinderId, unminted}
import frontend.parser.{ParseError, parseLocatedResult}
import types.invocation_basis.{captureModulesOf}
import types.serve_policy.{
  fileServable, headedModules, symbolSharers, ServedLibraries(..)
}
import frontend.decl_heads.{declHeads, hasHeadBody, moduleHeads}
import frontend.observed_decls.{observedDecls, observedRead, observedText}
import driver.main_autoprint.{isDriverPin}
import types.publish.{TcDiag}
import support.sexp_value.{SExp(..), parseSExp, renderSExp}
import types.interface_frame.{InterfaceFault(..), KeyGate, sha256Hex}
import types.interface_sexp.{
  InterfaceSection, readInterfaceGated, readInterfaceKey, cacheOfSections,
  interfaceFormatVersion
}
import types.prelude_interface.{
  InterfaceKey, interfaceKeyOf, keysMatch, seedPreludeInterface, joinKey
}
import types.prelude_elab.{
  PreludeElab, elabKeyOf, readElabFileGated, readElabKeyGated, relocDecls,
  seedPreludeElab, heldPreludeEvCounter, binderSpan, ownedBinderSpan,
  BinderRun(..), mapTreeIds
}
import types.prelude_decls.{
  PreludeDecls(..), PreludeTree(..), acceptedDeclsBody, declsKeyOf,
  SyntaxPart(..), checkModuleParts, encodeModuleDecls, readDeclsFramedGated,
  readModulePart, moduleDeclsGate
}

-- ---- the prelude interface file ----
-- `<stdlib>/core.mdki` (written by `medaka interface write`) holds core's
-- checked interface.  A process that loads it seeds the prelude cache, and its
-- drives skip core's check; any other verdict leaves the drives to check
-- `core.mdk` as they always did.

-- How one of the prelude's side files stands against the two texts and the
-- running compiler's identity.  `FileMissing` is also what a declarations file
-- reads as beside an interface that does not carry the inputs' key.
public export data FileVerdict =
  | FileLoaded
  | FileMissing
  | FileStale String
  | FileDisabled

-- The side files, for the line a stale one is reported by.
public export data SideFile = InterfaceFile | TreesFile | DeclsFile

-- What a prelude interface is read for: the stdlib directory holding
-- `core.mdki`, the two prelude texts, and the running compiler's identity (the
-- native CLI passes `buildFingerprint ()`).
public export data PreludeInputs = PreludeInputs {
  pnStdlibDir : String,
  pnRuntimeSrc : String,
  pnCoreSrc : String,
  pnCompiler : String,
} deriving (Eq)

preludeSourceHashesRef : Ref (List (String, String))
preludeSourceHashesRef = Ref []

-- The SHA-256 of a prelude source, computed once per text per process: a
-- long-lived process must not hash the same text on every request.
export
preludeSourceHash : String -> String
preludeSourceHash src = match lookupAssoc src !preludeSourceHashesRef
  Some h => h
  None =>
    let h = sha256Hex src
    preludeSourceHashesRef := take 4 ((src, h) :: !preludeSourceHashesRef)
    h

-- The key an interface of the core text (named [coreName] beside
-- `runtime.mdk`) is written under by the inputs' compiler.
export
preludeInterfaceKey : String -> PreludeInputs -> InterfaceKey
preludeInterfaceKey coreName inputs =
  interfaceKeyOf
    interfaceFormatVersion
    [
      ("runtime.mdk", preludeSourceHash inputs.pnRuntimeSrc),
      (coreName, preludeSourceHash inputs.pnCoreSrc),
    ]
    inputs.pnCompiler

-- The inputs a prelude is read for by the running binary: the compiler
-- identity is its own build fingerprint.
export
shippedInputs : String -> String -> String -> PreludeInputs
shippedInputs stdlibDir rsrc csrc =
  shippedInputsFor (buildFingerprint ()) stdlibDir rsrc csrc

-- `shippedInputs` for a host whose compiler identity comes from elsewhere than
-- `buildFingerprint` (the playground reads it from a shipped file).
export
shippedInputsFor : String -> String -> String -> String -> PreludeInputs
shippedInputsFor compiler stdlibDir rsrc csrc = PreludeInputs {
  pnStdlibDir = stdlibDir,
  pnRuntimeSrc = rsrc,
  pnCoreSrc = csrc,
  pnCompiler = compiler,
}

-- The stale component a file that does not decode names: its format version
-- when that is what was refused, the key's component when the key was stale,
-- else the file itself.
export
faultComponent : InterfaceFault -> String
faultComponent (WrongFormat _) = "format"
faultComponent (Malformed _) = "file"
faultComponent (StaleKey component) = component

-- Whether `MEDAKA_NO_INTERFACE` is set to anything: no interface file is read.
export
interfacesDisabled : Unit -> <IO> Bool
interfacesDisabled _ = envOr "MEDAKA_NO_INTERFACE" "" /= ""

-- How `<stdlibDir>/[file]` stands against [inputs], with what [read] decodes
-- from it when it is fresh.  [read] decodes the text once the gate it is given
-- finds the header's key fresh, so a stale file never has its body decoded;
-- [keyOf] takes that kind of file's key off the interface's, and [absent] is
-- the verdict of a file that cannot be read.  `MEDAKA_NO_INTERFACE` set to
-- anything disables every one of them.
verdictOfFile : String ->
  FileVerdict ->
  (InterfaceKey -> InterfaceKey) ->
  (KeyGate -> String -> Result InterfaceFault a) ->
  PreludeInputs ->
  <IO> (FileVerdict, Option a)
verdictOfFile file absent keyOf read inputs
  | interfacesDisabled () = (FileDisabled, None)
  | otherwise = match readFile (joinPath inputs.pnStdlibDir file)
    Err _ => (absent, None)
    Ok text =>
      match (read
        (freshKey (keyOf (preludeInterfaceKey "core.mdk" inputs)) inputs)
        text)
        Err fault => (FileStale (faultComponent fault), None)
        Ok value => (FileLoaded, Some value)

-- The component a header's [key] differs from [expected] in, if it does; a
-- compiler identity missing on either side is never fresh.
freshKey : InterfaceKey -> PreludeInputs -> KeyGate
freshKey expected inputs key
  | inputs.pnCompiler == "" || key.ikCompiler == "" = Some otherCompiler
  | otherwise = keysMatch key expected

-- How `<stdlibDir>/core.mdki` stands against [inputs].
export
readPreludeInterface : PreludeInputs -> <IO> FileVerdict
readPreludeInterface inputs = fst (interfaceSections inputs)

interfaceSections : PreludeInputs ->
  <IO> (FileVerdict, Option (List InterfaceSection))
interfaceSections inputs =
  verdictOfFile
    "core.mdki"
    FileMissing
    (key => key)
    (gate text =>
      map (fr => (fst fr).ifSections) (readInterfaceGated gate text))
    inputs

-- The verdict of this process's last load, with the inputs it was read for.
preludeVerdictRef : Ref (Option (PreludeInputs, FileVerdict))
preludeVerdictRef = Ref None

-- `readPreludeInterface`, once per process per input, seeding the prelude
-- cache on a load under the generation the desugar cache gives the two texts.
export
loadPreludeInterface : PreludeInputs -> <IO> FileVerdict
loadPreludeInterface inputs = match !preludeVerdictRef
  Some (seen, verdict) if seen == inputs => verdict
  _ =>
    let (verdict, sections) = interfaceSections inputs
    let _ = match sections
      Some found =>
        seedPreludeInterface
          (preludeGeneration inputs.pnRuntimeSrc inputs.pnCoreSrc)
          (cacheOfSections found)
      None => ()
    preludeVerdictRef := Some (inputs, verdict)
    verdict

-- The one line a verb prints for [verdict] of [file], if any.
export
staleLine : SideFile -> FileVerdict -> Option String
staleLine InterfaceFile (FileStale component) =
  Some "prelude interface stale: checking stdlib/core.mdk (\{component})"
staleLine TreesFile (FileStale component) =
  Some "prelude trees stale: elaborating stdlib/core.mdk (\{component})"
staleLine DeclsFile (FileStale component) =
  Some "prelude decls stale: parsing stdlib/core.mdk (\{component})"
staleLine _ _ = None

-- The interface's line for this process's last load.
export
lastPreludeStaleLine : Unit -> Option String
lastPreludeStaleLine _ = do
  (_, verdict) <- !preludeVerdictRef
  staleLine InterfaceFile verdict

-- ---- the prelude's desugared declarations ----
-- `<stdlib>/core.mdkd`, written beside `core.mdki` by the same `medaka interface
-- write`, holds both texts' desugared declarations.  A process that finds it
-- fresh beside a `core.mdki` whose header is fresh parses neither text: the
-- desugar memo holds a decoder per text, run on that text's first demand.  The
-- key is read off the two headers against the source hashes, never through a
-- desugar, so the generation every prelude cache keys by is the decoded one.

-- How `<stdlibDir>/core.mdkd` stands against [inputs], with the bytes its digest
-- covers when it is fresh.  Beside a `core.mdki` whose header does not carry
-- [inputs]' key there is nothing to report: the interface's own verdict covers it.
readPreludeDecls : PreludeInputs -> <IO> (FileVerdict, Option String)
readPreludeDecls inputs
  | interfacesDisabled () = (FileDisabled, None)
  | not (interfaceHeaderFresh inputs) = (FileMissing, None)
  | otherwise =
    verdictOfFile
      "core.mdkd"
      (FileStale "missing")
      declsKeyOf
      (gate text => map snd (readDeclsFramedGated gate text))
      inputs

-- Whether `<stdlibDir>/core.mdki`'s header line carries the key [inputs] expect.
interfaceHeaderFresh : PreludeInputs -> <IO> Bool
interfaceHeaderFresh inputs
  | inputs.pnCompiler == "" = False
  | otherwise = match readFile (joinPath inputs.pnStdlibDir "core.mdki")
    Err _ => False
    Ok text => match readInterfaceKey text
      Ok key =>
        key.ikCompiler /= ""
          && isNone (keysMatch key (preludeInterfaceKey "core.mdk" inputs))
      Err _ => False

-- The verdict of this process's load of the declarations, with its inputs.  A
-- body that fails to decode on first demand turns it stale.
preludeDeclsRef : Ref (Option (PreludeInputs, FileVerdict))
preludeDeclsRef = Ref None

-- Hand `core.mdkd`'s trees for [inputs] to the desugar memo, once per process
-- per input; whether they were taken.
export
takePreludeDecls : PreludeInputs -> <IO> Bool
takePreludeDecls inputs = match !preludeDeclsRef
  Some (seen, FileLoaded) if seen == inputs => True
  Some (seen, _) if seen == inputs => False
  _ =>
    let (verdict, covered) = readPreludeDecls inputs
    preludeDeclsRef := Some (inputs, verdict)
    match covered
      Some body =>
        holdPreludeDecls inputs body
        True
      None => False

-- One decoder per text over the digest-checked [covered] bytes.  The body is
-- decoded once, on the first demand of either text, and each tree is moved onto
-- the binder counter as it stands at that text's own demand, as a desugar there
-- would have minted it.
holdPreludeDecls : PreludeInputs -> String -> Unit
holdPreludeDecls inputs covered =
  let decoded = Ref None
  let value =
    _ => match decoded.value
      Some pd => pd
      None =>
        let pd = match acceptedDeclsBody covered
          Ok v => Some v
          Err fault =>
            preludeDeclsRef := Some (inputs, FileStale (faultComponent fault))
            None
        decoded := Some pd
        pd
  registerPreludeTree inputs.pnRuntimeSrc (pd => pd.pdRuntime) value
  registerPreludeTree inputs.pnCoreSrc (pd => pd.pdCore) value

-- The decoder of [src]'s declarations: [pick] takes its tree out of what
-- [value] decodes.
registerPreludeTree : String ->
  (PreludeDecls -> PreludeTree) ->
  (Unit -> Option PreludeDecls) ->
  Unit
registerPreludeTree src pick value =
  registerPreludeDecls src (_ => map (pd => placed (pick pd)) (value ()))

-- [tree]'s declarations, whose binder ordinals run from its base, moved onto the
-- next ordinals of the counter.
placed : PreludeTree -> List Decl
placed tree =
  let first = reserveBinderOrdinals tree.ptBinders
  if first == tree.ptBase then
    tree.ptDecls
  else
    relocDecls (first - tree.ptBase) tree.ptDecls

-- The declarations' verdict for [inputs]: this process's load, or for a process
-- that did not load them (a `test` supervisor), the files read now.
export
preludeDeclsVerdict : PreludeInputs -> <IO> FileVerdict
preludeDeclsVerdict inputs = match !preludeDeclsRef
  Some (seen, verdict) if seen == inputs => verdict
  _ => fst (readPreludeDecls inputs)

-- How a verb reports one of the prelude files' stale lines: under MEDAKA_STRICT
-- a stop through [stop]; staged through [staging] when the verb's machine channel
-- is stderr (`run --json`, docs/ops/CLI-CONFORMANCE.md section 4); else one line
-- of prose on stderr.  Files that another compiler wrote are all stale for that one
-- reason, so the first line of prose about it is the only one.
export
reportStaleLine : (String -> <IO> Unit) ->
  Option (String -> Unit) ->
  Option String ->
  <IO> Unit
reportStaleLine _ _ None = ()
reportStaleLine stop staging (Some msg) =
  staleLinesReported := !staleLinesReported + 1
  if envOr "MEDAKA_STRICT" "" /= "" then
    stop msg
  else match staging
    Some stage => stage msg
    None if not (S.contains "(\{otherCompiler})" msg) => ePutStrLn msg
    None =>
      if not !otherCompilerReported then ePutStrLn msg
      otherCompilerReported := True

-- The component of a file's key that names the compiler that wrote it.
otherCompiler : String
otherCompiler = "compiler"

-- Whether a line of prose has said that the files beside the stdlib and this binary
-- are of different compilers.  The warning of a binary older than its sources says it
-- too: a build writes both.
export
otherCompilerReported : Ref Bool
otherCompilerReported = Ref False

-- How many stale lines this process has reported. A run that reported one read
-- a file its binary did not write, so it neither takes nor keeps a cached
-- object (`tools/run_cache`): the line is not among what an entry replays.
export
staleLinesReported : Ref Int
staleLinesReported = Ref 0

-- ---- the prelude's elaborated trees ----
-- `<stdlib>/core.mdke`, written beside `core.mdki` by the same `medaka interface
-- write`, holds core's elaborated, dict-passed trees.  A process that loads it
-- holds them, and a tree-arm drive that also hits the interface skips core's
-- pass; any other verdict leaves the drives to elaborate `core.mdk`.

-- The environment variable an emitter child reads the compiler identity from.
-- The child is built without one, so the `medaka` that spawns it hands over its
-- own: the two are built together, and the files were written by that `medaka`.
export
preludeCompilerEnv : String
preludeCompilerEnv = "MEDAKA_PRELUDE_COMPILER"

-- How `<stdlibDir>/core.mdke` stands against [inputs], with its value when
-- [decode] asks for it.  Without, only the header and the digest are read: a
-- verb whose own process takes no trees reports the verdict and nothing more.
readPreludeTrees : Bool ->
  PreludeInputs ->
  <IO> (FileVerdict, Option PreludeElab)
readPreludeTrees decode inputs =
  let (verdict, value) =
    verdictOfFile
      "core.mdke"
      FileMissing
      elabKeyOf
      (gate text =>
        if decode then
          map (kv => Some (snd kv)) (readElabFileGated gate text)
        else
          map (_ => None) (readElabKeyGated gate text))
      inputs
  let held = optionOr None value
  match verdict
    FileLoaded => withInterface decode inputs held
    _ => (verdict, None)

-- A fresh trees file is only a hit beside an interface that loads: the tree arm
-- joins the trees to the interface's cache, so the loss of either one is the
-- loss of the lever.  The component names the interface file.
withInterface : Bool ->
  PreludeInputs ->
  Option PreludeElab ->
  <IO> (FileVerdict, Option PreludeElab)
withInterface decode inputs value =
  match (if decode then
    loadPreludeInterface inputs
  else
    readPreludeInterface inputs)
    FileLoaded => (FileLoaded, value)
    FileMissing => (FileStale "interface", None)
    FileStale component => (FileStale "interface \{component}", None)
    FileDisabled => (FileDisabled, None)

-- The verdict of this process's load of the trees, with the inputs it was for.
preludeTreesRef : Ref (Option (PreludeInputs, FileVerdict))
preludeTreesRef = Ref None

-- `readPreludeTrees`, once per process per input, holding the trees on a load
-- under the generation the desugar cache gives the two texts.
export
loadPreludeElab : PreludeInputs -> <IO> FileVerdict
loadPreludeElab inputs = match !preludeTreesRef
  Some (seen, verdict) if seen == inputs => verdict
  _ =>
    let (verdict, value) = readPreludeTrees True inputs
    let _ = match value
      Some pe =>
        seedPreludeElab
          (preludeGeneration inputs.pnRuntimeSrc inputs.pnCoreSrc)
          pe
      None => ()
    preludeTreesRef := Some (inputs, verdict)
    verdict

-- Whether this process has made its load of the trees.
export
treesLoaded : Unit -> Bool
treesLoaded () = isSome !preludeTreesRef

-- [inputs] for a drive over [coreDecls], keyed for the tree arm when this
-- process holds the shipped prelude and [coreDecls] are all of core: a drive
-- over a trimmed prelude is not the core the trees were written for.
export
withHeldPrelude : List Decl -> DriveInputs -> DriveInputs
withHeldPrelude coreDecls inputs = match !preludeTreesRef
  Some (held, _) =>
    if length coreDecls == length (desugaredPrelude held.pnCoreSrc) then
      keyedInputs (preludeGeneration held.pnRuntimeSrc held.pnCoreSrc) inputs
    else
      inputs
  None => inputs

keyedInputs : (Int, Int) -> DriveInputs -> DriveInputs
keyedInputs key inputs = { inputs | diPreludeKey = Some key }

-- The verdict alone, for a verb that reports it while its children take the trees.
export
checkPreludeElab : PreludeInputs -> <IO> FileVerdict
checkPreludeElab inputs = fst (readPreludeTrees False inputs)

-- ---- a stdlib module's interface file ----
-- `<module>.mdki` beside a stdlib module other than the prelude holds the
-- module's checked interface under the `FileKey` of its import closure
-- (`types.module_interface`, `types.module_interface_sexp`): the module's id, its
-- source digest, its imports' key digests, the two prelude digests and the
-- compiler.  The key is computed from a load of the module's closure alone.

-- The interface file of the module source at [modulePath].
export
moduleInterfacePath : String -> String
moduleInterfacePath modulePath = modulePath ++ "i"

-- The source of every stdlib module below [root], tests apart: the prelude's
-- `core` and `runtime` first, then the others by module id.  Each has an
-- interface file `moduleInterfacePath` names, and this is the one list of them.
export
stdlibModulePaths : String -> <IO> List String
stdlibModulePaths root =
  map
    (mid => "\{root}/\{S.replaceFirst "." "/" mid}.mdk")
    (["core", "runtime"] ++ availableModuleIds root)

-- The nearest directory at or above the one holding [modulePath] that holds the
-- prelude texts: the stdlib root that module's id is relative to.
export
stdlibRootOf : String -> <IO> Option String
stdlibRootOf modulePath = climbToRoot 8 (dirOf modulePath)

climbToRoot : Int -> String -> <IO> Option String
climbToRoot fuel dir
  | fuel <= 0 || dir == "" || dir == "." = None
  | holdsPrelude dir = Some dir
  | otherwise = climbToRoot (fuel - 1) (dirOf dir)

holdsPrelude : String -> <IO> Bool
holdsPrelude dir = match (
  readFile (joinPath dir "runtime.mdk"),
  readFile (joinPath dir "core.mdk"),
)
  (Ok _, Ok _) => True
  _ => False

-- The module id of [modulePath] under [root]: its path below the root, without
-- the extension, with `.` for `/`.
export
moduleIdUnder : String -> String -> Option String
moduleIdUnder root modulePath =
  let below = "\{root}/"
  if S.startsWith below modulePath then
    Some
      (S.replaceFirst
        "/"
        "."
        (stripMdk (S.drop (S.byteLength below) modulePath)))
  else
    None

-- Only physical library sources can supply saved syntax. A different source
-- key is a parse memo miss, including when a caller supplies an edited buffer.
export
stdlibModuleParser : Bool ->
  (String -> <IO> Unit) ->
  PreludeInputs ->
  <IO> ModuleParser
stdlibModuleParser enabled notice inputs =
  shippedModuleParser notice (if enabled then Some inputs else None)

-- A child with no writer identity and a structured request with no files
-- both use the located source parser.
export
shippedModuleParser : (String -> <IO> Unit) ->
  Option PreludeInputs ->
  <IO> ModuleParser
shippedModuleParser notice inputs =
  let read = partReader (_ => WholePart) notice inputs sourcePart
  path src => map snd (read path src)

-- A module parsed from its source: the whole.
sourcePart : String -> String -> <IO> Result ParseError (SyntaxPart, List Decl)
sourcePart _ src = map (decls => (WholePart, decls)) (parseLocatedResult src)

-- The saved syntax of the parse [decls] under [key].  This is the one writer of
-- the file, so the heads a load reads are the heads `servedHeads` cuts of the
-- whole (`headsBefore`), and the imports are the whole's.
export
savedSyntaxFile : InterfaceKey -> List Decl -> String
savedSyntaxFile key decls =
  encodeModuleDecls key (importsOf decls) (headsOfModule decls) decls

-- `savedSyntaxFile` with an empty whole part, for a keeper whose readers take
-- the heads or the imports and parse the source for the rest (a check's store,
-- `driver.module_store`).
export
savedHeadsFile : InterfaceKey -> List Decl -> String
savedHeadsFile key decls =
  encodeModuleDecls key (importsOf decls) (headsOfModule decls) []

-- A module's heads as a check hands them on and a file keeps them
-- (`frontend.decl_heads.moduleHeads`).
headsOfModule : List Decl -> List Decl
headsOfModule decls = moduleHeads isDriverPin (exportedValueNames decls) decls

importsOf : List Decl -> List Decl
importsOf decls = filter (decl => not (isEmpty (declUseIds decl))) decls

-- What a load that reads parts leaves for the load that may follow it: each
-- module it gave in part and each module it gave whole, by path, with the text
-- it was given for.  What it gave whole is the parser's own result, before the
-- loader rewrites imports per package.
public export data PartLoad = PartLoad {
  plPartial : Ref (OrdMap (String, List Decl)),
  plWhole : Ref (OrdMap (String, List Decl)),
}

export
newPartLoad : Unit -> PartLoad
newPartLoad _ = PartLoad { plPartial = Ref omEmpty, plWhole = Ref omEmpty }

-- The paths of the modules [state]'s loads gave in part.
export
partialPaths : PartLoad -> List String
partialPaths state = omKeys !state.plPartial

-- The heads a keeper other than the stdlib holds of the module at a path with
-- a source text, if it holds them (`driver.module_store.storedHeads`).
export type StoredHeads = String -> String -> <IO> Option (List Decl)

export
noStoredHeads : StoredHeads
noStoredHeads _ _ = None

-- `stdlibModuleParser` for a load that reads [part] of the saved syntax of each
-- stdlib module but the one at [entry], which it reads whole, as it does a
-- module with no fresh saved syntax, from its source.  A load of heads takes
-- those [stored] holds of any other module but the entry.  What it gave is
-- noted in [state].  What the loader itself reads of a module is its imports,
-- which every part holds.
export
stdlibPartParser : SyntaxPart ->
  StoredHeads ->
  String ->
  PartLoad ->
  (String -> <IO> Unit) ->
  PreludeInputs ->
  <IO> ModuleParser
stdlibPartParser part stored entry state notice inputs =
  let entryFile = canonicalOrSelf entry
  let unsaved path src = match part
    HeadsPart if canonicalOrSelf path /= entryFile => match stored path src
      Some heads => Ok (HeadsPart, heads)
      None => sourcePart path src
    _ => sourcePart path src
  let read =
    partReader
      (file => if file == entryFile then WholePart else part)
      notice
      (Some inputs)
      unsaved
  path src => match read path src
    Err e => Err e
    Ok (WholePart, decls) =>
      state.plWhole := omInsert path (src, decls) !state.plWhole
      Ok decls
    Ok (ImportsPart | HeadsPart, decls) =>
      state.plPartial := omInsert path (src, decls) !state.plPartial
      Ok decls

-- The parser of the load that follows a part load, of the same sources
-- (`readAsLoaded`): a module an earlier load gave whole is given again as it
-- was, so the entry and every module with no saved syntax is parsed once; a
-- module given in part is given so again when [keep] holds of its path; and
-- [whole] reads the rest, which are noted as given whole.
export
loadAfter : PartLoad -> (String -> Bool) -> ModuleParser -> ModuleParser
loadAfter state keep whole path src = match omLookup path !state.plWhole
  Some (text, decls) if text == src => Ok decls
  _ => match omLookup path !state.plPartial
    Some (text, decls) if keep path && text == src => Ok decls
    _ =>
      map
        (decls =>
          state.plPartial := omDelete path !state.plPartial
          state.plWhole := omInsert path (src, decls) !state.plWhole
          decls)
        (whole path src)

-- `loadAfter` that keeps no module in part.
export
wholeAfter : PartLoad -> ModuleParser -> ModuleParser
wholeAfter state = loadAfter state (_ => False)

-- [notice], given each line once: a program loaded a second time has each of
-- its stale files noticed by both loads.
export
noticeOnce : (String -> <IO> Unit) -> <IO> (String -> <IO> Unit)
noticeOnce notice =
  let seen = Ref []
  msg =>
    if not (elem msg !seen) then
      seen := msg :: !seen
      notice msg

-- A module's declarations and which part of it they are.
partReader : (String -> SyntaxPart) ->
  (String -> <IO> Unit) ->
  Option PreludeInputs ->
  (String -> String -> <IO> Result ParseError (SyntaxPart, List Decl)) ->
  <IO> (String -> String -> <IO> Result ParseError (SyntaxPart, List Decl))
partReader partOf notice inputs unsaved =
  let enabled = not (interfacesDisabled ())
  match inputs
    Some prelude if enabled
      && prelude.pnCompiler /= "" => match canonicalizePath prelude.pnStdlibDir
      Err _ => unsaved
      Ok root =>
        path src =>
          match savedSyntax partOf notice root prelude.pnCompiler path src
            Some read => Ok read
            None => unsaved path src
    _ => unsaved

savedSyntax : (String -> SyntaxPart) ->
  (String -> <IO> Unit) ->
  String ->
  String ->
  String ->
  String ->
  <IO> Option (SyntaxPart, List Decl)
savedSyntax partOf notice root compiler path src = do
  file <- toOption (canonicalizePath path)
  mid <- moduleIdUnder root file
  if mid == "core" then
    None
  else do
    text <- toOption (readFile (file ++ "d"))
    let part = partOf file
    match (readModulePart
      part
      (moduleDeclsGate mid (loadedSourceDigest path src) compiler)
      text)
      Ok (_, decls) => Some (part, decls)
      Err (StaleKey "sources") => None
      Err (StaleKey component) if component == otherCompiler =>
        notice "stdlib/*.mdkd stale (\{component}): parsing sources"
        None
      Err fault =>
        notice
          "stdlib/\{S.replaceFirst "." "/" mid}.mdkd stale (\{faultComponent fault}): parsing source"
        None

-- One module of a load: its id, path and source text, and the ids it imports
-- directly, each once.
public export data LoadedModule = LoadedModule {
  lmId : String,
  lmPath : String,
  lmSource : String,
  lmImports : List String,
}

-- The program through which the modules [ids] are loaded and checked together
-- imports each one once.
probeText : List String -> String
probeText ids =
  let imports =
    map
      (p => "import \{snd p} as P\{intToString (fst p)}")
      (zip [1..=length ids] ids)
  joinNl (imports ++ ["main = 1 + 2", ""])

-- The entry file of such a program and the roots it loads from, a scratch
-- directory first and the stdlib after it, as a program of its own directory
-- loads.  The directory holds nothing else, so no module of the working
-- directory stands for a stdlib one.
public export data Probe = Probe { pbEntry : String, pbRoots : List String }

-- [body] over the probe of [ids] below [root], the scratch directory removed
-- after it.
export
withProbe : String ->
  List String ->
  (Probe -> <IO | e> a) ->
  <IO | e> Result String a
withProbe root ids body = match runCommandOk "mktemp" ["-d"]
  Err e => Err "cannot make a scratch directory: \{e}"
  Ok (out, _) =>
    let dir = S.trim out
    let entry = joinPath dir "probe.mdk"
    match writeFile entry (probeText ids)
      Err e =>
        bestEffort "the scratch directory is empty" (removeDir dir)
        Err "cannot write `\{entry}`: \{hostTextAt entry e}"
      Ok _ =>
        let result = body Probe { pbEntry = entry, pbRoots = [dir, root] }
        bestEffort
          "the entry is absent only if the body removed it"
          (removeFile entry)
        bestEffort
          "the directory is empty once the entry is removed"
          (removeDir dir)
        Ok result

-- The modules [ids] reach below [root], in load order, each with its source; the
-- probe entry is not among them.
export
loadModuleClosure : String ->
  List String ->
  <IO> Result String (List LoadedModule)
loadModuleClosure root ids = do
  loaded <- withProbe root ids (probe => loadProbe probe)
  loaded

loadProbe : Probe -> <IO> Result String (List LoadedModule)
loadProbe probe =
  let load =
    loadProgramFilesLocatedCachedSourcesJudgedE
      (_ src => parseLocatedResult src)
      (Ref omEmpty)
      (_ => None)
      probe.pbEntry
      probe.pbRoots
  match load.jlResult
    Err e => Err (loadErrorMessage e)
    Ok (mods, _) =>
      traverse
        (loadedFrom load.jlSources)
        (filter (m => m.path /= probe.pbEntry) mods)

loadedFrom : OrdMap String -> LoadedDecls -> Result String LoadedModule
loadedFrom sources (LoadedDecls { modId = mid, path, decls }) =
  match omLookup path sources
    None => Err "the load returned no source for `\{path}`"
    Some src => Ok LoadedModule {
      lmId = mid,
      lmPath = path,
      lmSource = src,
      lmImports = dedup (useModuleIds decls),
    }

-- The file key each of [mods] is written under by the running compiler, in the
-- order of [mods] (a load order), for the prelude texts of [inputs].
export
moduleFileKeys : PreludeInputs -> List LoadedModule -> List FileKey
moduleFileKeys inputs mods =
  fileKeysFromDigests
    sha256Hex
    moduleFormatVersion
    [
      preludeSourceHash inputs.pnRuntimeSrc,
      preludeSourceHash inputs.pnCoreSrc,
    ]
    inputs.pnCompiler
    (map
      (m => (m.lmId, loadedSourceDigest m.lmPath m.lmSource, m.lmImports))
      mods)

-- How the file at [modulePath] stands against [key], the key the module has now.
-- The header alone is read, so a fresh header over a torn body reads as fresh.
export
moduleFileVerdict : FileKey -> String -> <IO> FileVerdict
moduleFileVerdict key modulePath =
  headerVerdict factsFileCodec key (moduleInterfacePath modulePath)

headerVerdict : ModuleFileCodec -> FileKey -> String -> <IO> FileVerdict
headerVerdict codec key path = match readFile path
  Err _ => FileMissing
  Ok text => headerVerdictOf codec key text

headerVerdictOf : ModuleFileCodec -> FileKey -> String -> FileVerdict
headerVerdictOf codec key text = match readModuleFileKeyWith codec text
  Err fault => FileStale (faultComponent fault)
  Ok stored => match keyDifference key stored
    Some component => FileStale component
    None => FileLoaded

-- How each of [modulePaths] (modules below the stdlib [root]) stands now, from
-- one load of their closures.  When that load fails, each path is loaded alone,
-- so one module that does not load leaves only its own file stale in its source.
export
moduleFileVerdicts : PreludeInputs ->
  String ->
  List String ->
  <IO> List (String, FileVerdict)
moduleFileVerdicts inputs root modulePaths =
  match loadedVerdicts inputs root modulePaths
    Some verdicts => verdicts
    None => map (p => (p, aloneVerdict inputs root p)) modulePaths

-- The verdicts of [modulePaths] from one load of their closures, if it succeeds.
loadedVerdicts : PreludeInputs ->
  String ->
  List String ->
  <IO> Option (List (String, FileVerdict))
loadedVerdicts inputs root modulePaths =
  match loadModuleClosure root (filterMap (moduleIdUnder root) modulePaths)
    Err _ => None
    Ok mods =>
      let keys = zip (map (m => m.lmId) mods) (moduleFileKeys inputs mods)
      Some (map (p => (p, verdictAmong keys root p)) modulePaths)

-- The verdict of [path] from the load of its closure alone: stale in its source
-- when that does not load.
aloneVerdict : PreludeInputs -> String -> String -> <IO> FileVerdict
aloneVerdict inputs root path = match loadedVerdicts inputs root [path]
  Some [(_, verdict)] => verdict
  _ => FileStale "source"

verdictAmong : List (String, FileKey) -> String -> String -> <IO> FileVerdict
verdictAmong keys root path = match moduleIdUnder root path
  None => FileStale "source"
  Some mid => match lookupAssoc mid keys
    None => FileStale "source"
    Some key => match readFile (moduleInterfacePath path)
      Err _ => FileMissing
      Ok facts => match headerVerdictOf factsFileCodec key facts
        FileLoaded => match readFile (path ++ "e")
          Err _ => FileStale "marked trees (.mdke) missing"
          Ok text =>
            let receiver = ModuleKey {
              mkModule = mid,
              mkSource = "",
              mkImports = [],
              mkGraph = "",
            }
            match (decodeModuleFileGatedWith
              (treeFileCodec facts)
              (keyDifference key)
              receiver
              text)
              Err fault =>
                FileStale "marked trees (.mdke) \{faultComponent fault}"
              Ok _ => syntaxVerdict key path
        other => other

syntaxVerdict : FileKey -> String -> <IO> FileVerdict
syntaxVerdict key path = match readFile (path ++ "d")
  Err _ => FileStale "parsed declarations (.mdkd) missing"
  Ok syntax =>
    match (checkModuleParts
      (moduleDeclsGate key.fkModule key.fkSource key.fkCompiler)
      syntax)
      Err fault =>
        FileStale "parsed declarations (.mdkd) \{faultComponent fault}"
      Ok _ => FileLoaded

-- The highest existential or pattern-authority id the sections hold, which a reader
-- raises its counters to.  Those ids come from the effect-variable counter; a
-- quantified id is replaced by a fresh variable when a scheme is instantiated, and a
-- module holding a weak top-level variable is never recorded, so neither is counted.
export
highWaterOfSections : List ModuleSection -> Int
highWaterOfSections sections =
  fold
    max
    0
    (flatMap
      (s => s.msInterface.miExistentials ++ s.msInterface.miPatternAuth)
      sections)

-- ---- serving a program's stdlib modules ----
-- A `check`, and a `run --engine vm` that links the package, seed the process
-- module cache from the fresh file of each stdlib module the program loads, and
-- their read-only drive serves them (`types.serve_policy`).  A seeded interface is
-- read under the key that drive gives the module: its source key, the identity
-- each direct import was seeded with, and the drive's IO join, rendered.  Only the section whose joins hold that
-- join is decoded; a file with none is a miss.  A module one of whose stdlib
-- imports was not seeded is not seeded either, as its key could never match:
-- its file's header alone is read, for the stale line.

-- The IO join a drive of this process checks under: the selected profile's grants
-- over the builtin effect domains, as the drive's preamble computes it
-- (`ioJoinAtoms`).  A label a program declares registers under its module's name,
-- so no declaration moves it; a join that differed anyway would only miss.
export
driveJoin : Unit -> List Atom
driveJoin _ =
  let gctx = probeGraphCtx ()
  populateEffectDomainsGraph gctx [] []
  ioJoinAtoms
    gctx.effectDomains.value
    (driveInputsFor !selectedProfile False []).diIoJoinGrants

-- A facts section was written after the module and its imports passed
-- resolution; the reader of the facts doors does not decode two of its fields
-- (`factsSectionReader`). Missing sections and stale dependencies need source checks.
export
seedCheckedLibraries : (String -> <IO> Unit) ->
  PreludeInputs ->
  List String ->
  List LoadedDecls ->
  <IO> ServedLibraries
seedCheckedLibraries stop inputs owned loaded =
  let (served, notice) = seedCheckedNotice inputs owned loaded
  reportStaleLine stop None notice
  served

-- `seedCheckedLibraries`, handing the stale line back to the caller: the MCP file
-- check delivers it on the individual request.
export
seedCheckedNotice : PreludeInputs ->
  List String ->
  List LoadedDecls ->
  <IO> (ServedLibraries, Option String)
seedCheckedNotice inputs owned loaded =
  let done = seedModuleFiles (FactFiles None None) inputs owned loaded
  (
    ServedLibraries { slIds = omKeys done.sdSeeded, slDiags = done.sdCarried },
    moduleStaleLine (reverse done.sdVerdicts),
  )

-- `seedCheckedLibraries` for a check that reads a store of checked modules
-- (`seedStoredFactFiles`) after it: each seeded module is given an identity that
-- is the same in every process (`libraryIdentities`), where a seed alone gives
-- the serial of this process.  A stale line goes to [notice].  [maker] is what that store names the compiler by.
-- Returns the identities of the seeded modules beside what was served.
export
seedNamedLibraries : (String -> <IO> Unit) ->
  String ->
  PreludeInputs ->
  List String ->
  List LoadedDecls ->
  <IO> (ServedLibraries, OrdMap String)
seedNamedLibraries notice maker inputs owned loaded =
  let named = libraryIdentities maker inputs owned loaded
  let done = seedModuleFiles (FactFiles None (Some named)) inputs owned loaded
  each notice (toList (moduleStaleLine (reverse done.sdVerdicts)))
  (
    ServedLibraries { slIds = omKeys done.sdSeeded, slDiags = done.sdCarried },
    done.sdSeeded,
  )

-- [loaded] (the loader's triples, entry last) with each module of it that
-- [served] seeded and the drive of [inputs] serves from the file handed on as its
-- heads (`frontend.decl_heads`).  `types.serve_policy.headedModules` decides which:
-- the seeded modules `fileServable` admits (over the capture set that drive
-- computes) whose loaded imports are served too.  The entry is never served.  The
-- driver pins stay whole.  A module given as heads that the drive checks instead is
-- refused there, so the two answers cannot part silently.
servedHeads : DriveInputs ->
  ServedLibraries ->
  List LoadedDecls ->
  List LoadedDecls
servedHeads inputs served loaded =
  let headed = headedOf inputs served loaded
  headsBefore (mid => omHasKey mid headed) (_ => False) loaded

-- The modules of [loaded] that `servedHeads` hands on as their heads.
headedOf : DriveInputs -> ServedLibraries -> List LoadedDecls -> OrdMap Unit
headedOf inputs served loaded =
  let seeded = omFromNames served.slIds omEmpty
  headedAmong inputs (mid => omHasKey mid seeded) loaded

-- The modules of [loaded] the drive of [inputs] serves, given the modules
-- [eligible] holds of: those a file was seeded for under the identities its
-- imports have now.
export
headedAmong : DriveInputs -> (String -> Bool) -> List LoadedDecls -> OrdMap Unit
headedAmong inputs eligible loaded =
  let capture = captureModulesOf inputs None
  let sharers = symbolSharers (map idAndDecls loaded)
  headedModules
    (mid =>
      eligible mid
        && fileServable inputs.diSibling capture mid
        && not (omHasKey mid sharers))
    (map (m => (m.modId, dedup (useModuleIds m.decls))) loaded)

-- `servedHeads` of the whole program, from [loaded] as `stdlibPartParser`
-- gave it reading the heads of the files [partial] names: a module read as its
-- heads is already what `servedHeads` would make of it, the saved heads having
-- one writer (`types.prelude_decls.encodeModuleDecls`).  None when a module
-- read as its heads is one the drive checks, or is the entry, and when a
-- profile is selected: the caller loads the program again, whole.
export
servedFromHeads : DriveInputs ->
  ServedLibraries ->
  List String ->
  List LoadedDecls ->
  Option (List LoadedDecls)
servedFromHeads inputs served partial loaded =
  let headed = headedOf inputs served loaded
  let read = omFromNames partial omEmpty
  let checkedAsHeads =
    anyList
        (m => omHasKey m.path read && not (omHasKey m.modId headed))
        (initList loaded)
      || any (m => omHasKey m.path read) (last loaded)
  if checkedAsHeads || isSome !selectedProfile then
    None
  else
    Some
      (headsBefore
        (mid => omHasKey mid headed)
        (path => omHasKey path read)
        loaded)

-- A read of the sources [loaded] was loaded from, for a second load of the
-- same program: each module's text as the first load parsed it, and [held] for
-- any other path.
export
readAsLoaded : List LoadedDecls ->
  (String -> <FileRead> Option String) ->
  <IO> (String -> <FileRead> Option String)
readAsLoaded loaded held =
  let sources =
    omFromPairs
      (filterMap
        (m => map (src => (m.path, src)) (loadedSourceOf m.path))
        loaded)
      omEmpty
  path => match omLookup path sources
    Some src => Some src
    None => held path

-- `servedHeads` for a door that reads no served body: none when a profile is
-- selected, whose target gate walks every module's bodies.
export
servedHeadsUnlessProfile : DriveInputs ->
  ServedLibraries ->
  List LoadedDecls ->
  Option (List LoadedDecls)
servedHeadsUnlessProfile inputs served loaded = match !selectedProfile
  None => Some (servedHeads inputs served loaded)
  Some _ => None

-- [loaded] with each module but the last that [heads] names given as its heads,
-- unless [already] says the module at its path was read as them.
export
headsBefore : (String -> Bool) ->
  (String -> Bool) ->
  List LoadedDecls ->
  List LoadedDecls
headsBefore heads already loaded = go loaded
  where
    go [] = []
    go [entry] = [entry]
    go (m :: rest) =
      let kept =
        if heads m.modId && not (already m.path) then
          headsOfModule m.decls
        else
          m.decls
      { m | decls = kept } :: go rest

-- Seed the module cache from the files of the stdlib modules among [loaded] (the
-- loader's modules, entry last; [owned] the ids the loader found stdlib-owned),
-- each against the key it has now for the prelude texts of [inputs].  Returns
-- the seeded identities and file verdicts; `MEDAKA_NO_INTERFACE` disables
-- every file.  The largest existential or pattern-authority id the files hold is
-- raised to on this process (`tc_state.mdk:raiseHighWaterTo`).
seedModuleFiles : SeedFiles ->
  PreludeInputs ->
  List String ->
  List LoadedDecls ->
  <IO> SeedState
seedModuleFiles source inputs owned loaded =
  let done = seedFilesFrom source inputs owned loaded
  -- Even a fresh header is insufficient when an import could not be seeded.
  forgetModuleInterfaces
    (filterMap
      ((mid, _) => if omHasKey mid done.sdSeeded then None else Some mid)
      done.sdVerdicts)
  done

-- Reusing a verified fact keeps its serial stable across edits, so a project
-- module importing it can serve its own recording. A receipt belongs to one
-- session and survives only while the next graph still reads that file.
-- The exact verified bytes avoid hashing an unchanged file on each edit.
export data FactReceipt =
  FactReceipt String FileKey Int ModuleInterface (List TcDiag)

data FactMemo = FactMemo (OrdMap FactReceipt) (Ref (OrdMap FactReceipt))

-- [TreeFiles floor declarations base content headed]: a module's tree files are read
-- beside the path [base] gives it under its key, its source path for the files
-- `interface write` leaves.  [content] names each module the drive will name by
-- what importers observe of it: such a module is seeded under the identities
-- its files record (`observedPath`), whether or not its imports are seeded.
-- A module [headed] names is seeded with its tree's bodies replaced
-- (`withoutBodies`).  A module whose declarations are heads already
-- (`factsAlone`) is seeded from its facts file, and no tree file of it is
-- read: the drive hands those heads on for it.
-- [FactFiles memo named]: a module's facts file is the one beside its source;
-- with [named] the module is given the identity [named] holds for it
-- (`libraryIdentities`).
-- [StoreFacts base content]: a module's facts file is read at the path [base]
-- gives its key, and [content] is as for `TreeFiles`.
data SeedFiles =
  | FactFiles (Option FactMemo) (Option (OrdMap String))
  | TreeFiles Int (OrdMap (List Decl)) (LoadedModule -> FileKey -> String) (OrdMap String) (OrdMap Unit)
  | StoreFacts (FileKey -> String) (OrdMap String)

export
seedSessionFacts : Ref (OrdMap FactReceipt) ->
  (String -> <IO> Unit) ->
  PreludeInputs ->
  List String ->
  List LoadedDecls ->
  <IO> OrdMap String
seedSessionFacts cache notice inputs owned loaded =
  if inputs.pnCompiler == "" then
    cache := omEmpty
    omEmpty
  else
    let kept = Ref omEmpty
    let done =
      seedFilesFrom
        (FactFiles (Some (FactMemo !cache kept)) None)
        inputs
        owned
        loaded
    cache := !kept
    match moduleStaleLine (filter editorFileNotice (reverse done.sdVerdicts))
      Some msg => notice msg
      None => ()
    done.sdSeeded

-- An editor can change any import in memory. Source and import mismatches
-- select the live graph silently, as a source mismatch does for saved syntax.
editorFileNotice : (String, FileVerdict) -> Bool
editorFileNotice (_, FileStale "source") = False
editorFileNotice (_, FileStale "imports") = False
editorFileNotice _ = True

-- Each module id names the exact recording relocated onto this drive's binders.
-- A missing dependency prevents a dependent's complete read.
export
seedStdlibTreeFiles : (String -> <IO> Unit) ->
  PreludeInputs ->
  List String ->
  List LoadedDecls ->
  List (String, List Decl) ->
  <IO> OrdMap String
seedStdlibTreeFiles stop inputs owned loaded desugared =
  match heldPreludeEvCounter ()
    None => omEmpty
    Some floor =>
      let done =
        seedFilesFrom
          (TreeFiles
            floor
            (omFromPairs desugared omEmpty)
            (m _ => m.lmPath)
            omEmpty
            omEmpty)
          inputs
          owned
          loaded
      reportStaleLine stop None (moduleStaleLine (reverse done.sdVerdicts))
      done.sdSeeded

seedFilesFrom : SeedFiles ->
  PreludeInputs ->
  List String ->
  List LoadedDecls ->
  <IO> SeedState
seedFilesFrom source inputs owned loaded =
  if interfacesDisabled () then
    emptySeed
  else
    let mods = stdlibModulesOf inputs.pnStdlibDir owned loaded
    seedModules source (zip mods (moduleFileKeys inputs mods))

emptySeed : SeedState
emptySeed = SeedState {
  sdSeeded = omEmpty,
  sdAgreeing = omEmpty,
  sdExpected = omEmpty,
  sdCarried = omEmpty,
  sdHigh = 0,
  sdVerdicts = [],
}

-- [keyed], modules in load order with their keys, seeded from [source].
seedModules : SeedFiles -> List (LoadedModule, FileKey) -> <IO> SeedState
seedModules source keyed =
  seedModulesAfter
    emptySeed
    source
    (omFromNames (map (p => (fst p).lmId) keyed) omEmpty)
    keyed

-- `seedModules` continuing the seed [before], [ids] naming every module of the
-- load that a seed reads a file for.
seedModulesAfter : SeedState ->
  SeedFiles ->
  OrdMap Unit ->
  List (LoadedModule, FileKey) ->
  <IO> SeedState
seedModulesAfter before _ _ [] = before
seedModulesAfter before source ids keyed =
  let join = driveJoin ()
  let done = fold (seedOne source join ids) before keyed
  raiseHighWaterTo done.sdHigh
  done

-- `seedStoredTreeFiles` for a check, which reads no tree: every module of
-- [loaded] before its entry that [libraries] does not name is a candidate, found
-- by its source and the declarations its importers read of its imports, and its
-- facts file hangs off the path [base] gives its key.  [libraries] holds the
-- identity of each stdlib module a seed served from the file beside its source
-- (`seedNamedLibraries`), which a candidate importing it was recorded against.
-- [owned] names the modules the stdlib owns: the checker stamps an owned
-- module's externs and words its impls' diagnostics as the stdlib's, so what an
-- importer reads of a module says which it is.
export
seedStoredFactFiles : (FileKey -> String) ->
  PreludeInputs ->
  OrdMap Unit ->
  OrdMap String ->
  OrdMap String ->
  List LoadedDecls ->
  List (String, List Decl) ->
  <IO> FactSeed
seedStoredFactFiles base inputs owned libraries saved loaded desugared =
  let mods = filterMap loadedModuleOf (initList loaded)
  let declarations = omFromPairs desugared omEmpty
  let observed among mid decls =
    (if omHasKey mid owned then "stdlib\n" else "")
      ++ observedUnminted among mid decls
  let (content, keys) = observedFileKeys saved observed inputs declarations mods
  let keyed = filter ((m, _) => not (omHasKey m.lmId libraries)) (zip mods keys)
  let done =
    seedModulesAfter
      { emptySeed | sdSeeded = libraries }
      (StoreFacts base content)
      (omFromNames (map (m => m.lmId) mods) omEmpty)
      keyed
  FactSeed {
    fsSeeded = done.sdSeeded,
    fsAgreeing = done.sdAgreeing,
    fsExpected = done.sdExpected,
    fsContent = content,
    fsCarried = done.sdCarried,
    fsKeyed = keyed,
    fsGraph = map (m => (m.lmId, m.lmImports)) mods,
  }

-- What `seedStoredFactFiles` found: the identity of every seeded module, the
-- libraries' among them, the identity expected of each module with no file
-- (`SeedState.sdExpected`), each module's digest of what importers read, the
-- diagnostics each seeded file carries, each candidate with its key, and every
-- module before the entry with its imports, imports first.
public export data FactSeed = FactSeed {
  fsSeeded : OrdMap String,
  fsAgreeing : OrdMap String,
  fsExpected : OrdMap String,
  fsContent : OrdMap String,
  fsCarried : OrdMap (List TcDiag),
  fsKeyed : List (LoadedModule, FileKey),
  fsGraph : List (String, List String),
}

-- `seedStdlibTreeFiles` for a store (`driver/module_store.mdk`): every module of
-- [loaded] before its entry is a candidate, its files hang off the path [base]
-- gives its key, and no stale line is reported, a miss being the store's ordinary
-- case.  Returns the seeded identities and each candidate with its key.  Without
-- a held prelude nothing is seeded.  With [cutoff] a module's key holds, for each
-- import, a digest of the declarations its importers read
-- (`frontend.observed_decls.observedDecls`, and the same of its own imports) in place
-- of a digest of its source, so a change to an import that no importer observes
-- leaves the module's files where they are found.  Whether they are served is
-- decided by identity: the file beside them (`observedPath`) holds the identity
-- the module was recorded under and those of the imports it was checked against,
-- and the drive serves it when each import has that identity now
-- (`StepKeys.RecordingForFiles`).  A module
-- [headed] names is seeded without the bodies of its tree (`withoutBodies`).
-- [saved] gives the digest of what importers read of each module handed on as
-- its heads, which those heads do not give (`factsAlone`).
export
seedStoredTreeFiles : Bool ->
  OrdMap Unit ->
  OrdMap String ->
  (FileKey -> String) ->
  PreludeInputs ->
  List LoadedDecls ->
  List (String, List Decl) ->
  <IO> TreeSeed
seedStoredTreeFiles cutoff headed saved base inputs loaded desugared =
  let mods = filterMap loadedModuleOf (initList loaded)
  let declarations = omFromPairs desugared omEmpty
  let (content, keys) =
    if cutoff then
      observedFileKeys saved observedDecls inputs declarations mods
    else
      (omEmpty, moduleFileKeys inputs mods)
  let keyed = zip mods keys
  match heldPreludeEvCounter ()
    None => TreeSeed {
      tsSeeded = omEmpty,
      tsAgreeing = omEmpty,
      tsCarried = omEmpty,
      tsContent = omEmpty,
      tsKeyed = keyed,
    }
    Some floor =>
      let source =
        TreeFiles floor declarations (_ key => base key) content headed
      let done = seedModules source keyed
      TreeSeed {
        tsSeeded = done.sdSeeded,
        tsAgreeing = done.sdAgreeing,
        tsCarried = done.sdCarried,
        tsContent = content,
        tsKeyed = keyed,
      }

-- What `seedStoredTreeFiles` found: the identity each seeded module was given,
-- the seeded modules each of whose imports was seeded under the identity the
-- module's files record (the drive serves such a module when it serves each
-- of them), the raw-tree rows each seeded module's file carries, the digest
-- each module is named by under the cutoff, and each module with its key.
public export data TreeSeed = TreeSeed {
  tsSeeded : OrdMap String,
  tsAgreeing : OrdMap String,
  tsCarried : OrdMap (List TcDiag),
  tsContent : OrdMap String,
  tsKeyed : List (LoadedModule, FileKey),
}

-- Whether a seed from [source] reads the facts file of the module [mid] and no
-- tree file: a seed of tree files for a module whose declarations are heads
-- (`frontend.decl_heads`).  The module has no body in this process, and a
-- stored tree is placed by the binders of the whole one.
factsAlone : SeedFiles -> String -> Bool
factsAlone (TreeFiles _ declarations _ _ _) mid =
  any hasHeadBody (optionOr [] (omLookup mid declarations))
factsAlone (FactFiles _ _ | StoreFacts _ _) _ = False

-- `moduleFileKeys` with each import named by the declarations its importers
-- read, and each module's digest of those declarations, [observed] giving
-- their text.
observedFileKeys : OrdMap String ->
  (OrdMap Unit -> String -> List Decl -> String) ->
  PreludeInputs ->
  OrdMap (List Decl) ->
  List LoadedModule ->
  (OrdMap String, List FileKey)
observedFileKeys saved observed inputs declarations mods =
  let among = omFromNames (omKeys declarations) omEmpty
  let digests =
    map
      (m => match (omLookup m.lmId saved, omLookup m.lmId declarations)
        (Some digest, _) => digest
        (_, Some decls) => sha256Hex (observed among m.lmId decls)
        _ => loadedSourceDigest m.lmPath m.lmSource)
      mods
  let keys =
    fileKeysFromDigests
      sha256Hex
      moduleFormatVersion
      [
        preludeSourceHash inputs.pnRuntimeSrc,
        preludeSourceHash inputs.pnCoreSrc,
      ]
      inputs.pnCompiler
      (map ((m, digest) => (m.lmId, digest, m.lmImports)) (zip mods digests))
  (
    omFromPairs
      (map ((m, digest) => (m.lmId, digest)) (zip mods digests))
      omEmpty,
    map
      ((m, key) => { key |
        fkSource = loadedSourceDigest m.lmPath m.lmSource,
      })
      (zip mods keys),
  )

-- `frontend.observed_decls.observedDecls` of trees `desugar` stamped under no
-- module, as a check's are, with no binder or evidence id in it: such an id is
-- an ordinal that counts what the process gave out before, so the same module
-- has others in another graph, and after a module before it gained a binder.
-- Trees stamped under their module (`desugarIn`, an emitter's) have ids
-- `observedDecls` already writes without the ordinal's place.
observedUnminted : OrdMap Unit -> String -> List Decl -> String
observedUnminted among mid decls =
  observedText
    mid
    (mapTreeIds
      (_ => noBinderId)
      (_ => unminted)
      (observedRead among mid decls))

loadedModuleOf : LoadedDecls -> <IO> Option LoadedModule
loadedModuleOf (LoadedDecls { modId = mid, path, decls }) =
  map
    (src => LoadedModule {
      lmId = mid,
      lmPath = path,
      lmSource = src,
      lmImports = dedup (useModuleIds decls),
    })
    (loadedSourceOf path)

-- Source digests from the actual load, including the two prelude texts.
-- A missing source in the loader cache makes the caller use the full fingerprint.
export
packageSourceDigests : PreludeInputs ->
  List LoadedDecls ->
  Option (List (String, String))
packageSourceDigests inputs loaded = do
  rows <- traverse
    ((mid, path) =>
      map (src => (mid, loadedSourceDigest path src)) (loadedSourceOf path))
    (filterMap
      (m =>
        map (mid => (mid, m.path)) (moduleIdUnder inputs.pnStdlibDir m.path))
      loaded)
  Some
    (("runtime", preludeSourceHash inputs.pnRuntimeSrc)
      :: ("core", preludeSourceHash inputs.pnCoreSrc)
      :: rows)

-- Whether a load holds a stdlib module before its entry, one a seed reads the
-- file of (`stdlibModulesOf`).
export
loadsStdlibModule : String -> List String -> List LoadedDecls -> Bool
loadsStdlibModule stdlibDir owned loaded =
  any (isStdlibModule stdlibDir (omFromNames owned omEmpty)) (initList loaded)

-- The stdlib modules of a load before its entry: owned by the stdlib and read
-- from the file their id names below [stdlibDir], so a user module that shares a
-- stdlib module's id is not one of them.
stdlibModulesOf : String ->
  List String ->
  List LoadedDecls ->
  <IO> List LoadedModule
stdlibModulesOf stdlibDir owned loaded =
  let ownedSet = omFromNames owned omEmpty
  filterMap
    (m =>
      if isStdlibModule stdlibDir ownedSet m then loadedModuleOf m else None)
    (initList loaded)

isStdlibModule : String -> OrdMap Unit -> LoadedDecls -> Bool
isStdlibModule stdlibDir owned m =
  omHasKey m.modId owned && moduleIdUnder stdlibDir m.path == Some m.modId

-- The seed so far: the identity each seeded module was given, the largest
-- high-water of the files read, and each module's verdict, newest first.
-- [sdExpected] holds, for a module no file was seeded for, the identity the
-- first seeded module importing it was recorded against.  It is a candidate
-- only: the key that importer's files were found under does not hold all an
-- importer reads of the module (a body with a signature can fix the type of a
-- binding that has none), so the check of the module says whether it is that
-- one still (`serve_policy.knownIdentity`).
data SeedState = SeedState {
  sdSeeded : OrdMap String,
  sdAgreeing : OrdMap String,
  sdExpected : OrdMap String,
  sdCarried : OrdMap (List TcDiag),
  sdHigh : Int,
  sdVerdicts : List (String, FileVerdict),
}

seedOne : SeedFiles ->
  List Atom ->
  OrdMap Unit ->
  SeedState ->
  (LoadedModule, FileKey) ->
  <IO> SeedState
seedOne source join ids st (m, key) =
  let beside = match source
    FactFiles _ _ => m.lmPath
    TreeFiles _ _ base _ _ => base m key
    StoreFacts base _ => base key
  let alone = factsAlone source m.lmId
  let path = match source
    TreeFiles _ _ _ _ _ if not alone => beside ++ "e"
    _ => moduleInterfacePath beside
  let content = match source
    FactFiles _ _ => omEmpty
    TreeFiles _ _ _ named _ => named
    StoreFacts _ named => named
  if not
    (all
      (i =>
        omHasKey i st.sdSeeded || not (omHasKey i ids) || omHasKey i content)
      m.lmImports) then
    let header = match source
      TreeFiles _ _ _ _ _ if not alone => treeFileCodec ""
      _ => factsFileCodec
    withVerdict st m (headerVerdict header key path)
  else match readFile path
    Err _ => withVerdict st m FileMissing
    Ok text =>
      let recorded =
        if omHasKey m.lmId content then
          readObserved beside
        else
          Some (Observed "" omEmpty)
      match recorded
        None => withVerdict st m FileMissing
        Some observed => seedDecoded source join st m key beside text observed

-- `seedOne` for a module whose tree file holds [text]: decode it for the key a
-- drive will look it up under and seed the cache with it.
seedDecoded : SeedFiles ->
  List Atom ->
  SeedState ->
  LoadedModule ->
  FileKey ->
  String ->
  String ->
  Observed ->
  <IO> SeedState
seedDecoded source join st m key beside text (Observed own imports) =
  let receiver = receiverKey join imports st m
  match readSeedSection source beside key join receiver text
    Err fault => withVerdict st m (FileStale (faultComponent fault))
    Ok (_, None) => withVerdict st m FileMissing
    Ok (high, Some (stored, carried)) => match seedValue source m stored
      None => withVerdict st m (FileStale "binder span")
      Some read =>
        let mi = { read |
          miContent = match source
            FactFiles _ (Some named) => optionOr own (omLookup m.lmId named)
            _ => own,
        }
        seedModuleInterfaces [mi]
        -- The drive serves the module when each import has the identity its
        -- files were recorded against (`receiverKey`).
        let agrees =
          all
            (i => match omLookup i imports
              Some ident => omLookup i st.sdSeeded == Some ident
              None => True)
            m.lmImports
        withVerdict
          { st |
            sdSeeded = omInsert m.lmId (moduleInterfaceIdentity mi) st.sdSeeded,
            sdAgreeing =
              if agrees then
                omInsert
                  m.lmId
                  (observedMark (Observed own imports))
                  st.sdAgreeing
              else
                st.sdAgreeing,
            sdExpected = match source
              StoreFacts _ _ => expectedWith st m.lmImports imports
              _ => st.sdExpected,
            sdCarried = omInsert m.lmId carried st.sdCarried,
            sdHigh = max st.sdHigh high,
          }
          m
          FileLoaded

-- [st]'s expected identities with what files recorded against [imports] say of
-- the modules [mods] that no file was seeded for.  The first files to name a
-- module say what is expected of it.
expectedWith : SeedState -> List String -> OrdMap String -> OrdMap String
expectedWith st mods imports =
  fold
    (acc i => match omLookup i imports
      Some ident if not (omHasKey i st.sdSeeded || omHasKey i acc) =>
        omInsert i ident acc
      _ => acc)
    st.sdExpected
    mods

-- The identity of each stdlib module of [loaded] when it is served from the
-- file beside its source (`libraryIdentitiesOf`).
libraryIdentities : String ->
  PreludeInputs ->
  List String ->
  List LoadedDecls ->
  <IO> OrdMap String
libraryIdentities maker inputs owned loaded =
  libraryIdentitiesOf
    maker
    inputs
    (stdlibModulesOf inputs.pnStdlibDir owned loaded)

-- The identity of each stdlib module of [mods], in load order, when it is
-- served from the file beside its source.  That file's content is a function of
-- the module's source, of every source it imports, however far, of the
-- prelude's and of the compiler's checker, and so is the key a module has when
-- [maker] stands for the compiler in it and in the key of each import: the
-- identity is a digest of that key.  The key the file itself is found by names
-- the compiler by all its sources, and is new with every build.
libraryIdentitiesOf : String ->
  PreludeInputs ->
  List LoadedModule ->
  OrdMap String
libraryIdentitiesOf maker inputs mods =
  omFromPairs
    (map
      ((m, key) => (m.lmId, sha256Hex "mdk-library-2\n\{fileKeyText key}"))
      (zip mods (moduleFileKeys { inputs | pnCompiler = maker } mods)))
    omEmpty

-- What a stored module's files record of the check that made them: the
-- identity it was recorded under and that of each import it was checked
-- against.
export data Observed = Observed String (OrdMap String)

-- One line that two `Observed` share only when they are equal.
observedMark : Observed -> String
observedMark (Observed own imports) =
  sha256Hex
    (joinNl
      (own
        :: map
          (i => "\{i} \{optionOr "" (omLookup i imports)}")
          (omKeys imports)))

-- The mark of what the files at [base] record, when they record the module
-- against the identities its imports have now, as [identity] gives them.  A module checked again to the identity
-- it had keeps the files of its earlier check, which name other imports.
export
recordedNow : (String -> Option String) -> String -> <IO> Option String
recordedNow identity base =
  flatMap
    ((Observed own imports) =>
      if all (i => identity i == omLookup i imports) (omKeys imports) then
        Some (observedMark (Observed own imports))
      else
        None)
    (readObserved base)

-- The file beside the stored files at [base] that holds their `Observed`.
export
observedPath : String -> String
observedPath base = base ++ "p"

-- The text of `observedPath`'s file for a module recorded as [own] against
-- [imports], whose interface file is [facts].  It names that file's header
-- line, which holds a digest of everything below it, so a reader pairs the two.
export
encodeObserved : String -> List (String, String) -> String -> String
encodeObserved own imports facts =
  renderSExp
      (SList [
        SAtom "observed",
        SAtom own,
        SAtom (sha256Hex (headerLine facts)),
        SList (map ((i, ident) => SList [SAtom i, SAtom ident]) imports),
      ])
    ++ "\n"

headerLine : String -> String
headerLine text = match S.indexOf "\n" text
  Some at => S.take at text
  None => text

-- `observedPath`'s content for the files at [base], when it is whole and names
-- the interface file that is there.
readObserved : String -> <IO> Option Observed
readObserved base = match (
  readFile (observedPath base),
  readFile (moduleInterfacePath base),
)
  (Ok text, Ok facts) => match parseSExp text
    Ok (SList [SAtom "observed", SAtom own, SAtom header, SList imports]) =>
      if header == sha256Hex (headerLine facts) then
        map
          (pairs => Observed own (omFromPairs pairs omEmpty))
          (traverse observedImport imports)
      else
        None
    _ => None
  _ => None

observedImport : SExp -> Option (String, String)
observedImport (SList [SAtom i, SAtom ident]) = Some (i, ident)
observedImport _ = None

readSeedSection : SeedFiles ->
  String ->
  FileKey ->
  List Atom ->
  ModuleKey ->
  String ->
  <IO> Result InterfaceFault (Int, Option (ModuleInterface, List TcDiag))
readSeedSection source path key join receiver text =
  let decode =
    codec =>
      decodeModuleSectionCarriedWith
        codec
        (keyDifference key)
        (joins => any (j => joinKey j == joinKey join) joins)
        receiver
        text
  match source
    FactFiles None _ | StoreFacts _ _ =>
      decode (factsFileCodecReading factsSectionReader)
    FactFiles (Some (FactMemo old kept)) _ =>
      let decoded = match omLookup key.fkModule old
        Some (FactReceipt bytes valid high mi carried) if bytes == text
          && isNone (keyDifference key valid)
          && mi.miKeyText == moduleKeyText receiver =>
          Ok (high, Some (mi, carried))
        _ => decode (factsFileCodecReading fullSectionReader)
      match decoded
        Ok (high, Some (mi, carried)) =>
          kept :=
            omInsert key.fkModule (FactReceipt text key high mi carried) !kept
          decoded
        _ => decoded
    TreeFiles _ _ _ _ _ if factsAlone source receiver.mkModule =>
      decode (factsFileCodecReading factsSectionReader)
    TreeFiles _ _ _ _ _ => do
      facts <- mapErr
        (_ => StaleKey "interface (.mdki) missing")
        (readFile (moduleInterfacePath path))
      decode (treeFileCodec facts)

seedValue : SeedFiles ->
  LoadedModule ->
  ModuleInterface ->
  Option ModuleInterface
seedValue (FactFiles _ _) _ mi = Some mi
seedValue (StoreFacts _ _) _ mi = Some mi
seedValue (source@(TreeFiles _ _ _ _ _)) m mi
  | factsAlone source m.lmId = Some mi
seedValue (TreeFiles floor declarations _ _ headed) m mi = do
  trees <- mi.miTrees
  decls <- omLookup m.lmId declarations
  source <- binderSpan trees.mtMarked
  (owner, target) <- ownedBinderSpan decls
  if source.brCount /= target.brCount then
    None
  else
    let first = reserveModuleEvidence floor trees.mtEvCount
    let placed = relocateTreeInterface owner source target first mi trees
    Some (if omHasKey m.lmId headed then withoutBodies placed else placed)

-- [mi] with the bodies of its tree replaced (`frontend.decl_heads.declHeads`):
-- every declaration keeps its name, its patterns and its place, a type, an
-- interface and an extern stay whole, and no function holds what it computes.
-- An emission seeds a module so when the unit store holds the module's unit:
-- the unit is not lowered again, and a unit that sees the module reads its
-- types and its interfaces, and of its functions what the stored unit hands on.
withoutBodies : ModuleInterface -> ModuleInterface
withoutBodies mi = { mi |
  miTrees =
    map
      (trees => { trees | mtMarked = declHeads (_ => False) trees.mtMarked })
      mi.miTrees,
}

withVerdict : SeedState -> LoadedModule -> FileVerdict -> SeedState
withVerdict st m verdict =
  { st | sdVerdicts = (m.lmId, verdict) :: st.sdVerdicts }

-- The key a read-only drive looks [m] up under, given the identities seeded so
-- far: each import that is a seeded stdlib module with its identity, and no
-- other import (the prelude), as that drive names them.  An import [recorded]
-- names has that identity: the one [m]'s files were checked against.
receiverKey : List Atom ->
  OrdMap String ->
  SeedState ->
  LoadedModule ->
  ModuleKey
receiverKey join recorded st m = ModuleKey {
  mkModule = m.lmId,
  mkSource = moduleSourceKey m.lmId m.lmPath m.lmSource,
  mkImports =
    filterMap
      (i =>
        map
          (ident => (i, ident))
          (orElse (omLookup i recorded) (omLookup i st.sdSeeded)))
      m.lmImports,
  mkGraph = joinKey join,
}

-- The one line a check prints for the stdlib module files [verdicts] found stale,
-- if any: each stale module's file and the component that differs.
moduleStaleLine : List (String, FileVerdict) -> Option String
moduleStaleLine verdicts = match filterMap staleModule verdicts
  [] => None
  stale =>
    Some "stdlib module interfaces stale: checking \{joinWith ", " stale}"

staleModule : (String, FileVerdict) -> Option String
staleModule (mid, FileStale component) =
  Some "stdlib/\{S.replaceFirst "." "/" mid}.mdk (\{component})"
staleModule _ = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "populateEffectDomainsGraph" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "probeGraphCtx" false) (mem "raiseHighWaterTo" false) (mem "reserveModuleEvidence" false))))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "zip" false) (mem "reverse" false) (mem "last" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "dirOf" false) (mem "stripMdk" false) (mem "hostTextAt" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omKeys" false) (mem "omDelete" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false) (mem "envOr" false) (mem "dedup" false) (mem "joinNl" false) (mem "joinWith" false) (mem "initList" false) (mem "anyList" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false) (mem "loadedSourceOf" false) (mem "loadedSourceDigest" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "ModuleParser" false) (mem "JudgedLoad" true) (mem "loadProgramFilesLocatedCachedSourcesJudgedE" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "availableModuleIds" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "declUseIds" false) (mem "exportedValueNames" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "ModuleKey" true) (mem "ModuleInterface" true) (mem "ModuleTrees" true) (mem "fileKeysFromDigests" false) (mem "moduleInterfaceIdentity" false) (mem "moduleSourceKey" false) (mem "seedModuleInterfaces" false) (mem "forgetModuleInterfaces" false) (mem "moduleKeyText" false) (mem "fileKeyText" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "moduleFormatVersion" false) (mem "keyDifference" false) (mem "ModuleFileCodec" true) (mem "ModuleSection" true) (mem "factsFileCodec" false) (mem "factsFileCodecReading" false) (mem "factsSectionReader" false) (mem "fullSectionReader" false) (mem "decodeModuleSectionCarriedWith" false) (mem "decodeModuleFileGatedWith" false) (mem "readModuleFileKeyWith" false))))
(DUse false (UseGroup ("types" "module_tree_ids") ((mem "relocateTreeInterface" false))))
(DUse false (UseGroup ("types" "module_tree_sexp") ((mem "treeFileCodec" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "ioJoinAtoms" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false) (mem "registerPreludeDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "reserveBinderOrdinals" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "noBinderId" false) (mem "unminted" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "captureModulesOf" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "fileServable" false) (mem "headedModules" false) (mem "symbolSharers" false) (mem "ServedLibraries" true))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "declHeads" false) (mem "hasHeadBody" false) (mem "moduleHeads" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "observedDecls" false) (mem "observedRead" false) (mem "observedText" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "isDriverPin" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "parseSExp" false) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "KeyGate" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "InterfaceSection" false) (mem "readInterfaceGated" false) (mem "readInterfaceKey" false) (mem "cacheOfSections" false) (mem "interfaceFormatVersion" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" false) (mem "interfaceKeyOf" false) (mem "keysMatch" false) (mem "seedPreludeInterface" false) (mem "joinKey" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "readElabFileGated" false) (mem "readElabKeyGated" false) (mem "relocDecls" false) (mem "seedPreludeElab" false) (mem "heldPreludeEvCounter" false) (mem "binderSpan" false) (mem "ownedBinderSpan" false) (mem "BinderRun" true) (mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "PreludeDecls" true) (mem "PreludeTree" true) (mem "acceptedDeclsBody" false) (mem "declsKeyOf" false) (mem "SyntaxPart" true) (mem "checkModuleParts" false) (mem "encodeModuleDecls" false) (mem "readDeclsFramedGated" false) (mem "readModulePart" false) (mem "moduleDeclsGate" false))))
(DData Public "FileVerdict" () ((variant "FileLoaded" (ConPos)) (variant "FileMissing" (ConPos)) (variant "FileStale" (ConPos (TyCon "String"))) (variant "FileDisabled" (ConPos))) ())
(DData Public "SideFile" () ((variant "InterfaceFile" (ConPos)) (variant "TreesFile" (ConPos)) (variant "DeclsFile" (ConPos))) ())
(DData Public "PreludeInputs" () ((variant "PreludeInputs" (ConNamed (field "pnStdlibDir" (TyCon "String")) (field "pnRuntimeSrc" (TyCon "String")) (field "pnCoreSrc" (TyCon "String")) (field "pnCompiler" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "PreludeInputs")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$a0")) (rf "pnRuntimeSrc" (PVar "$der$a1")) (rf "pnCoreSrc" (PVar "$der$a2")) (rf "pnCompiler" (PVar "$der$a3"))) false) (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$b0")) (rf "pnRuntimeSrc" (PVar "$der$b1")) (rf "pnCoreSrc" (PVar "$der$b2")) (rf "pnCompiler" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DTypeSig false "preludeSourceHashesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "preludeSourceHashesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "preludeSourceHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeSourceHash" ((PVar "src")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "src")) (EUnOp "!" (EVar "preludeSourceHashesRef"))) (arm (PCon "Some" (PVar "h")) () (EVar "h")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "h") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeSourceHashesRef")) (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "src") (EVar "h")) (EUnOp "!" (EVar "preludeSourceHashesRef")))))) (DoExpr (EVar "h"))))))
(DTypeSig true "preludeInterfaceKey" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyCon "InterfaceKey"))))
(DFunDef false "preludeInterfaceKey" ((PVar "coreName") (PVar "inputs")) (EApp (EApp (EApp (EVar "interfaceKeyOf") (EVar "interfaceFormatVersion")) (EListLit (ETuple (ELit (LString "runtime.mdk")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (ETuple (EVar "coreName") (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc"))))) (EFieldAccess (EVar "inputs") "pnCompiler")))
(DTypeSig true "shippedInputs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "shippedInputs" ((PVar "stdlibDir") (PVar "rsrc") (PVar "csrc")) (EApp (EApp (EApp (EApp (EVar "shippedInputsFor") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))
(DTypeSig true "shippedInputsFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs"))))))
(DFunDef false "shippedInputsFor" ((PVar "compiler") (PVar "stdlibDir") (PVar "rsrc") (PVar "csrc")) (ERecordCreate "PreludeInputs" ((fa "pnStdlibDir" (EVar "stdlibDir")) (fa "pnRuntimeSrc" (EVar "rsrc")) (fa "pnCoreSrc" (EVar "csrc")) (fa "pnCompiler" (EVar "compiler")))))
(DTypeSig true "faultComponent" (TyFun (TyCon "InterfaceFault") (TyCon "String")))
(DFunDef false "faultComponent" ((PCon "WrongFormat" PWild)) (ELit (LString "format")))
(DFunDef false "faultComponent" ((PCon "Malformed" PWild)) (ELit (LString "file")))
(DFunDef false "faultComponent" ((PCon "StaleKey" (PVar "component"))) (EVar "component"))
(DTypeSig true "interfacesDisabled" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "interfacesDisabled" (PWild) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig false "verdictOfFile" (TyFun (TyCon "String") (TyFun (TyCon "FileVerdict") (TyFun (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")) (TyFun (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyVar "a")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "verdictOfFile" ((PVar "file") (PVar "absent") (PVar "keyOf") (PVar "read") (PVar "inputs")) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "file"))) (arm (PCon "Err" PWild) () (ETuple (EVar "absent") (EVar "None"))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "read") (EApp (EApp (EVar "freshKey") (EApp (EVar "keyOf") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))) (EVar "inputs"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (ETuple (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))) (EVar "None"))) (arm (PCon "Ok" (PVar "value")) () (ETuple (EVar "FileLoaded") (EApp (EVar "Some") (EVar "value"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "freshKey" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeInputs") (TyCon "KeyGate"))))
(DFunDef false "freshKey" ((PVar "expected") (PVar "inputs") (PVar "key")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString "")))) (EApp (EVar "Some") (EVar "otherCompiler")) (EIf (EVar "otherwise") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "readPreludeInterface" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EVar "interfaceSections") (EVar "inputs"))))
(DTypeSig false "interfaceSections" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "InterfaceSection")))))))
(DFunDef false "interfaceSections" ((PVar "inputs")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdki"))) (EVar "FileMissing")) (ELam ((PVar "key")) (EVar "key"))) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EVar "map") (ELam ((PVar "fr")) (EFieldAccess (EApp (EVar "fst") (EVar "fr")) "ifSections"))) (EApp (EApp (EVar "readInterfaceGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")))
(DTypeSig false "preludeVerdictRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeVerdictRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeInterface" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeVerdictRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "sections")) (EApp (EVar "interfaceSections") (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "sections") (arm (PCon "Some" (PVar "found")) () (EApp (EApp (EVar "seedPreludeInterface") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EApp (EVar "cacheOfSections") (EVar "found")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeVerdictRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "staleLine" (TyFun (TyCon "SideFile") (TyFun (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "staleLine" ((PCon "InterfaceFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude interface stale: checking stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "TreesFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude trees stale: elaborating stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "DeclsFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude decls stale: parsing stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" (PWild PWild) (EVar "None"))
(DTypeSig true "lastPreludeStaleLine" (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastPreludeStaleLine" (PWild) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "preludeVerdictRef"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "verdict")) () (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))))))
(DTypeSig false "readPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readPreludeDecls" ((PVar "inputs")) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EVar "interfaceHeaderFresh") (EVar "inputs"))) (ETuple (EVar "FileMissing") (EVar "None")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdkd"))) (EApp (EVar "FileStale") (ELit (LString "missing")))) (EVar "declsKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "readDeclsFramedGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "interfaceHeaderFresh" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "interfaceHeaderFresh" ((PVar "inputs")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readInterfaceKey") (EVar "text")) (arm (PCon "Ok" (PVar "key")) () (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString ""))) (EApp (EVar "isNone") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))))) (arm (PCon "Err" PWild) () (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeDeclsRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "takePreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "takePreludeDecls" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PCon "FileLoaded"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "True")) (arm (PCon "Some" (PTuple (PVar "seen") PWild)) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "False")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "covered")) (EApp (EVar "readPreludeDecls") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EMatch (EVar "covered") (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EApp (EVar "holdPreludeDecls") (EVar "inputs")) (EVar "body"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EVar "False"))))))))
(DTypeSig false "holdPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "holdPreludeDecls" ((PVar "inputs") (PVar "covered")) (EBlock (DoLet false false (PVar "decoded") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "value") (ELam (PWild) (EMatch (EFieldAccess (EVar "decoded") "value") (arm (PCon "Some" (PVar "pd")) () (EVar "pd")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "pd") (EMatch (EApp (EVar "acceptedDeclsBody") (EVar "covered")) (arm (PCon "Ok" (PVar "v")) () (EApp (EVar "Some") (EVar "v"))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))))))) (DoExpr (EVar "None")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "decoded")) (EApp (EVar "Some") (EVar "pd")))) (DoExpr (EVar "pd"))))))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdRuntime"))) (EVar "value"))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdCore"))) (EVar "value")))))
(DTypeSig false "registerPreludeTree" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PreludeDecls") (TyCon "PreludeTree")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "PreludeDecls"))) (TyCon "Unit")))))
(DFunDef false "registerPreludeTree" ((PVar "src") (PVar "pick") (PVar "value")) (EApp (EApp (EVar "registerPreludeDecls") (EVar "src")) (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PVar "pd")) (EApp (EVar "placed") (EApp (EVar "pick") (EVar "pd"))))) (EApp (EVar "value") (ELit LUnit))))))
(DTypeSig false "placed" (TyFun (TyCon "PreludeTree") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "placed" ((PVar "tree")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "reserveBinderOrdinals") (EFieldAccess (EVar "tree") "ptBinders"))) (DoExpr (EIf (EBinOp "==" (EVar "first") (EFieldAccess (EVar "tree") "ptBase")) (EFieldAccess (EVar "tree") "ptDecls") (EApp (EApp (EVar "relocDecls") (EBinOp "-" (EVar "first") (EFieldAccess (EVar "tree") "ptBase"))) (EFieldAccess (EVar "tree") "ptDecls"))))))
(DTypeSig true "preludeDeclsVerdict" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "preludeDeclsVerdict" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EApp (EVar "fst") (EApp (EVar "readPreludeDecls") (EVar "inputs"))))))
(DTypeSig true "reportStaleLine" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportStaleLine" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportStaleLine" ((PVar "stop") (PVar "staging") (PCon "Some" (PVar "msg"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "staleLinesReported")) (EBinOp "+" (EUnOp "!" (EVar "staleLinesReported")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "stop") (EVar "msg")) (EMatch (EVar "staging") (arm (PCon "Some" (PVar "stage")) () (EApp (EVar "stage") (EVar "msg"))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "otherCompiler"))) (ELit (LString ")")))) (EVar "msg"))))) (EApp (EVar "ePutStrLn") (EVar "msg"))) (arm (PCon "None") () (EBlock (DoExpr (EIf (EApp (EVar "not") (EUnOp "!" (EVar "otherCompilerReported"))) (EApp (EVar "ePutStrLn") (EVar "msg")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "otherCompilerReported")) (EVar "True"))))))))))
(DTypeSig false "otherCompiler" (TyCon "String"))
(DFunDef false "otherCompiler" () (ELit (LString "compiler")))
(DTypeSig true "otherCompilerReported" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "otherCompilerReported" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "staleLinesReported" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "staleLinesReported" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig true "preludeCompilerEnv" (TyCon "String"))
(DFunDef false "preludeCompilerEnv" () (ELit (LString "MEDAKA_PRELUDE_COMPILER")))
(DTypeSig false "readPreludeTrees" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab")))))))
(DFunDef false "readPreludeTrees" ((PVar "decode") (PVar "inputs")) (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdke"))) (EVar "FileMissing")) (EVar "elabKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EIf (EVar "decode") (EApp (EApp (EVar "map") (ELam ((PVar "kv")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "kv"))))) (EApp (EApp (EVar "readElabFileGated") (EVar "gate")) (EVar "text"))) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EApp (EApp (EVar "readElabKeyGated") (EVar "gate")) (EVar "text")))))) (EVar "inputs"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EVar "None")) (EVar "value"))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "FileLoaded") () (EApp (EApp (EApp (EVar "withInterface") (EVar "decode")) (EVar "inputs")) (EVar "held"))) (arm PWild () (ETuple (EVar "verdict") (EVar "None")))))))
(DTypeSig false "withInterface" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "PreludeElab")) (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab"))))))))
(DFunDef false "withInterface" ((PVar "decode") (PVar "inputs") (PVar "value")) (EMatch (EIf (EVar "decode") (EApp (EVar "loadPreludeInterface") (EVar "inputs")) (EApp (EVar "readPreludeInterface") (EVar "inputs"))) (arm (PCon "FileLoaded") () (ETuple (EVar "FileLoaded") (EVar "value"))) (arm (PCon "FileMissing") () (ETuple (EApp (EVar "FileStale") (ELit (LString "interface"))) (EVar "None"))) (arm (PCon "FileStale" (PVar "component")) () (ETuple (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString "")))) (EVar "None"))) (arm (PCon "FileDisabled") () (ETuple (EVar "FileDisabled") (EVar "None")))))
(DTypeSig false "preludeTreesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeTreesRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeElab" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EVar "readPreludeTrees") (EVar "True")) (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "value") (arm (PCon "Some" (PVar "pe")) () (EApp (EApp (EVar "seedPreludeElab") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "pe"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeTreesRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "treesLoaded" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "treesLoaded" ((PLit LUnit)) (EApp (EVar "isSome") (EUnOp "!" (EVar "preludeTreesRef"))))
(DTypeSig true "withHeldPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "withHeldPrelude" ((PVar "coreDecls") (PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "held") PWild)) () (EIf (EBinOp "==" (EApp (EVar "length") (EVar "coreDecls")) (EApp (EVar "length") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "held") "pnCoreSrc")))) (EApp (EApp (EVar "keyedInputs") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "held") "pnRuntimeSrc")) (EFieldAccess (EVar "held") "pnCoreSrc"))) (EVar "inputs")) (EVar "inputs"))) (arm (PCon "None") () (EVar "inputs"))))
(DTypeSig false "keyedInputs" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "keyedInputs" ((PVar "key") (PVar "inputs")) (ERecordUpdate (EVar "inputs") ((fa "diPreludeKey" (EApp (EVar "Some") (EVar "key"))))))
(DTypeSig true "checkPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "checkPreludeElab" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EApp (EVar "readPreludeTrees") (EVar "False")) (EVar "inputs"))))
(DTypeSig true "moduleInterfacePath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleInterfacePath" ((PVar "modulePath")) (EBinOp "++" (EVar "modulePath") (ELit (LString "i"))))
(DTypeSig true "stdlibModulePaths" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stdlibModulePaths" ((PVar "root")) (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "S.replaceFirst") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdk"))))) (EBinOp "++" (EListLit (ELit (LString "core")) (ELit (LString "runtime"))) (EApp (EVar "availableModuleIds") (EVar "root")))))
(DTypeSig true "stdlibRootOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdlibRootOf" ((PVar "modulePath")) (EApp (EApp (EVar "climbToRoot") (ELit (LInt 8))) (EApp (EVar "dirOf") (EVar "modulePath"))))
(DTypeSig false "climbToRoot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "climbToRoot" ((PVar "fuel") (PVar "dir")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EBinOp "==" (EVar "dir") (ELit (LString "")))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EVar "None") (EIf (EApp (EVar "holdsPrelude") (EVar "dir")) (EApp (EVar "Some") (EVar "dir")) (EIf (EVar "otherwise") (EApp (EApp (EVar "climbToRoot") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EApp (EVar "dirOf") (EVar "dir"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "holdsPrelude" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "holdsPrelude" ((PVar "dir")) (EMatch (ETuple (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "runtime.mdk")))) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "core.mdk"))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "moduleIdUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "moduleIdUnder" ((PVar "root") (PVar "modulePath")) (EBlock (DoLet false false (PVar "below") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "S.startsWith") (EVar "below")) (EVar "modulePath")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "S.replaceFirst") (ELit (LString "/"))) (ELit (LString "."))) (EApp (EVar "stripMdk") (EApp (EApp (EVar "S.drop") (EApp (EVar "S.byteLength") (EVar "below"))) (EVar "modulePath"))))) (EVar "None")))))
(DTypeSig true "stdlibModuleParser" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "ModuleParser"))))))
(DFunDef false "stdlibModuleParser" ((PVar "enabled") (PVar "notice") (PVar "inputs")) (EApp (EApp (EVar "shippedModuleParser") (EVar "notice")) (EIf (EVar "enabled") (EApp (EVar "Some") (EVar "inputs")) (EVar "None"))))
(DTypeSig true "shippedModuleParser" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "PreludeInputs")) (TyEffect ("IO") None (TyCon "ModuleParser")))))
(DFunDef false "shippedModuleParser" ((PVar "notice") (PVar "inputs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EApp (EVar "partReader") (ELam (PWild) (EVar "WholePart"))) (EVar "notice")) (EVar "inputs")) (EVar "sourcePart"))) (DoExpr (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "read") (EVar "path")) (EVar "src")))))))
(DTypeSig false "sourcePart" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyTuple (TyCon "SyntaxPart") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "sourcePart" (PWild (PVar "src")) (EApp (EApp (EVar "map") (ELam ((PVar "decls")) (ETuple (EVar "WholePart") (EVar "decls")))) (EApp (EVar "parseLocatedResult") (EVar "src"))))
(DTypeSig true "savedSyntaxFile" (TyFun (TyCon "InterfaceKey") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "savedSyntaxFile" ((PVar "key") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "encodeModuleDecls") (EVar "key")) (EApp (EVar "importsOf") (EVar "decls"))) (EApp (EVar "headsOfModule") (EVar "decls"))) (EVar "decls")))
(DTypeSig true "savedHeadsFile" (TyFun (TyCon "InterfaceKey") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "savedHeadsFile" ((PVar "key") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "encodeModuleDecls") (EVar "key")) (EApp (EVar "importsOf") (EVar "decls"))) (EApp (EVar "headsOfModule") (EVar "decls"))) (EListLit)))
(DTypeSig false "headsOfModule" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "headsOfModule" ((PVar "decls")) (EApp (EApp (EApp (EVar "moduleHeads") (EVar "isDriverPin")) (EApp (EVar "exportedValueNames") (EVar "decls"))) (EVar "decls")))
(DTypeSig false "importsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "importsOf" ((PVar "decls")) (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "declUseIds") (EVar "decl")))))) (EVar "decls")))
(DData Public "PartLoad" () ((variant "PartLoad" (ConNamed (field "plPartial" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (field "plWhole" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))) ())
(DTypeSig true "newPartLoad" (TyFun (TyCon "Unit") (TyCon "PartLoad")))
(DFunDef false "newPartLoad" (PWild) (ERecordCreate "PartLoad" ((fa "plPartial" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "plWhole" (EApp (EVar "Ref") (EVar "omEmpty"))))))
(DTypeSig true "partialPaths" (TyFun (TyCon "PartLoad") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "partialPaths" ((PVar "state")) (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "state") "plPartial"))))
(DTypeAlias true "StoredHeads" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DTypeSig true "noStoredHeads" (TyCon "StoredHeads"))
(DFunDef false "noStoredHeads" (PWild PWild) (EVar "None"))
(DTypeSig true "stdlibPartParser" (TyFun (TyCon "SyntaxPart") (TyFun (TyCon "StoredHeads") (TyFun (TyCon "String") (TyFun (TyCon "PartLoad") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "ModuleParser")))))))))
(DFunDef false "stdlibPartParser" ((PVar "part") (PVar "stored") (PVar "entry") (PVar "state") (PVar "notice") (PVar "inputs")) (EBlock (DoLet false false (PVar "entryFile") (EApp (EVar "canonicalOrSelf") (EVar "entry"))) (DoLet false true (PVar "unsaved") (ELam ((PVar "path")) (ELam ((PVar "src")) (EMatch (EVar "part") (arm (PCon "HeadsPart") ((GBool (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "path")) (EVar "entryFile")))) (EMatch (EApp (EApp (EVar "stored") (EVar "path")) (EVar "src")) (arm (PCon "Some" (PVar "heads")) () (EApp (EVar "Ok") (ETuple (EVar "HeadsPart") (EVar "heads")))) (arm (PCon "None") () (EApp (EApp (EVar "sourcePart") (EVar "path")) (EVar "src"))))) (arm PWild () (EApp (EApp (EVar "sourcePart") (EVar "path")) (EVar "src"))))))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EApp (EVar "partReader") (ELam ((PVar "file")) (EIf (EBinOp "==" (EVar "file") (EVar "entryFile")) (EVar "WholePart") (EVar "part")))) (EVar "notice")) (EApp (EVar "Some") (EVar "inputs"))) (EVar "unsaved"))) (DoExpr (ELam ((PVar "path") (PVar "src")) (EMatch (EApp (EApp (EVar "read") (EVar "path")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PCon "WholePart") (PVar "decls"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "plWhole")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (ETuple (EVar "src") (EVar "decls"))) (EUnOp "!" (EFieldAccess (EVar "state") "plWhole"))))) (DoExpr (EApp (EVar "Ok") (EVar "decls"))))) (arm (PCon "Ok" (PTuple (POr (PCon "ImportsPart") (PCon "HeadsPart")) (PVar "decls"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "plPartial")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (ETuple (EVar "src") (EVar "decls"))) (EUnOp "!" (EFieldAccess (EVar "state") "plPartial"))))) (DoExpr (EApp (EVar "Ok") (EVar "decls"))))))))))
(DTypeSig true "loadAfter" (TyFun (TyCon "PartLoad") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ModuleParser") (TyCon "ModuleParser")))))
(DFunDef false "loadAfter" ((PVar "state") (PVar "keep") (PVar "whole") (PVar "path") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "state") "plWhole"))) (arm (PCon "Some" (PTuple (PVar "text") (PVar "decls"))) ((GBool (EBinOp "==" (EVar "text") (EVar "src")))) (EApp (EVar "Ok") (EVar "decls"))) (arm PWild () (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "state") "plPartial"))) (arm (PCon "Some" (PTuple (PVar "text") (PVar "decls"))) ((GBool (EBinOp "&&" (EApp (EVar "keep") (EVar "path")) (EBinOp "==" (EVar "text") (EVar "src"))))) (EApp (EVar "Ok") (EVar "decls"))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PVar "decls")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "plPartial")) (EApp (EApp (EVar "omDelete") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "state") "plPartial"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "plWhole")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (ETuple (EVar "src") (EVar "decls"))) (EUnOp "!" (EFieldAccess (EVar "state") "plWhole"))))) (DoExpr (EVar "decls"))))) (EApp (EApp (EVar "whole") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "wholeAfter" (TyFun (TyCon "PartLoad") (TyFun (TyCon "ModuleParser") (TyCon "ModuleParser"))))
(DFunDef false "wholeAfter" ((PVar "state")) (EApp (EApp (EVar "loadAfter") (EVar "state")) (ELam (PWild) (EVar "False"))))
(DTypeSig true "noticeOnce" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "noticeOnce" ((PVar "notice")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (ELam ((PVar "msg")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "msg")) (EUnOp "!" (EVar "seen")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "msg") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "notice") (EVar "msg")))) (ELit LUnit))))))
(DTypeSig false "partReader" (TyFun (TyFun (TyCon "String") (TyCon "SyntaxPart")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "PreludeInputs")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyTuple (TyCon "SyntaxPart") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyEffect ("IO") None (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyTuple (TyCon "SyntaxPart") (TyApp (TyCon "List") (TyCon "Decl")))))))))))))
(DFunDef false "partReader" ((PVar "partOf") (PVar "notice") (PVar "inputs") (PVar "unsaved")) (EBlock (DoLet false false (PVar "enabled") (EApp (EVar "not") (EApp (EVar "interfacesDisabled") (ELit LUnit)))) (DoExpr (EMatch (EVar "inputs") (arm (PCon "Some" (PVar "prelude")) ((GBool (EBinOp "&&" (EVar "enabled") (EBinOp "/=" (EFieldAccess (EVar "prelude") "pnCompiler") (ELit (LString "")))))) (EMatch (EApp (EVar "canonicalizePath") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (arm (PCon "Err" PWild) () (EVar "unsaved")) (arm (PCon "Ok" (PVar "root")) () (ELam ((PVar "path") (PVar "src")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "savedSyntax") (EVar "partOf")) (EVar "notice")) (EVar "root")) (EFieldAccess (EVar "prelude") "pnCompiler")) (EVar "path")) (EVar "src")) (arm (PCon "Some" (PVar "read")) () (EApp (EVar "Ok") (EVar "read"))) (arm (PCon "None") () (EApp (EApp (EVar "unsaved") (EVar "path")) (EVar "src")))))))) (arm PWild () (EVar "unsaved"))))))
(DTypeSig false "savedSyntax" (TyFun (TyFun (TyCon "String") (TyCon "SyntaxPart")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "SyntaxPart") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))
(DFunDef false "savedSyntax" ((PVar "partOf") (PVar "notice") (PVar "root") (PVar "compiler") (PVar "path") (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "canonicalizePath") (EVar "path")))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "moduleIdUnder") (EVar "root")) (EVar "file"))) (ELam ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EBinOp "++" (EVar "file") (ELit (LString "d")))))) (ELam ((PVar "text")) (ELet false (PVar "part") (EApp (EVar "partOf") (EVar "file")) (EMatch (EApp (EApp (EApp (EVar "readModulePart") (EVar "part")) (EApp (EApp (EApp (EVar "moduleDeclsGate") (EVar "mid")) (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (EVar "compiler"))) (EVar "text")) (arm (PCon "Ok" (PTuple PWild (PVar "decls"))) () (EApp (EVar "Some") (ETuple (EVar "part") (EVar "decls")))) (arm (PCon "Err" (PCon "StaleKey" (PLit (LString "sources")))) () (EVar "None")) (arm (PCon "Err" (PCon "StaleKey" (PVar "component"))) ((GBool (EBinOp "==" (EVar "component") (EVar "otherCompiler")))) (EBlock (DoExpr (EApp (EVar "notice") (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib/*.mdkd stale (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString "): parsing sources"))))) (DoExpr (EVar "None")))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EVar "notice") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib/")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "S.replaceFirst") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdkd stale ("))) (EApp (EVar "$core.display") (EApp (EVar "faultComponent") (EVar "fault")))) (ELit (LString "): parsing source"))))) (DoExpr (EVar "None"))))))))))))))
(DData Public "LoadedModule" () ((variant "LoadedModule" (ConNamed (field "lmId" (TyCon "String")) (field "lmPath" (TyCon "String")) (field "lmSource" (TyCon "String")) (field "lmImports" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "probeText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "probeText" ((PVar "ids")) (EBlock (DoLet false false (PVar "imports") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "p")))) (ELit (LString " as P"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "fst") (EVar "p"))))) (ELit (LString ""))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 1)) (EApp (EVar "length") (EVar "ids")) true)) (EVar "ids")))) (DoExpr (EApp (EVar "joinNl") (EBinOp "++" (EVar "imports") (EListLit (ELit (LString "main = 1 + 2")) (ELit (LString ""))))))))
(DData Public "Probe" () ((variant "Probe" (ConNamed (field "pbEntry" (TyCon "String")) (field "pbRoots" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "withProbe" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Probe") (TyEffect ("IO") (Some "e") (TyVar "a"))) (TyEffect ("IO") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))))))
(DFunDef false "withProbe" ((PVar "root") (PVar "ids") (PVar "body")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot make a scratch directory: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "S.trim") (EVar "out"))) (DoLet false false (PVar "entry") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "probe.mdk")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "entry")) (EApp (EVar "probeText") (EVar "ids"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the scratch directory is empty"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write `")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "entry")) (EVar "e")))) (ELit (LString ""))))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "body") (ERecordCreate "Probe" ((fa "pbEntry" (EVar "entry")) (fa "pbRoots" (EListLit (EVar "dir") (EVar "root"))))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the entry is absent only if the body removed it"))) (EApp (EVar "removeFile") (EVar "entry")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the directory is empty once the entry is removed"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EApp (EVar "Ok") (EVar "result")))))))))))
(DTypeSig true "loadModuleClosure" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LoadedModule")))))))
(DFunDef false "loadModuleClosure" ((PVar "root") (PVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "withProbe") (EVar "root")) (EVar "ids")) (ELam ((PVar "probe")) (EApp (EVar "loadProbe") (EVar "probe"))))) (ELam ((PVar "loaded")) (EVar "loaded"))))
(DTypeSig false "loadProbe" (TyFun (TyCon "Probe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LoadedModule"))))))
(DFunDef false "loadProbe" ((PVar "probe")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EApp (EVar "Ref") (EVar "omEmpty"))) (ELam (PWild) (EVar "None"))) (EFieldAccess (EVar "probe") "pbEntry")) (EFieldAccess (EVar "probe") "pbRoots"))) (DoExpr (EMatch (EFieldAccess (EVar "load") "jlResult") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "loadErrorMessage") (EVar "e")))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EApp (EApp (EVar "traverse") (EApp (EVar "loadedFrom") (EFieldAccess (EVar "load") "jlSources"))) (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "/=" (EFieldAccess (EVar "m") "path") (EFieldAccess (EVar "probe") "pbEntry")))) (EVar "mods"))))))))
(DTypeSig false "loadedFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "LoadedDecls") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LoadedModule")))))
(DFunDef false "loadedFrom" ((PVar "sources") (PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "path" None) (rf "decls" None)) false)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the load returned no source for `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`"))))) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "Ok") (ERecordCreate "LoadedModule" ((fa "lmId" (EVar "mid")) (fa "lmPath" (EVar "path")) (fa "lmSource" (EVar "src")) (fa "lmImports" (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls"))))))))))
(DTypeSig true "moduleFileKeys" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyApp (TyCon "List") (TyCon "FileKey")))))
(DFunDef false "moduleFileKeys" ((PVar "inputs") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "fileKeysFromDigests") (EVar "sha256Hex")) (EVar "moduleFormatVersion")) (EListLit (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc")))) (EFieldAccess (EVar "inputs") "pnCompiler")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "lmId") (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource")) (EFieldAccess (EVar "m") "lmImports")))) (EVar "mods"))))
(DTypeSig true "moduleFileVerdict" (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict")))))
(DFunDef false "moduleFileVerdict" ((PVar "key") (PVar "modulePath")) (EApp (EApp (EApp (EVar "headerVerdict") (EVar "factsFileCodec")) (EVar "key")) (EApp (EVar "moduleInterfacePath") (EVar "modulePath"))))
(DTypeSig false "headerVerdict" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict"))))))
(DFunDef false "headerVerdict" ((PVar "codec") (PVar "key") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "FileMissing")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EApp (EVar "headerVerdictOf") (EVar "codec")) (EVar "key")) (EVar "text")))))
(DTypeSig false "headerVerdictOf" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyCon "FileVerdict")))))
(DFunDef false "headerVerdictOf" ((PVar "codec") (PVar "key") (PVar "text")) (EMatch (EApp (EApp (EVar "readModuleFileKeyWith") (EVar "codec")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" (PVar "stored")) () (EMatch (EApp (EApp (EVar "keyDifference") (EVar "key")) (EVar "stored")) (arm (PCon "Some" (PVar "component")) () (EApp (EVar "FileStale") (EVar "component"))) (arm (PCon "None") () (EVar "FileLoaded"))))))
(DTypeSig true "moduleFileVerdicts" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileVerdict"))))))))
(DFunDef false "moduleFileVerdicts" ((PVar "inputs") (PVar "root") (PVar "modulePaths")) (EMatch (EApp (EApp (EApp (EVar "loadedVerdicts") (EVar "inputs")) (EVar "root")) (EVar "modulePaths")) (arm (PCon "Some" (PVar "verdicts")) () (EVar "verdicts")) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EApp (EApp (EVar "aloneVerdict") (EVar "inputs")) (EVar "root")) (EVar "p"))))) (EVar "modulePaths")))))
(DTypeSig false "loadedVerdicts" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileVerdict")))))))))
(DFunDef false "loadedVerdicts" ((PVar "inputs") (PVar "root") (PVar "modulePaths")) (EMatch (EApp (EApp (EVar "loadModuleClosure") (EVar "root")) (EApp (EApp (EVar "filterMap") (EApp (EVar "moduleIdUnder") (EVar "root"))) (EVar "modulePaths"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "mods")) () (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "mods"))) (EApp (EApp (EVar "moduleFileKeys") (EVar "inputs")) (EVar "mods")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EApp (EApp (EVar "verdictAmong") (EVar "keys")) (EVar "root")) (EVar "p"))))) (EVar "modulePaths"))))))))
(DTypeSig false "aloneVerdict" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict"))))))
(DFunDef false "aloneVerdict" ((PVar "inputs") (PVar "root") (PVar "path")) (EMatch (EApp (EApp (EApp (EVar "loadedVerdicts") (EVar "inputs")) (EVar "root")) (EListLit (EVar "path"))) (arm (PCon "Some" (PList (PTuple PWild (PVar "verdict")))) () (EVar "verdict")) (arm PWild () (EApp (EVar "FileStale") (ELit (LString "source"))))))
(DTypeSig false "verdictAmong" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKey"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict"))))))
(DFunDef false "verdictAmong" ((PVar "keys") (PVar "root") (PVar "path")) (EMatch (EApp (EApp (EVar "moduleIdUnder") (EVar "root")) (EVar "path")) (arm (PCon "None") () (EApp (EVar "FileStale") (ELit (LString "source")))) (arm (PCon "Some" (PVar "mid")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "keys")) (arm (PCon "None") () (EApp (EVar "FileStale") (ELit (LString "source")))) (arm (PCon "Some" (PVar "key")) () (EMatch (EApp (EVar "readFile") (EApp (EVar "moduleInterfacePath") (EVar "path"))) (arm (PCon "Err" PWild) () (EVar "FileMissing")) (arm (PCon "Ok" (PVar "facts")) () (EMatch (EApp (EApp (EApp (EVar "headerVerdictOf") (EVar "factsFileCodec")) (EVar "key")) (EVar "facts")) (arm (PCon "FileLoaded") () (EMatch (EApp (EVar "readFile") (EBinOp "++" (EVar "path") (ELit (LString "e")))) (arm (PCon "Err" PWild) () (EApp (EVar "FileStale") (ELit (LString "marked trees (.mdke) missing")))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "receiver") (ERecordCreate "ModuleKey" ((fa "mkModule" (EVar "mid")) (fa "mkSource" (ELit (LString ""))) (fa "mkImports" (EListLit)) (fa "mkGraph" (ELit (LString "")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "decodeModuleFileGatedWith") (EApp (EVar "treeFileCodec") (EVar "facts"))) (EApp (EVar "keyDifference") (EVar "key"))) (EVar "receiver")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "marked trees (.mdke) ")) (EApp (EVar "$core.display") (EApp (EVar "faultComponent") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "syntaxVerdict") (EVar "key")) (EVar "path"))))))))) (arm (PVar "other") () (EVar "other"))))))))))
(DTypeSig false "syntaxVerdict" (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict")))))
(DFunDef false "syntaxVerdict" ((PVar "key") (PVar "path")) (EMatch (EApp (EVar "readFile") (EBinOp "++" (EVar "path") (ELit (LString "d")))) (arm (PCon "Err" PWild) () (EApp (EVar "FileStale") (ELit (LString "parsed declarations (.mdkd) missing")))) (arm (PCon "Ok" (PVar "syntax")) () (EMatch (EApp (EApp (EVar "checkModuleParts") (EApp (EApp (EApp (EVar "moduleDeclsGate") (EFieldAccess (EVar "key") "fkModule")) (EFieldAccess (EVar "key") "fkSource")) (EFieldAccess (EVar "key") "fkCompiler"))) (EVar "syntax")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "parsed declarations (.mdkd) ")) (EApp (EVar "$core.display") (EApp (EVar "faultComponent") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EVar "FileLoaded"))))))
(DTypeSig true "highWaterOfSections" (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyCon "Int")))
(DFunDef false "highWaterOfSections" ((PVar "sections")) (EApp (EApp (EApp (EVar "fold") (EVar "max")) (ELit (LInt 0))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "s") "msInterface") "miExistentials") (EFieldAccess (EFieldAccess (EVar "s") "msInterface") "miPatternAuth")))) (EVar "sections"))))
(DTypeSig true "driveJoin" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "driveJoin" (PWild) (EBlock (DoLet false false (PVar "gctx") (EApp (EVar "probeGraphCtx") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "populateEffectDomainsGraph") (EVar "gctx")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EVar "ioJoinAtoms") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomains") "value")) (EFieldAccess (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)) "diIoJoinGrants")))))
(DTypeSig true "seedCheckedLibraries" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "ServedLibraries")))))))
(DFunDef false "seedCheckedLibraries" ((PVar "stop") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "notice")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "stop")) (EVar "None")) (EVar "notice"))) (DoExpr (EVar "served"))))
(DTypeSig true "seedCheckedNotice" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "ServedLibraries") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "seedCheckedNotice" ((PVar "inputs") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedModuleFiles") (EApp (EApp (EVar "FactFiles") (EVar "None")) (EVar "None"))) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (ETuple (ERecordCreate "ServedLibraries" ((fa "slIds" (EApp (EVar "omKeys") (EFieldAccess (EVar "done") "sdSeeded"))) (fa "slDiags" (EFieldAccess (EVar "done") "sdCarried")))) (EApp (EVar "moduleStaleLine") (EApp (EVar "reverse") (EFieldAccess (EVar "done") "sdVerdicts")))))))
(DTypeSig true "seedNamedLibraries" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "ServedLibraries") (TyApp (TyCon "OrdMap") (TyCon "String"))))))))))
(DFunDef false "seedNamedLibraries" ((PVar "notice") (PVar "maker") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EApp (EApp (EVar "libraryIdentities") (EVar "maker")) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedModuleFiles") (EApp (EApp (EVar "FactFiles") (EVar "None")) (EApp (EVar "Some") (EVar "named")))) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EVar "each") (EVar "notice")) (EApp (EVar "toList") (EApp (EVar "moduleStaleLine") (EApp (EVar "reverse") (EFieldAccess (EVar "done") "sdVerdicts")))))) (DoExpr (ETuple (ERecordCreate "ServedLibraries" ((fa "slIds" (EApp (EVar "omKeys") (EFieldAccess (EVar "done") "sdSeeded"))) (fa "slDiags" (EFieldAccess (EVar "done") "sdCarried")))) (EFieldAccess (EVar "done") "sdSeeded")))))
(DTypeSig false "servedHeads" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))
(DFunDef false "servedHeads" ((PVar "inputs") (PVar "served") (PVar "loaded")) (EBlock (DoLet false false (PVar "headed") (EApp (EApp (EApp (EVar "headedOf") (EVar "inputs")) (EVar "served")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "headsBefore") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (ELam (PWild) (EVar "False"))) (EVar "loaded")))))
(DTypeSig false "headedOf" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "headedOf" ((PVar "inputs") (PVar "served") (PVar "loaded")) (EBlock (DoLet false false (PVar "seeded") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "served") "slIds")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "headedAmong") (EVar "inputs")) (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "seeded")))) (EVar "loaded")))))
(DTypeSig true "headedAmong" (TyFun (TyCon "DriveInputs") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "headedAmong" ((PVar "inputs") (PVar "eligible") (PVar "loaded")) (EBlock (DoLet false false (PVar "capture") (EApp (EApp (EVar "captureModulesOf") (EVar "inputs")) (EVar "None"))) (DoLet false false (PVar "sharers") (EApp (EVar "symbolSharers") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "loaded")))) (DoExpr (EApp (EApp (EVar "headedModules") (ELam ((PVar "mid")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "eligible") (EVar "mid")) (EApp (EApp (EApp (EVar "fileServable") (EFieldAccess (EVar "inputs") "diSibling")) (EVar "capture")) (EVar "mid"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "sharers")))))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EFieldAccess (EVar "m") "decls")))))) (EVar "loaded"))))))
(DTypeSig true "servedFromHeads" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))))
(DFunDef false "servedFromHeads" ((PVar "inputs") (PVar "served") (PVar "partial") (PVar "loaded")) (EBlock (DoLet false false (PVar "headed") (EApp (EApp (EApp (EVar "headedOf") (EVar "inputs")) (EVar "served")) (EVar "loaded"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "omFromNames") (EVar "partial")) (EVar "omEmpty"))) (DoLet false false (PVar "checkedAsHeads") (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "path")) (EVar "read")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "headed")))))) (EApp (EVar "initList") (EVar "loaded"))) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "path")) (EVar "read")))) (EApp (EVar "last") (EVar "loaded"))))) (DoExpr (EIf (EBinOp "||" (EVar "checkedAsHeads") (EApp (EVar "isSome") (EUnOp "!" (EVar "selectedProfile")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "headsBefore") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (ELam ((PVar "path")) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EVar "loaded")))))))
(DTypeSig true "readAsLoaded" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "readAsLoaded" ((PVar "loaded") (PVar "held")) (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (ETuple (EFieldAccess (EVar "m") "path") (EVar "src")))) (EApp (EVar "loadedSourceOf") (EFieldAccess (EVar "m") "path"))))) (EVar "loaded"))) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "Some") (EVar "src"))) (arm (PCon "None") () (EApp (EVar "held") (EVar "path"))))))))
(DTypeSig true "servedHeadsUnlessProfile" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "LoadedDecls")))))))
(DFunDef false "servedHeadsUnlessProfile" ((PVar "inputs") (PVar "served") (PVar "loaded")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "servedHeads") (EVar "inputs")) (EVar "served")) (EVar "loaded")))) (arm (PCon "Some" PWild) () (EVar "None"))))
(DTypeSig true "headsBefore" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))
(DFunDef false "headsBefore" ((PVar "heads") (PVar "already") (PVar "loaded")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PList (PVar "entry"))) (EListLit (EVar "entry"))) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoLet false false (PVar "kept") (EIf (EBinOp "&&" (EApp (EVar "heads") (EFieldAccess (EVar "m") "modId")) (EApp (EVar "not") (EApp (EVar "already") (EFieldAccess (EVar "m") "path")))) (EApp (EVar "headsOfModule") (EFieldAccess (EVar "m") "decls")) (EFieldAccess (EVar "m") "decls"))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "m") ((fa "decls" (EVar "kept")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "loaded"))))
(DTypeSig false "seedModuleFiles" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "SeedState")))))))
(DFunDef false "seedModuleFiles" ((PVar "source") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedFilesFrom") (EVar "source")) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EVar "forgetModuleInterfaces") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "done") "sdSeeded")) (EVar "None") (EApp (EVar "Some") (EVar "mid"))))) (EFieldAccess (EVar "done") "sdVerdicts")))) (DoExpr (EVar "done"))))
(DData Abstract "FactReceipt" () ((variant "FactReceipt" (ConPos (TyCon "String") (TyCon "FileKey") (TyCon "Int") (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "TcDiag"))))) ())
(DData Private "FactMemo" () ((variant "FactMemo" (ConPos (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")) (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")))))) ())
(DData Private "SeedFiles" () ((variant "FactFiles" (ConPos (TyApp (TyCon "Option") (TyCon "FactMemo")) (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "String"))))) (variant "TreeFiles" (ConPos (TyCon "Int") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "LoadedModule") (TyFun (TyCon "FileKey") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (variant "StoreFacts" (ConPos (TyFun (TyCon "FileKey") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))) ())
(DTypeSig true "seedSessionFacts" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String")))))))))
(DFunDef false "seedSessionFacts" ((PVar "cache") (PVar "notice") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cache")) (EVar "omEmpty"))) (DoExpr (EVar "omEmpty"))) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedFilesFrom") (EApp (EApp (EVar "FactFiles") (EApp (EVar "Some") (EApp (EApp (EVar "FactMemo") (EUnOp "!" (EVar "cache"))) (EVar "kept")))) (EVar "None"))) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cache")) (EUnOp "!" (EVar "kept")))) (DoExpr (EMatch (EApp (EVar "moduleStaleLine") (EApp (EApp (EVar "filter") (EVar "editorFileNotice")) (EApp (EVar "reverse") (EFieldAccess (EVar "done") "sdVerdicts")))) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "notice") (EVar "msg"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EFieldAccess (EVar "done") "sdSeeded")))))
(DTypeSig false "editorFileNotice" (TyFun (TyTuple (TyCon "String") (TyCon "FileVerdict")) (TyCon "Bool")))
(DFunDef false "editorFileNotice" ((PTuple PWild (PCon "FileStale" (PLit (LString "source"))))) (EVar "False"))
(DFunDef false "editorFileNotice" ((PTuple PWild (PCon "FileStale" (PLit (LString "imports"))))) (EVar "False"))
(DFunDef false "editorFileNotice" (PWild) (EVar "True"))
(DTypeSig true "seedStdlibTreeFiles" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String")))))))))
(DFunDef false "seedStdlibTreeFiles" ((PVar "stop") (PVar "inputs") (PVar "owned") (PVar "loaded") (PVar "desugared")) (EMatch (EApp (EVar "heldPreludeEvCounter") (ELit LUnit)) (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "floor")) () (EBlock (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedFilesFrom") (EApp (EApp (EApp (EApp (EApp (EVar "TreeFiles") (EVar "floor")) (EApp (EApp (EVar "omFromPairs") (EVar "desugared")) (EVar "omEmpty"))) (ELam ((PVar "m") PWild) (EFieldAccess (EVar "m") "lmPath"))) (EVar "omEmpty")) (EVar "omEmpty"))) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "stop")) (EVar "None")) (EApp (EVar "moduleStaleLine") (EApp (EVar "reverse") (EFieldAccess (EVar "done") "sdVerdicts"))))) (DoExpr (EFieldAccess (EVar "done") "sdSeeded"))))))
(DTypeSig false "seedFilesFrom" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "SeedState")))))))
(DFunDef false "seedFilesFrom" ((PVar "source") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (EVar "emptySeed") (EBlock (DoLet false false (PVar "mods") (EApp (EApp (EApp (EVar "stdlibModulesOf") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EVar "seedModules") (EVar "source")) (EApp (EApp (EVar "zip") (EVar "mods")) (EApp (EApp (EVar "moduleFileKeys") (EVar "inputs")) (EVar "mods"))))))))
(DTypeSig false "emptySeed" (TyCon "SeedState"))
(DFunDef false "emptySeed" () (ERecordCreate "SeedState" ((fa "sdSeeded" (EVar "omEmpty")) (fa "sdAgreeing" (EVar "omEmpty")) (fa "sdExpected" (EVar "omEmpty")) (fa "sdCarried" (EVar "omEmpty")) (fa "sdHigh" (ELit (LInt 0))) (fa "sdVerdicts" (EListLit)))))
(DTypeSig false "seedModules" (TyFun (TyCon "SeedFiles") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey"))) (TyEffect ("IO") None (TyCon "SeedState")))))
(DFunDef false "seedModules" ((PVar "source") (PVar "keyed")) (EApp (EApp (EApp (EApp (EVar "seedModulesAfter") (EVar "emptySeed")) (EVar "source")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EFieldAccess (EApp (EVar "fst") (EVar "p")) "lmId"))) (EVar "keyed"))) (EVar "omEmpty"))) (EVar "keyed")))
(DTypeSig false "seedModulesAfter" (TyFun (TyCon "SeedState") (TyFun (TyCon "SeedFiles") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey"))) (TyEffect ("IO") None (TyCon "SeedState")))))))
(DFunDef false "seedModulesAfter" ((PVar "before") PWild PWild (PList)) (EVar "before"))
(DFunDef false "seedModulesAfter" ((PVar "before") (PVar "source") (PVar "ids") (PVar "keyed")) (EBlock (DoLet false false (PVar "join") (EApp (EVar "driveJoin") (ELit LUnit))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EApp (EVar "seedOne") (EVar "source")) (EVar "join")) (EVar "ids"))) (EVar "before")) (EVar "keyed"))) (DoExpr (EApp (EVar "raiseHighWaterTo") (EFieldAccess (EVar "done") "sdHigh"))) (DoExpr (EVar "done"))))
(DTypeSig true "seedStoredFactFiles" (TyFun (TyFun (TyCon "FileKey") (TyCon "String")) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "FactSeed"))))))))))
(DFunDef false "seedStoredFactFiles" ((PVar "base") (PVar "inputs") (PVar "owned") (PVar "libraries") (PVar "saved") (PVar "loaded") (PVar "desugared")) (EBlock (DoLet false false (PVar "mods") (EApp (EApp (EVar "filterMap") (EVar "loadedModuleOf")) (EApp (EVar "initList") (EVar "loaded")))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "omFromPairs") (EVar "desugared")) (EVar "omEmpty"))) (DoLet false true (PVar "observed") (ELam ((PVar "among")) (ELam ((PVar "mid")) (ELam ((PVar "decls")) (EBinOp "++" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "owned")) (ELit (LString "stdlib\n")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "observedUnminted") (EVar "among")) (EVar "mid")) (EVar "decls"))))))) (DoLet false false (PTuple (PVar "content") (PVar "keys")) (EApp (EApp (EApp (EApp (EApp (EVar "observedFileKeys") (EVar "saved")) (EVar "observed")) (EVar "inputs")) (EVar "declarations")) (EVar "mods"))) (DoLet false false (PVar "keyed") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "m") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "libraries"))))) (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "keys")))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedModulesAfter") (ERecordUpdate (EVar "emptySeed") ((fa "sdSeeded" (EVar "libraries"))))) (EApp (EApp (EVar "StoreFacts") (EVar "base")) (EVar "content"))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "mods"))) (EVar "omEmpty"))) (EVar "keyed"))) (DoExpr (ERecordCreate "FactSeed" ((fa "fsSeeded" (EFieldAccess (EVar "done") "sdSeeded")) (fa "fsAgreeing" (EFieldAccess (EVar "done") "sdAgreeing")) (fa "fsExpected" (EFieldAccess (EVar "done") "sdExpected")) (fa "fsContent" (EVar "content")) (fa "fsCarried" (EFieldAccess (EVar "done") "sdCarried")) (fa "fsKeyed" (EVar "keyed")) (fa "fsGraph" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "lmId") (EFieldAccess (EVar "m") "lmImports")))) (EVar "mods"))))))))
(DData Public "FactSeed" () ((variant "FactSeed" (ConNamed (field "fsSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fsAgreeing" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fsExpected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fsContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fsCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "fsKeyed" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey")))) (field "fsGraph" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig true "seedStoredTreeFiles" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyFun (TyCon "FileKey") (TyCon "String")) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "TreeSeed"))))))))))
(DFunDef false "seedStoredTreeFiles" ((PVar "cutoff") (PVar "headed") (PVar "saved") (PVar "base") (PVar "inputs") (PVar "loaded") (PVar "desugared")) (EBlock (DoLet false false (PVar "mods") (EApp (EApp (EVar "filterMap") (EVar "loadedModuleOf")) (EApp (EVar "initList") (EVar "loaded")))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "omFromPairs") (EVar "desugared")) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "content") (PVar "keys")) (EIf (EVar "cutoff") (EApp (EApp (EApp (EApp (EApp (EVar "observedFileKeys") (EVar "saved")) (EVar "observedDecls")) (EVar "inputs")) (EVar "declarations")) (EVar "mods")) (ETuple (EVar "omEmpty") (EApp (EApp (EVar "moduleFileKeys") (EVar "inputs")) (EVar "mods"))))) (DoLet false false (PVar "keyed") (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "keys"))) (DoExpr (EMatch (EApp (EVar "heldPreludeEvCounter") (ELit LUnit)) (arm (PCon "None") () (ERecordCreate "TreeSeed" ((fa "tsSeeded" (EVar "omEmpty")) (fa "tsAgreeing" (EVar "omEmpty")) (fa "tsCarried" (EVar "omEmpty")) (fa "tsContent" (EVar "omEmpty")) (fa "tsKeyed" (EVar "keyed"))))) (arm (PCon "Some" (PVar "floor")) () (EBlock (DoLet false false (PVar "source") (EApp (EApp (EApp (EApp (EApp (EVar "TreeFiles") (EVar "floor")) (EVar "declarations")) (ELam (PWild (PVar "key")) (EApp (EVar "base") (EVar "key")))) (EVar "content")) (EVar "headed"))) (DoLet false false (PVar "done") (EApp (EApp (EVar "seedModules") (EVar "source")) (EVar "keyed"))) (DoExpr (ERecordCreate "TreeSeed" ((fa "tsSeeded" (EFieldAccess (EVar "done") "sdSeeded")) (fa "tsAgreeing" (EFieldAccess (EVar "done") "sdAgreeing")) (fa "tsCarried" (EFieldAccess (EVar "done") "sdCarried")) (fa "tsContent" (EVar "content")) (fa "tsKeyed" (EVar "keyed")))))))))))
(DData Public "TreeSeed" () ((variant "TreeSeed" (ConNamed (field "tsSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tsAgreeing" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tsCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "tsContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tsKeyed" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey"))))))) ())
(DTypeSig false "factsAlone" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "factsAlone" ((PCon "TreeFiles" PWild (PVar "declarations") PWild PWild PWild) (PVar "mid")) (EApp (EApp (EVar "any") (EVar "hasHeadBody")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "declarations")))))
(DFunDef false "factsAlone" ((POr (PCon "FactFiles" PWild PWild) (PCon "StoreFacts" PWild PWild)) PWild) (EVar "False"))
(DTypeSig false "observedFileKeys" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "FileKey")))))))))
(DFunDef false "observedFileKeys" ((PVar "saved") (PVar "observed") (PVar "inputs") (PVar "declarations") (PVar "mods")) (EBlock (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "declarations"))) (EVar "omEmpty"))) (DoLet false false (PVar "digests") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "saved")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "declarations"))) (arm (PTuple (PCon "Some" (PVar "digest")) PWild) () (EVar "digest")) (arm (PTuple PWild (PCon "Some" (PVar "decls"))) () (EApp (EVar "sha256Hex") (EApp (EApp (EApp (EVar "observed") (EVar "among")) (EFieldAccess (EVar "m") "lmId")) (EVar "decls")))) (arm PWild () (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource")))))) (EVar "mods"))) (DoLet false false (PVar "keys") (EApp (EApp (EApp (EApp (EApp (EVar "fileKeysFromDigests") (EVar "sha256Hex")) (EVar "moduleFormatVersion")) (EListLit (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc")))) (EFieldAccess (EVar "inputs") "pnCompiler")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "digest"))) (ETuple (EFieldAccess (EVar "m") "lmId") (EVar "digest") (EFieldAccess (EVar "m") "lmImports")))) (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "digests"))))) (DoExpr (ETuple (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "digest"))) (ETuple (EFieldAccess (EVar "m") "lmId") (EVar "digest")))) (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "digests")))) (EVar "omEmpty")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ERecordUpdate (EVar "key") ((fa "fkSource" (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource"))))))) (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "keys")))))))
(DTypeSig false "observedUnminted" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "observedUnminted" ((PVar "among") (PVar "mid") (PVar "decls")) (EApp (EApp (EVar "observedText") (EVar "mid")) (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EApp (EApp (EApp (EVar "observedRead") (EVar "among")) (EVar "mid")) (EVar "decls")))))
(DTypeSig false "loadedModuleOf" (TyFun (TyCon "LoadedDecls") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadedModule")))))
(DFunDef false "loadedModuleOf" ((PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "path" None) (rf "decls" None)) false)) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (ERecordCreate "LoadedModule" ((fa "lmId" (EVar "mid")) (fa "lmPath" (EVar "path")) (fa "lmSource" (EVar "src")) (fa "lmImports" (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls")))))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))
(DTypeSig true "packageSourceDigests" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "packageSourceDigests" ((PVar "inputs") (PVar "loaded")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PTuple (PVar "mid") (PVar "path"))) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (ETuple (EVar "mid") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (ETuple (EVar "mid") (EFieldAccess (EVar "m") "path")))) (EApp (EApp (EVar "moduleIdUnder") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EFieldAccess (EVar "m") "path"))))) (EVar "loaded")))) (ELam ((PVar "rows")) (EApp (EVar "Some") (EBinOp "::" (ETuple (ELit (LString "runtime")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (EBinOp "::" (ETuple (ELit (LString "core")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "rows")))))))
(DTypeSig true "loadsStdlibModule" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyCon "Bool")))))
(DFunDef false "loadsStdlibModule" ((PVar "stdlibDir") (PVar "owned") (PVar "loaded")) (EApp (EApp (EVar "any") (EApp (EApp (EVar "isStdlibModule") (EVar "stdlibDir")) (EApp (EApp (EVar "omFromNames") (EVar "owned")) (EVar "omEmpty")))) (EApp (EVar "initList") (EVar "loaded"))))
(DTypeSig false "stdlibModulesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "LoadedModule")))))))
(DFunDef false "stdlibModulesOf" ((PVar "stdlibDir") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PVar "ownedSet") (EApp (EApp (EVar "omFromNames") (EVar "owned")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EIf (EApp (EApp (EApp (EVar "isStdlibModule") (EVar "stdlibDir")) (EVar "ownedSet")) (EVar "m")) (EApp (EVar "loadedModuleOf") (EVar "m")) (EVar "None")))) (EApp (EVar "initList") (EVar "loaded"))))))
(DTypeSig false "isStdlibModule" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LoadedDecls") (TyCon "Bool")))))
(DFunDef false "isStdlibModule" ((PVar "stdlibDir") (PVar "owned") (PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "owned")) (EBinOp "==" (EApp (EApp (EVar "moduleIdUnder") (EVar "stdlibDir")) (EFieldAccess (EVar "m") "path")) (EApp (EVar "Some") (EFieldAccess (EVar "m") "modId")))))
(DData Private "SeedState" () ((variant "SeedState" (ConNamed (field "sdSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sdAgreeing" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sdExpected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sdCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "sdHigh" (TyCon "Int")) (field "sdVerdicts" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileVerdict"))))))) ())
(DTypeSig false "seedOne" (TyFun (TyCon "SeedFiles") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "SeedState") (TyFun (TyTuple (TyCon "LoadedModule") (TyCon "FileKey")) (TyEffect ("IO") None (TyCon "SeedState"))))))))
(DFunDef false "seedOne" ((PVar "source") (PVar "join") (PVar "ids") (PVar "st") (PTuple (PVar "m") (PVar "key"))) (EBlock (DoLet false false (PVar "beside") (EMatch (EVar "source") (arm (PCon "FactFiles" PWild PWild) () (EFieldAccess (EVar "m") "lmPath")) (arm (PCon "TreeFiles" PWild PWild (PVar "base") PWild PWild) () (EApp (EApp (EVar "base") (EVar "m")) (EVar "key"))) (arm (PCon "StoreFacts" (PVar "base") PWild) () (EApp (EVar "base") (EVar "key"))))) (DoLet false false (PVar "alone") (EApp (EApp (EVar "factsAlone") (EVar "source")) (EFieldAccess (EVar "m") "lmId"))) (DoLet false false (PVar "path") (EMatch (EVar "source") (arm (PCon "TreeFiles" PWild PWild PWild PWild PWild) ((GBool (EApp (EVar "not") (EVar "alone")))) (EBinOp "++" (EVar "beside") (ELit (LString "e")))) (arm PWild () (EApp (EVar "moduleInterfacePath") (EVar "beside"))))) (DoLet false false (PVar "content") (EMatch (EVar "source") (arm (PCon "FactFiles" PWild PWild) () (EVar "omEmpty")) (arm (PCon "TreeFiles" PWild PWild PWild (PVar "named") PWild) () (EVar "named")) (arm (PCon "StoreFacts" PWild (PVar "named")) () (EVar "named")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "i")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "i")) (EFieldAccess (EVar "st") "sdSeeded")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "ids")))) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "content"))))) (EFieldAccess (EVar "m") "lmImports"))) (EBlock (DoLet false false (PVar "header") (EMatch (EVar "source") (arm (PCon "TreeFiles" PWild PWild PWild PWild PWild) ((GBool (EApp (EVar "not") (EVar "alone")))) (EApp (EVar "treeFileCodec") (ELit (LString "")))) (arm PWild () (EVar "factsFileCodec")))) (DoExpr (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EApp (EApp (EApp (EVar "headerVerdict") (EVar "header")) (EVar "key")) (EVar "path"))))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EVar "FileMissing"))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "recorded") (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "content")) (EApp (EVar "readObserved") (EVar "beside")) (EApp (EVar "Some") (EApp (EApp (EVar "Observed") (ELit (LString ""))) (EVar "omEmpty"))))) (DoExpr (EMatch (EVar "recorded") (arm (PCon "None") () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EVar "FileMissing"))) (arm (PCon "Some" (PVar "observed")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedDecoded") (EVar "source")) (EVar "join")) (EVar "st")) (EVar "m")) (EVar "key")) (EVar "beside")) (EVar "text")) (EVar "observed"))))))))))))
(DTypeSig false "seedDecoded" (TyFun (TyCon "SeedFiles") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "SeedState") (TyFun (TyCon "LoadedModule") (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Observed") (TyEffect ("IO") None (TyCon "SeedState")))))))))))
(DFunDef false "seedDecoded" ((PVar "source") (PVar "join") (PVar "st") (PVar "m") (PVar "key") (PVar "beside") (PVar "text") (PCon "Observed" (PVar "own") (PVar "imports"))) (EBlock (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EApp (EVar "receiverKey") (EVar "join")) (EVar "imports")) (EVar "st")) (EVar "m"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readSeedSection") (EVar "source")) (EVar "beside")) (EVar "key")) (EVar "join")) (EVar "receiver")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))))) (arm (PCon "Ok" (PTuple PWild (PCon "None"))) () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EVar "FileMissing"))) (arm (PCon "Ok" (PTuple (PVar "high") (PCon "Some" (PTuple (PVar "stored") (PVar "carried"))))) () (EMatch (EApp (EApp (EApp (EVar "seedValue") (EVar "source")) (EVar "m")) (EVar "stored")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EApp (EVar "FileStale") (ELit (LString "binder span"))))) (arm (PCon "Some" (PVar "read")) () (EBlock (DoLet false false (PVar "mi") (ERecordUpdate (EVar "read") ((fa "miContent" (EMatch (EVar "source") (arm (PCon "FactFiles" PWild (PCon "Some" (PVar "named"))) () (EApp (EApp (EVar "optionOr") (EVar "own")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "named")))) (arm PWild () (EVar "own"))))))) (DoExpr (EApp (EVar "seedModuleInterfaces") (EListLit (EVar "mi")))) (DoLet false false (PVar "agrees") (EApp (EApp (EVar "all") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "imports")) (arm (PCon "Some" (PVar "ident")) () (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "i")) (EFieldAccess (EVar "st") "sdSeeded")) (EApp (EVar "Some") (EVar "ident")))) (arm (PCon "None") () (EVar "True"))))) (EFieldAccess (EVar "m") "lmImports"))) (DoExpr (EApp (EApp (EApp (EVar "withVerdict") (ERecordUpdate (EVar "st") ((fa "sdSeeded" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmId")) (EApp (EVar "moduleInterfaceIdentity") (EVar "mi"))) (EFieldAccess (EVar "st") "sdSeeded"))) (fa "sdAgreeing" (EIf (EVar "agrees") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmId")) (EApp (EVar "observedMark") (EApp (EApp (EVar "Observed") (EVar "own")) (EVar "imports")))) (EFieldAccess (EVar "st") "sdAgreeing")) (EFieldAccess (EVar "st") "sdAgreeing"))) (fa "sdExpected" (EMatch (EVar "source") (arm (PCon "StoreFacts" PWild PWild) () (EApp (EApp (EApp (EVar "expectedWith") (EVar "st")) (EFieldAccess (EVar "m") "lmImports")) (EVar "imports"))) (arm PWild () (EFieldAccess (EVar "st") "sdExpected")))) (fa "sdCarried" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmId")) (EVar "carried")) (EFieldAccess (EVar "st") "sdCarried"))) (fa "sdHigh" (EApp (EApp (EVar "max") (EFieldAccess (EVar "st") "sdHigh")) (EVar "high")))))) (EVar "m")) (EVar "FileLoaded")))))))))))
(DTypeSig false "expectedWith" (TyFun (TyCon "SeedState") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "expectedWith" ((PVar "st") (PVar "mods") (PVar "imports")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "i")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "imports")) (arm (PCon "Some" (PVar "ident")) ((GBool (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "i")) (EFieldAccess (EVar "st") "sdSeeded")) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "omInsert") (EVar "i")) (EVar "ident")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EFieldAccess (EVar "st") "sdExpected")) (EVar "mods")))
(DTypeSig false "libraryIdentities" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String"))))))))
(DFunDef false "libraryIdentities" ((PVar "maker") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EApp (EApp (EApp (EVar "libraryIdentitiesOf") (EVar "maker")) (EVar "inputs")) (EApp (EApp (EApp (EVar "stdlibModulesOf") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "owned")) (EVar "loaded"))))
(DTypeSig false "libraryIdentitiesOf" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "libraryIdentitiesOf" ((PVar "maker") (PVar "inputs") (PVar "mods")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ETuple (EFieldAccess (EVar "m") "lmId") (EApp (EVar "sha256Hex") (EBinOp "++" (EBinOp "++" (ELit (LString "mdk-library-2\n")) (EApp (EVar "$core.display") (EApp (EVar "fileKeyText") (EVar "key")))) (ELit (LString ""))))))) (EApp (EApp (EVar "zip") (EVar "mods")) (EApp (EApp (EVar "moduleFileKeys") (ERecordUpdate (EVar "inputs") ((fa "pnCompiler" (EVar "maker"))))) (EVar "mods"))))) (EVar "omEmpty")))
(DData Abstract "Observed" () ((variant "Observed" (ConPos (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "String"))))) ())
(DTypeSig false "observedMark" (TyFun (TyCon "Observed") (TyCon "String")))
(DFunDef false "observedMark" ((PCon "Observed" (PVar "own") (PVar "imports"))) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "::" (EVar "own") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "imports"))))) (ELit (LString ""))))) (EApp (EVar "omKeys") (EVar "imports")))))))
(DTypeSig true "recordedNow" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "recordedNow" ((PVar "identity") (PVar "base")) (EApp (EApp (EVar "flatMap") (ELam ((PCon "Observed" (PVar "own") (PVar "imports"))) (EIf (EApp (EApp (EVar "all") (ELam ((PVar "i")) (EBinOp "==" (EApp (EVar "identity") (EVar "i")) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "imports"))))) (EApp (EVar "omKeys") (EVar "imports"))) (EApp (EVar "Some") (EApp (EVar "observedMark") (EApp (EApp (EVar "Observed") (EVar "own")) (EVar "imports")))) (EVar "None")))) (EApp (EVar "readObserved") (EVar "base"))))
(DTypeSig true "observedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "observedPath" ((PVar "base")) (EBinOp "++" (EVar "base") (ELit (LString "p"))))
(DTypeSig true "encodeObserved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "encodeObserved" ((PVar "own") (PVar "imports") (PVar "facts")) (EBinOp "++" (EApp (EVar "renderSExp") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "observed"))) (EApp (EVar "SAtom") (EVar "own")) (EApp (EVar "SAtom") (EApp (EVar "sha256Hex") (EApp (EVar "headerLine") (EVar "facts")))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "ident"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "i")) (EApp (EVar "SAtom") (EVar "ident")))))) (EVar "imports")))))) (ELit (LString "\n"))))
(DTypeSig false "headerLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headerLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "S.indexOf") (ELit (LString "\n"))) (EVar "text")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "S.take") (EVar "at")) (EVar "text"))) (arm (PCon "None") () (EVar "text"))))
(DTypeSig false "readObserved" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Observed")))))
(DFunDef false "readObserved" ((PVar "base")) (EMatch (ETuple (EApp (EVar "readFile") (EApp (EVar "observedPath") (EVar "base"))) (EApp (EVar "readFile") (EApp (EVar "moduleInterfacePath") (EVar "base")))) (arm (PTuple (PCon "Ok" (PVar "text")) (PCon "Ok" (PVar "facts"))) () (EMatch (EApp (EVar "parseSExp") (EVar "text")) (arm (PCon "Ok" (PCon "SList" (PList (PCon "SAtom" (PLit (LString "observed"))) (PCon "SAtom" (PVar "own")) (PCon "SAtom" (PVar "header")) (PCon "SList" (PVar "imports"))))) () (EIf (EBinOp "==" (EVar "header") (EApp (EVar "sha256Hex") (EApp (EVar "headerLine") (EVar "facts")))) (EApp (EApp (EVar "map") (ELam ((PVar "pairs")) (EApp (EApp (EVar "Observed") (EVar "own")) (EApp (EApp (EVar "omFromPairs") (EVar "pairs")) (EVar "omEmpty"))))) (EApp (EApp (EVar "traverse") (EVar "observedImport")) (EVar "imports"))) (EVar "None"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "observedImport" (TyFun (TyCon "SExp") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "observedImport" ((PCon "SList" (PList (PCon "SAtom" (PVar "i")) (PCon "SAtom" (PVar "ident"))))) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "ident"))))
(DFunDef false "observedImport" (PWild) (EVar "None"))
(DTypeSig false "readSeedSection" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "String") (TyFun (TyCon "FileKey") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "TcDiag"))))))))))))))
(DFunDef false "readSeedSection" ((PVar "source") (PVar "path") (PVar "key") (PVar "join") (PVar "receiver") (PVar "text")) (EBlock (DoLet false false (PVar "decode") (ELam ((PVar "codec")) (EApp (EApp (EApp (EApp (EApp (EVar "decodeModuleSectionCarriedWith") (EVar "codec")) (EApp (EVar "keyDifference") (EVar "key"))) (ELam ((PVar "joins")) (EApp (EApp (EVar "any") (ELam ((PVar "j")) (EBinOp "==" (EApp (EVar "joinKey") (EVar "j")) (EApp (EVar "joinKey") (EVar "join"))))) (EVar "joins")))) (EVar "receiver")) (EVar "text")))) (DoExpr (EMatch (EVar "source") (arm (POr (PCon "FactFiles" (PCon "None") PWild) (PCon "StoreFacts" PWild PWild)) () (EApp (EVar "decode") (EApp (EVar "factsFileCodecReading") (EVar "factsSectionReader")))) (arm (PCon "FactFiles" (PCon "Some" (PCon "FactMemo" (PVar "old") (PVar "kept"))) PWild) () (EBlock (DoLet false false (PVar "decoded") (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "key") "fkModule")) (EVar "old")) (arm (PCon "Some" (PCon "FactReceipt" (PVar "bytes") (PVar "valid") (PVar "high") (PVar "mi") (PVar "carried"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "bytes") (EVar "text")) (EApp (EVar "isNone") (EApp (EApp (EVar "keyDifference") (EVar "key")) (EVar "valid")))) (EBinOp "==" (EFieldAccess (EVar "mi") "miKeyText") (EApp (EVar "moduleKeyText") (EVar "receiver")))))) (EApp (EVar "Ok") (ETuple (EVar "high") (EApp (EVar "Some") (ETuple (EVar "mi") (EVar "carried")))))) (arm PWild () (EApp (EVar "decode") (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader")))))) (DoExpr (EMatch (EVar "decoded") (arm (PCon "Ok" (PTuple (PVar "high") (PCon "Some" (PTuple (PVar "mi") (PVar "carried"))))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "key") "fkModule")) (EApp (EApp (EApp (EApp (EApp (EVar "FactReceipt") (EVar "text")) (EVar "key")) (EVar "high")) (EVar "mi")) (EVar "carried"))) (EUnOp "!" (EVar "kept"))))) (DoExpr (EVar "decoded")))) (arm PWild () (EVar "decoded")))))) (arm (PCon "TreeFiles" PWild PWild PWild PWild PWild) ((GBool (EApp (EApp (EVar "factsAlone") (EVar "source")) (EFieldAccess (EVar "receiver") "mkModule")))) (EApp (EVar "decode") (EApp (EVar "factsFileCodecReading") (EVar "factsSectionReader")))) (arm (PCon "TreeFiles" PWild PWild PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam (PWild) (EApp (EVar "StaleKey") (ELit (LString "interface (.mdki) missing"))))) (EApp (EVar "readFile") (EApp (EVar "moduleInterfacePath") (EVar "path"))))) (ELam ((PVar "facts")) (EApp (EVar "decode") (EApp (EVar "treeFileCodec") (EVar "facts"))))))))))
(DTypeSig false "seedValue" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "LoadedModule") (TyFun (TyCon "ModuleInterface") (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))))
(DFunDef false "seedValue" ((PCon "FactFiles" PWild PWild) PWild (PVar "mi")) (EApp (EVar "Some") (EVar "mi")))
(DFunDef false "seedValue" ((PCon "StoreFacts" PWild PWild) PWild (PVar "mi")) (EApp (EVar "Some") (EVar "mi")))
(DFunDef false "seedValue" ((PAs "source" (PCon "TreeFiles" PWild PWild PWild PWild PWild)) (PVar "m") (PVar "mi")) (EIf (EApp (EApp (EVar "factsAlone") (EVar "source")) (EFieldAccess (EVar "m") "lmId")) (EApp (EVar "Some") (EVar "mi")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "seedValue" ((PCon "TreeFiles" (PVar "floor") (PVar "declarations") PWild PWild (PVar "headed")) (PVar "m") (PVar "mi")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "mi") "miTrees")) (ELam ((PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "declarations"))) (ELam ((PVar "decls")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "binderSpan") (EFieldAccess (EVar "trees") "mtMarked"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ownedBinderSpan") (EVar "decls"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "owner") (PVar "target")) () (EIf (EBinOp "/=" (EFieldAccess (EVar "source") "brCount") (EFieldAccess (EVar "target") "brCount")) (EVar "None") (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "reserveModuleEvidence") (EVar "floor")) (EFieldAccess (EVar "trees") "mtEvCount"))) (DoLet false false (PVar "placed") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "relocateTreeInterface") (EVar "owner")) (EVar "source")) (EVar "target")) (EVar "first")) (EVar "mi")) (EVar "trees"))) (DoExpr (EApp (EVar "Some") (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "headed")) (EApp (EVar "withoutBodies") (EVar "placed")) (EVar "placed")))))))))))))))))
(DTypeSig false "withoutBodies" (TyFun (TyCon "ModuleInterface") (TyCon "ModuleInterface")))
(DFunDef false "withoutBodies" ((PVar "mi")) (ERecordUpdate (EVar "mi") ((fa "miTrees" (EApp (EApp (EVar "map") (ELam ((PVar "trees")) (ERecordUpdate (EVar "trees") ((fa "mtMarked" (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "False"))) (EFieldAccess (EVar "trees") "mtMarked"))))))) (EFieldAccess (EVar "mi") "miTrees"))))))
(DTypeSig false "withVerdict" (TyFun (TyCon "SeedState") (TyFun (TyCon "LoadedModule") (TyFun (TyCon "FileVerdict") (TyCon "SeedState")))))
(DFunDef false "withVerdict" ((PVar "st") (PVar "m") (PVar "verdict")) (ERecordUpdate (EVar "st") ((fa "sdVerdicts" (EBinOp "::" (ETuple (EFieldAccess (EVar "m") "lmId") (EVar "verdict")) (EFieldAccess (EVar "st") "sdVerdicts"))))))
(DTypeSig false "receiverKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "SeedState") (TyFun (TyCon "LoadedModule") (TyCon "ModuleKey"))))))
(DFunDef false "receiverKey" ((PVar "join") (PVar "recorded") (PVar "st") (PVar "m")) (ERecordCreate "ModuleKey" ((fa "mkModule" (EFieldAccess (EVar "m") "lmId")) (fa "mkSource" (EApp (EApp (EApp (EVar "moduleSourceKey") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource"))) (fa "mkImports" (EApp (EApp (EVar "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "map") (ELam ((PVar "ident")) (ETuple (EVar "i") (EVar "ident")))) (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "recorded"))) (EApp (EApp (EVar "omLookup") (EVar "i")) (EFieldAccess (EVar "st") "sdSeeded")))))) (EFieldAccess (EVar "m") "lmImports"))) (fa "mkGraph" (EApp (EVar "joinKey") (EVar "join"))))))
(DTypeSig false "moduleStaleLine" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileVerdict"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "moduleStaleLine" ((PVar "verdicts")) (EMatch (EApp (EApp (EVar "filterMap") (EVar "staleModule")) (EVar "verdicts")) (arm (PList) () (EVar "None")) (arm (PVar "stale") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib module interfaces stale: checking ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "stale")))) (ELit (LString "")))))))
(DTypeSig false "staleModule" (TyFun (TyTuple (TyCon "String") (TyCon "FileVerdict")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "staleModule" ((PTuple (PVar "mid") (PCon "FileStale" (PVar "component")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib/")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "S.replaceFirst") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdk ("))) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleModule" (PWild) (EVar "None"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "populateEffectDomainsGraph" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "probeGraphCtx" false) (mem "raiseHighWaterTo" false) (mem "reserveModuleEvidence" false))))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "zip" false) (mem "reverse" false) (mem "last" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "dirOf" false) (mem "stripMdk" false) (mem "hostTextAt" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omKeys" false) (mem "omDelete" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false) (mem "envOr" false) (mem "dedup" false) (mem "joinNl" false) (mem "joinWith" false) (mem "initList" false) (mem "anyList" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false) (mem "loadedSourceOf" false) (mem "loadedSourceDigest" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "ModuleParser" false) (mem "JudgedLoad" true) (mem "loadProgramFilesLocatedCachedSourcesJudgedE" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "availableModuleIds" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "declUseIds" false) (mem "exportedValueNames" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "FileKey" true) (mem "ModuleKey" true) (mem "ModuleInterface" true) (mem "ModuleTrees" true) (mem "fileKeysFromDigests" false) (mem "moduleInterfaceIdentity" false) (mem "moduleSourceKey" false) (mem "seedModuleInterfaces" false) (mem "forgetModuleInterfaces" false) (mem "moduleKeyText" false) (mem "fileKeyText" false))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "moduleFormatVersion" false) (mem "keyDifference" false) (mem "ModuleFileCodec" true) (mem "ModuleSection" true) (mem "factsFileCodec" false) (mem "factsFileCodecReading" false) (mem "factsSectionReader" false) (mem "fullSectionReader" false) (mem "decodeModuleSectionCarriedWith" false) (mem "decodeModuleFileGatedWith" false) (mem "readModuleFileKeyWith" false))))
(DUse false (UseGroup ("types" "module_tree_ids") ((mem "relocateTreeInterface" false))))
(DUse false (UseGroup ("types" "module_tree_sexp") ((mem "treeFileCodec" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "ioJoinAtoms" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false) (mem "registerPreludeDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "reserveBinderOrdinals" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "noBinderId" false) (mem "unminted" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "captureModulesOf" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "fileServable" false) (mem "headedModules" false) (mem "symbolSharers" false) (mem "ServedLibraries" true))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "declHeads" false) (mem "hasHeadBody" false) (mem "moduleHeads" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "observedDecls" false) (mem "observedRead" false) (mem "observedText" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "isDriverPin" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "parseSExp" false) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "KeyGate" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "InterfaceSection" false) (mem "readInterfaceGated" false) (mem "readInterfaceKey" false) (mem "cacheOfSections" false) (mem "interfaceFormatVersion" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" false) (mem "interfaceKeyOf" false) (mem "keysMatch" false) (mem "seedPreludeInterface" false) (mem "joinKey" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "readElabFileGated" false) (mem "readElabKeyGated" false) (mem "relocDecls" false) (mem "seedPreludeElab" false) (mem "heldPreludeEvCounter" false) (mem "binderSpan" false) (mem "ownedBinderSpan" false) (mem "BinderRun" true) (mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "PreludeDecls" true) (mem "PreludeTree" true) (mem "acceptedDeclsBody" false) (mem "declsKeyOf" false) (mem "SyntaxPart" true) (mem "checkModuleParts" false) (mem "encodeModuleDecls" false) (mem "readDeclsFramedGated" false) (mem "readModulePart" false) (mem "moduleDeclsGate" false))))
(DData Public "FileVerdict" () ((variant "FileLoaded" (ConPos)) (variant "FileMissing" (ConPos)) (variant "FileStale" (ConPos (TyCon "String"))) (variant "FileDisabled" (ConPos))) ())
(DData Public "SideFile" () ((variant "InterfaceFile" (ConPos)) (variant "TreesFile" (ConPos)) (variant "DeclsFile" (ConPos))) ())
(DData Public "PreludeInputs" () ((variant "PreludeInputs" (ConNamed (field "pnStdlibDir" (TyCon "String")) (field "pnRuntimeSrc" (TyCon "String")) (field "pnCoreSrc" (TyCon "String")) (field "pnCompiler" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "PreludeInputs")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$a0")) (rf "pnRuntimeSrc" (PVar "$der$a1")) (rf "pnCoreSrc" (PVar "$der$a2")) (rf "pnCompiler" (PVar "$der$a3"))) false) (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$b0")) (rf "pnRuntimeSrc" (PVar "$der$b1")) (rf "pnCoreSrc" (PVar "$der$b2")) (rf "pnCompiler" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DTypeSig false "preludeSourceHashesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "preludeSourceHashesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "preludeSourceHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeSourceHash" ((PVar "src")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "src")) (EUnOp "!" (EVar "preludeSourceHashesRef"))) (arm (PCon "Some" (PVar "h")) () (EVar "h")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "h") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeSourceHashesRef")) (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "src") (EVar "h")) (EUnOp "!" (EVar "preludeSourceHashesRef")))))) (DoExpr (EVar "h"))))))
(DTypeSig true "preludeInterfaceKey" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyCon "InterfaceKey"))))
(DFunDef false "preludeInterfaceKey" ((PVar "coreName") (PVar "inputs")) (EApp (EApp (EApp (EVar "interfaceKeyOf") (EVar "interfaceFormatVersion")) (EListLit (ETuple (ELit (LString "runtime.mdk")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (ETuple (EVar "coreName") (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc"))))) (EFieldAccess (EVar "inputs") "pnCompiler")))
(DTypeSig true "shippedInputs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs")))))
(DFunDef false "shippedInputs" ((PVar "stdlibDir") (PVar "rsrc") (PVar "csrc")) (EApp (EApp (EApp (EApp (EVar "shippedInputsFor") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))
(DTypeSig true "shippedInputsFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "PreludeInputs"))))))
(DFunDef false "shippedInputsFor" ((PVar "compiler") (PVar "stdlibDir") (PVar "rsrc") (PVar "csrc")) (ERecordCreate "PreludeInputs" ((fa "pnStdlibDir" (EVar "stdlibDir")) (fa "pnRuntimeSrc" (EVar "rsrc")) (fa "pnCoreSrc" (EVar "csrc")) (fa "pnCompiler" (EVar "compiler")))))
(DTypeSig true "faultComponent" (TyFun (TyCon "InterfaceFault") (TyCon "String")))
(DFunDef false "faultComponent" ((PCon "WrongFormat" PWild)) (ELit (LString "format")))
(DFunDef false "faultComponent" ((PCon "Malformed" PWild)) (ELit (LString "file")))
(DFunDef false "faultComponent" ((PCon "StaleKey" (PVar "component"))) (EVar "component"))
(DTypeSig true "interfacesDisabled" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "interfacesDisabled" (PWild) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig false "verdictOfFile" (TyFun (TyCon "String") (TyFun (TyCon "FileVerdict") (TyFun (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")) (TyFun (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyVar "a")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "verdictOfFile" ((PVar "file") (PVar "absent") (PVar "keyOf") (PVar "read") (PVar "inputs")) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "file"))) (arm (PCon "Err" PWild) () (ETuple (EVar "absent") (EVar "None"))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "read") (EApp (EApp (EVar "freshKey") (EApp (EVar "keyOf") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))) (EVar "inputs"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (ETuple (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))) (EVar "None"))) (arm (PCon "Ok" (PVar "value")) () (ETuple (EVar "FileLoaded") (EApp (EVar "Some") (EVar "value"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "freshKey" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeInputs") (TyCon "KeyGate"))))
(DFunDef false "freshKey" ((PVar "expected") (PVar "inputs") (PVar "key")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString "")))) (EApp (EVar "Some") (EVar "otherCompiler")) (EIf (EVar "otherwise") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "readPreludeInterface" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EVar "interfaceSections") (EVar "inputs"))))
(DTypeSig false "interfaceSections" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "InterfaceSection")))))))
(DFunDef false "interfaceSections" ((PVar "inputs")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdki"))) (EVar "FileMissing")) (ELam ((PVar "key")) (EVar "key"))) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fr")) (EFieldAccess (EApp (EVar "fst") (EVar "fr")) "ifSections"))) (EApp (EApp (EVar "readInterfaceGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")))
(DTypeSig false "preludeVerdictRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeVerdictRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeInterface" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeVerdictRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "sections")) (EApp (EVar "interfaceSections") (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "sections") (arm (PCon "Some" (PVar "found")) () (EApp (EApp (EVar "seedPreludeInterface") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EApp (EVar "cacheOfSections") (EVar "found")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeVerdictRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "staleLine" (TyFun (TyCon "SideFile") (TyFun (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "staleLine" ((PCon "InterfaceFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude interface stale: checking stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "TreesFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude trees stale: elaborating stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "DeclsFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude decls stale: parsing stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" (PWild PWild) (EVar "None"))
(DTypeSig true "lastPreludeStaleLine" (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastPreludeStaleLine" (PWild) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "preludeVerdictRef"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "verdict")) () (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))))))
(DTypeSig false "readPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readPreludeDecls" ((PVar "inputs")) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EVar "interfaceHeaderFresh") (EVar "inputs"))) (ETuple (EVar "FileMissing") (EVar "None")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdkd"))) (EApp (EVar "FileStale") (ELit (LString "missing")))) (EVar "declsKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "readDeclsFramedGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "interfaceHeaderFresh" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "interfaceHeaderFresh" ((PVar "inputs")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readInterfaceKey") (EVar "text")) (arm (PCon "Ok" (PVar "key")) () (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString ""))) (EApp (EVar "isNone") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))))) (arm (PCon "Err" PWild) () (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeDeclsRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "takePreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "takePreludeDecls" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PCon "FileLoaded"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "True")) (arm (PCon "Some" (PTuple (PVar "seen") PWild)) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "False")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "covered")) (EApp (EVar "readPreludeDecls") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EMatch (EVar "covered") (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EApp (EVar "holdPreludeDecls") (EVar "inputs")) (EVar "body"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EVar "False"))))))))
(DTypeSig false "holdPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "holdPreludeDecls" ((PVar "inputs") (PVar "covered")) (EBlock (DoLet false false (PVar "decoded") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "value") (ELam (PWild) (EMatch (EFieldAccess (EVar "decoded") "value") (arm (PCon "Some" (PVar "pd")) () (EVar "pd")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "pd") (EMatch (EApp (EVar "acceptedDeclsBody") (EVar "covered")) (arm (PCon "Ok" (PVar "v")) () (EApp (EVar "Some") (EVar "v"))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))))))) (DoExpr (EVar "None")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "decoded")) (EApp (EVar "Some") (EVar "pd")))) (DoExpr (EVar "pd"))))))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdRuntime"))) (EVar "value"))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdCore"))) (EVar "value")))))
(DTypeSig false "registerPreludeTree" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PreludeDecls") (TyCon "PreludeTree")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "PreludeDecls"))) (TyCon "Unit")))))
(DFunDef false "registerPreludeTree" ((PVar "src") (PVar "pick") (PVar "value")) (EApp (EApp (EVar "registerPreludeDecls") (EVar "src")) (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pd")) (EApp (EVar "placed") (EApp (EVar "pick") (EVar "pd"))))) (EApp (EVar "value") (ELit LUnit))))))
(DTypeSig false "placed" (TyFun (TyCon "PreludeTree") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "placed" ((PVar "tree")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "reserveBinderOrdinals") (EFieldAccess (EVar "tree") "ptBinders"))) (DoExpr (EIf (EBinOp "==" (EVar "first") (EFieldAccess (EVar "tree") "ptBase")) (EFieldAccess (EVar "tree") "ptDecls") (EApp (EApp (EVar "relocDecls") (EBinOp "-" (EVar "first") (EFieldAccess (EVar "tree") "ptBase"))) (EFieldAccess (EVar "tree") "ptDecls"))))))
(DTypeSig true "preludeDeclsVerdict" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "preludeDeclsVerdict" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EApp (EVar "fst") (EApp (EVar "readPreludeDecls") (EVar "inputs"))))))
(DTypeSig true "reportStaleLine" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportStaleLine" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportStaleLine" ((PVar "stop") (PVar "staging") (PCon "Some" (PVar "msg"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "staleLinesReported")) (EBinOp "+" (EUnOp "!" (EVar "staleLinesReported")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "stop") (EVar "msg")) (EMatch (EVar "staging") (arm (PCon "Some" (PVar "stage")) () (EApp (EVar "stage") (EVar "msg"))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "otherCompiler"))) (ELit (LString ")")))) (EVar "msg"))))) (EApp (EVar "ePutStrLn") (EVar "msg"))) (arm (PCon "None") () (EBlock (DoExpr (EIf (EApp (EVar "not") (EUnOp "!" (EVar "otherCompilerReported"))) (EApp (EVar "ePutStrLn") (EVar "msg")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "otherCompilerReported")) (EVar "True"))))))))))
(DTypeSig false "otherCompiler" (TyCon "String"))
(DFunDef false "otherCompiler" () (ELit (LString "compiler")))
(DTypeSig true "otherCompilerReported" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "otherCompilerReported" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "staleLinesReported" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "staleLinesReported" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig true "preludeCompilerEnv" (TyCon "String"))
(DFunDef false "preludeCompilerEnv" () (ELit (LString "MEDAKA_PRELUDE_COMPILER")))
(DTypeSig false "readPreludeTrees" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab")))))))
(DFunDef false "readPreludeTrees" ((PVar "decode") (PVar "inputs")) (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdke"))) (EVar "FileMissing")) (EVar "elabKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EIf (EVar "decode") (EApp (EApp (EMethodRef "map") (ELam ((PVar "kv")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "kv"))))) (EApp (EApp (EVar "readElabFileGated") (EVar "gate")) (EVar "text"))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EApp (EApp (EVar "readElabKeyGated") (EVar "gate")) (EVar "text")))))) (EVar "inputs"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EVar "None")) (EVar "value"))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "FileLoaded") () (EApp (EApp (EApp (EVar "withInterface") (EVar "decode")) (EVar "inputs")) (EVar "held"))) (arm PWild () (ETuple (EVar "verdict") (EVar "None")))))))
(DTypeSig false "withInterface" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "PreludeElab")) (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab"))))))))
(DFunDef false "withInterface" ((PVar "decode") (PVar "inputs") (PVar "value")) (EMatch (EIf (EVar "decode") (EApp (EVar "loadPreludeInterface") (EVar "inputs")) (EApp (EVar "readPreludeInterface") (EVar "inputs"))) (arm (PCon "FileLoaded") () (ETuple (EVar "FileLoaded") (EVar "value"))) (arm (PCon "FileMissing") () (ETuple (EApp (EVar "FileStale") (ELit (LString "interface"))) (EVar "None"))) (arm (PCon "FileStale" (PVar "component")) () (ETuple (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString "")))) (EVar "None"))) (arm (PCon "FileDisabled") () (ETuple (EVar "FileDisabled") (EVar "None")))))
(DTypeSig false "preludeTreesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeTreesRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeElab" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EVar "readPreludeTrees") (EVar "True")) (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "value") (arm (PCon "Some" (PVar "pe")) () (EApp (EApp (EVar "seedPreludeElab") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "pe"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeTreesRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "treesLoaded" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "treesLoaded" ((PLit LUnit)) (EApp (EVar "isSome") (EUnOp "!" (EVar "preludeTreesRef"))))
(DTypeSig true "withHeldPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "withHeldPrelude" ((PVar "coreDecls") (PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "held") PWild)) () (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "coreDecls")) (EApp (EMethodRef "length") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "held") "pnCoreSrc")))) (EApp (EApp (EVar "keyedInputs") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "held") "pnRuntimeSrc")) (EFieldAccess (EVar "held") "pnCoreSrc"))) (EVar "inputs")) (EVar "inputs"))) (arm (PCon "None") () (EVar "inputs"))))
(DTypeSig false "keyedInputs" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "keyedInputs" ((PVar "key") (PVar "inputs")) (ERecordUpdate (EVar "inputs") ((fa "diPreludeKey" (EApp (EVar "Some") (EVar "key"))))))
(DTypeSig true "checkPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "checkPreludeElab" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EApp (EVar "readPreludeTrees") (EVar "False")) (EVar "inputs"))))
(DTypeSig true "moduleInterfacePath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleInterfacePath" ((PVar "modulePath")) (EBinOp "++" (EVar "modulePath") (ELit (LString "i"))))
(DTypeSig true "stdlibModulePaths" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stdlibModulePaths" ((PVar "root")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "S.replaceFirst") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdk"))))) (EBinOp "++" (EListLit (ELit (LString "core")) (ELit (LString "runtime"))) (EApp (EVar "availableModuleIds") (EVar "root")))))
(DTypeSig true "stdlibRootOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdlibRootOf" ((PVar "modulePath")) (EApp (EApp (EVar "climbToRoot") (ELit (LInt 8))) (EApp (EVar "dirOf") (EVar "modulePath"))))
(DTypeSig false "climbToRoot" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "climbToRoot" ((PVar "fuel") (PVar "dir")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EBinOp "==" (EVar "dir") (ELit (LString "")))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EVar "None") (EIf (EApp (EVar "holdsPrelude") (EVar "dir")) (EApp (EVar "Some") (EVar "dir")) (EIf (EVar "otherwise") (EApp (EApp (EVar "climbToRoot") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EApp (EVar "dirOf") (EVar "dir"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "holdsPrelude" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "holdsPrelude" ((PVar "dir")) (EMatch (ETuple (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "runtime.mdk")))) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "core.mdk"))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "moduleIdUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "moduleIdUnder" ((PVar "root") (PVar "modulePath")) (EBlock (DoLet false false (PVar "below") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "S.startsWith") (EVar "below")) (EVar "modulePath")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "S.replaceFirst") (ELit (LString "/"))) (ELit (LString "."))) (EApp (EVar "stripMdk") (EApp (EApp (EVar "S.drop") (EApp (EVar "S.byteLength") (EVar "below"))) (EVar "modulePath"))))) (EVar "None")))))
(DTypeSig true "stdlibModuleParser" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "ModuleParser"))))))
(DFunDef false "stdlibModuleParser" ((PVar "enabled") (PVar "notice") (PVar "inputs")) (EApp (EApp (EVar "shippedModuleParser") (EVar "notice")) (EIf (EVar "enabled") (EApp (EVar "Some") (EVar "inputs")) (EVar "None"))))
(DTypeSig true "shippedModuleParser" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "PreludeInputs")) (TyEffect ("IO") None (TyCon "ModuleParser")))))
(DFunDef false "shippedModuleParser" ((PVar "notice") (PVar "inputs")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EApp (EVar "partReader") (ELam (PWild) (EVar "WholePart"))) (EVar "notice")) (EVar "inputs")) (EVar "sourcePart"))) (DoExpr (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "read") (EVar "path")) (EVar "src")))))))
(DTypeSig false "sourcePart" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyTuple (TyCon "SyntaxPart") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "sourcePart" (PWild (PVar "src")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "decls")) (ETuple (EVar "WholePart") (EVar "decls")))) (EApp (EVar "parseLocatedResult") (EVar "src"))))
(DTypeSig true "savedSyntaxFile" (TyFun (TyCon "InterfaceKey") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "savedSyntaxFile" ((PVar "key") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "encodeModuleDecls") (EVar "key")) (EApp (EVar "importsOf") (EVar "decls"))) (EApp (EVar "headsOfModule") (EVar "decls"))) (EVar "decls")))
(DTypeSig true "savedHeadsFile" (TyFun (TyCon "InterfaceKey") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "savedHeadsFile" ((PVar "key") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "encodeModuleDecls") (EVar "key")) (EApp (EVar "importsOf") (EVar "decls"))) (EApp (EVar "headsOfModule") (EVar "decls"))) (EListLit)))
(DTypeSig false "headsOfModule" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "headsOfModule" ((PVar "decls")) (EApp (EApp (EApp (EVar "moduleHeads") (EVar "isDriverPin")) (EApp (EVar "exportedValueNames") (EVar "decls"))) (EVar "decls")))
(DTypeSig false "importsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "importsOf" ((PVar "decls")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "declUseIds") (EVar "decl")))))) (EVar "decls")))
(DData Public "PartLoad" () ((variant "PartLoad" (ConNamed (field "plPartial" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (field "plWhole" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))) ())
(DTypeSig true "newPartLoad" (TyFun (TyCon "Unit") (TyCon "PartLoad")))
(DFunDef false "newPartLoad" (PWild) (ERecordCreate "PartLoad" ((fa "plPartial" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "plWhole" (EApp (EVar "Ref") (EVar "omEmpty"))))))
(DTypeSig true "partialPaths" (TyFun (TyCon "PartLoad") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "partialPaths" ((PVar "state")) (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "state") "plPartial"))))
(DTypeAlias true "StoredHeads" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DTypeSig true "noStoredHeads" (TyCon "StoredHeads"))
(DFunDef false "noStoredHeads" (PWild PWild) (EVar "None"))
(DTypeSig true "stdlibPartParser" (TyFun (TyCon "SyntaxPart") (TyFun (TyCon "StoredHeads") (TyFun (TyCon "String") (TyFun (TyCon "PartLoad") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "ModuleParser")))))))))
(DFunDef false "stdlibPartParser" ((PVar "part") (PVar "stored") (PVar "entry") (PVar "state") (PVar "notice") (PVar "inputs")) (EBlock (DoLet false false (PVar "entryFile") (EApp (EVar "canonicalOrSelf") (EVar "entry"))) (DoLet false true (PVar "unsaved") (ELam ((PVar "path")) (ELam ((PVar "src")) (EMatch (EVar "part") (arm (PCon "HeadsPart") ((GBool (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "path")) (EVar "entryFile")))) (EMatch (EApp (EApp (EVar "stored") (EVar "path")) (EVar "src")) (arm (PCon "Some" (PVar "heads")) () (EApp (EVar "Ok") (ETuple (EVar "HeadsPart") (EVar "heads")))) (arm (PCon "None") () (EApp (EApp (EVar "sourcePart") (EVar "path")) (EVar "src"))))) (arm PWild () (EApp (EApp (EVar "sourcePart") (EVar "path")) (EVar "src"))))))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EApp (EVar "partReader") (ELam ((PVar "file")) (EIf (EBinOp "==" (EVar "file") (EVar "entryFile")) (EVar "WholePart") (EVar "part")))) (EVar "notice")) (EApp (EVar "Some") (EVar "inputs"))) (EVar "unsaved"))) (DoExpr (ELam ((PVar "path") (PVar "src")) (EMatch (EApp (EApp (EVar "read") (EVar "path")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PCon "WholePart") (PVar "decls"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "plWhole")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (ETuple (EVar "src") (EVar "decls"))) (EUnOp "!" (EFieldAccess (EVar "state") "plWhole"))))) (DoExpr (EApp (EVar "Ok") (EVar "decls"))))) (arm (PCon "Ok" (PTuple (POr (PCon "ImportsPart") (PCon "HeadsPart")) (PVar "decls"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "plPartial")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (ETuple (EVar "src") (EVar "decls"))) (EUnOp "!" (EFieldAccess (EVar "state") "plPartial"))))) (DoExpr (EApp (EVar "Ok") (EVar "decls"))))))))))
(DTypeSig true "loadAfter" (TyFun (TyCon "PartLoad") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ModuleParser") (TyCon "ModuleParser")))))
(DFunDef false "loadAfter" ((PVar "state") (PVar "keep") (PVar "whole") (PVar "path") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "state") "plWhole"))) (arm (PCon "Some" (PTuple (PVar "text") (PVar "decls"))) ((GBool (EBinOp "==" (EVar "text") (EVar "src")))) (EApp (EVar "Ok") (EVar "decls"))) (arm PWild () (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "state") "plPartial"))) (arm (PCon "Some" (PTuple (PVar "text") (PVar "decls"))) ((GBool (EBinOp "&&" (EApp (EVar "keep") (EVar "path")) (EBinOp "==" (EVar "text") (EVar "src"))))) (EApp (EVar "Ok") (EVar "decls"))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PVar "decls")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "plPartial")) (EApp (EApp (EVar "omDelete") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "state") "plPartial"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "plWhole")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (ETuple (EVar "src") (EVar "decls"))) (EUnOp "!" (EFieldAccess (EVar "state") "plWhole"))))) (DoExpr (EVar "decls"))))) (EApp (EApp (EVar "whole") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "wholeAfter" (TyFun (TyCon "PartLoad") (TyFun (TyCon "ModuleParser") (TyCon "ModuleParser"))))
(DFunDef false "wholeAfter" ((PVar "state")) (EApp (EApp (EVar "loadAfter") (EVar "state")) (ELam (PWild) (EVar "False"))))
(DTypeSig true "noticeOnce" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "noticeOnce" ((PVar "notice")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (ELam ((PVar "msg")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "msg")) (EUnOp "!" (EVar "seen")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "msg") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "notice") (EVar "msg")))) (ELit LUnit))))))
(DTypeSig false "partReader" (TyFun (TyFun (TyCon "String") (TyCon "SyntaxPart")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "PreludeInputs")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyTuple (TyCon "SyntaxPart") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyEffect ("IO") None (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyTuple (TyCon "SyntaxPart") (TyApp (TyCon "List") (TyCon "Decl")))))))))))))
(DFunDef false "partReader" ((PVar "partOf") (PVar "notice") (PVar "inputs") (PVar "unsaved")) (EBlock (DoLet false false (PVar "enabled") (EApp (EVar "not") (EApp (EVar "interfacesDisabled") (ELit LUnit)))) (DoExpr (EMatch (EVar "inputs") (arm (PCon "Some" (PVar "prelude")) ((GBool (EBinOp "&&" (EVar "enabled") (EBinOp "/=" (EFieldAccess (EVar "prelude") "pnCompiler") (ELit (LString "")))))) (EMatch (EApp (EVar "canonicalizePath") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (arm (PCon "Err" PWild) () (EVar "unsaved")) (arm (PCon "Ok" (PVar "root")) () (ELam ((PVar "path") (PVar "src")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "savedSyntax") (EVar "partOf")) (EVar "notice")) (EVar "root")) (EFieldAccess (EVar "prelude") "pnCompiler")) (EVar "path")) (EVar "src")) (arm (PCon "Some" (PVar "read")) () (EApp (EVar "Ok") (EVar "read"))) (arm (PCon "None") () (EApp (EApp (EVar "unsaved") (EVar "path")) (EVar "src")))))))) (arm PWild () (EVar "unsaved"))))))
(DTypeSig false "savedSyntax" (TyFun (TyFun (TyCon "String") (TyCon "SyntaxPart")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "SyntaxPart") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))
(DFunDef false "savedSyntax" ((PVar "partOf") (PVar "notice") (PVar "root") (PVar "compiler") (PVar "path") (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "canonicalizePath") (EVar "path")))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "moduleIdUnder") (EVar "root")) (EVar "file"))) (ELam ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EBinOp "++" (EVar "file") (ELit (LString "d")))))) (ELam ((PVar "text")) (ELet false (PVar "part") (EApp (EVar "partOf") (EVar "file")) (EMatch (EApp (EApp (EApp (EVar "readModulePart") (EVar "part")) (EApp (EApp (EApp (EVar "moduleDeclsGate") (EVar "mid")) (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (EVar "compiler"))) (EVar "text")) (arm (PCon "Ok" (PTuple PWild (PVar "decls"))) () (EApp (EVar "Some") (ETuple (EVar "part") (EVar "decls")))) (arm (PCon "Err" (PCon "StaleKey" (PLit (LString "sources")))) () (EVar "None")) (arm (PCon "Err" (PCon "StaleKey" (PVar "component"))) ((GBool (EBinOp "==" (EVar "component") (EVar "otherCompiler")))) (EBlock (DoExpr (EApp (EVar "notice") (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib/*.mdkd stale (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString "): parsing sources"))))) (DoExpr (EVar "None")))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EVar "notice") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib/")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "S.replaceFirst") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdkd stale ("))) (EApp (EVar "$core.display") (EApp (EVar "faultComponent") (EVar "fault")))) (ELit (LString "): parsing source"))))) (DoExpr (EVar "None"))))))))))))))
(DData Public "LoadedModule" () ((variant "LoadedModule" (ConNamed (field "lmId" (TyCon "String")) (field "lmPath" (TyCon "String")) (field "lmSource" (TyCon "String")) (field "lmImports" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "probeText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "probeText" ((PVar "ids")) (EBlock (DoLet false false (PVar "imports") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "p")))) (ELit (LString " as P"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "fst") (EVar "p"))))) (ELit (LString ""))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 1)) (EApp (EMethodRef "length") (EVar "ids")) true)) (EVar "ids")))) (DoExpr (EApp (EVar "joinNl") (EBinOp "++" (EVar "imports") (EListLit (ELit (LString "main = 1 + 2")) (ELit (LString ""))))))))
(DData Public "Probe" () ((variant "Probe" (ConNamed (field "pbEntry" (TyCon "String")) (field "pbRoots" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "withProbe" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Probe") (TyEffect ("IO") (Some "e") (TyVar "a"))) (TyEffect ("IO") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))))))
(DFunDef false "withProbe" ((PVar "root") (PVar "ids") (PVar "body")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot make a scratch directory: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "S.trim") (EVar "out"))) (DoLet false false (PVar "entry") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "probe.mdk")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "entry")) (EApp (EVar "probeText") (EVar "ids"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the scratch directory is empty"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write `")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "entry")) (EVar "e")))) (ELit (LString ""))))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "body") (ERecordCreate "Probe" ((fa "pbEntry" (EVar "entry")) (fa "pbRoots" (EListLit (EVar "dir") (EVar "root"))))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the entry is absent only if the body removed it"))) (EApp (EVar "removeFile") (EVar "entry")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the directory is empty once the entry is removed"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EApp (EVar "Ok") (EVar "result")))))))))))
(DTypeSig true "loadModuleClosure" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LoadedModule")))))))
(DFunDef false "loadModuleClosure" ((PVar "root") (PVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "withProbe") (EVar "root")) (EVar "ids")) (ELam ((PVar "probe")) (EApp (EVar "loadProbe") (EVar "probe"))))) (ELam ((PVar "loaded")) (EVar "loaded"))))
(DTypeSig false "loadProbe" (TyFun (TyCon "Probe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "LoadedModule"))))))
(DFunDef false "loadProbe" ((PVar "probe")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EApp (EVar "Ref") (EVar "omEmpty"))) (ELam (PWild) (EVar "None"))) (EFieldAccess (EVar "probe") "pbEntry")) (EFieldAccess (EVar "probe") "pbRoots"))) (DoExpr (EMatch (EFieldAccess (EVar "load") "jlResult") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "loadErrorMessage") (EVar "e")))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EApp (EApp (EMethodRef "traverse") (EApp (EVar "loadedFrom") (EFieldAccess (EVar "load") "jlSources"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "/=" (EFieldAccess (EVar "m") "path") (EFieldAccess (EVar "probe") "pbEntry")))) (EVar "mods"))))))))
(DTypeSig false "loadedFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "LoadedDecls") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LoadedModule")))))
(DFunDef false "loadedFrom" ((PVar "sources") (PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "path" None) (rf "decls" None)) false)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the load returned no source for `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`"))))) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "Ok") (ERecordCreate "LoadedModule" ((fa "lmId" (EVar "mid")) (fa "lmPath" (EVar "path")) (fa "lmSource" (EVar "src")) (fa "lmImports" (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls"))))))))))
(DTypeSig true "moduleFileKeys" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyApp (TyCon "List") (TyCon "FileKey")))))
(DFunDef false "moduleFileKeys" ((PVar "inputs") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "fileKeysFromDigests") (EVar "sha256Hex")) (EVar "moduleFormatVersion")) (EListLit (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc")))) (EFieldAccess (EVar "inputs") "pnCompiler")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "lmId") (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource")) (EFieldAccess (EVar "m") "lmImports")))) (EVar "mods"))))
(DTypeSig true "moduleFileVerdict" (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict")))))
(DFunDef false "moduleFileVerdict" ((PVar "key") (PVar "modulePath")) (EApp (EApp (EApp (EVar "headerVerdict") (EVar "factsFileCodec")) (EVar "key")) (EApp (EVar "moduleInterfacePath") (EVar "modulePath"))))
(DTypeSig false "headerVerdict" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict"))))))
(DFunDef false "headerVerdict" ((PVar "codec") (PVar "key") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "FileMissing")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EApp (EVar "headerVerdictOf") (EVar "codec")) (EVar "key")) (EVar "text")))))
(DTypeSig false "headerVerdictOf" (TyFun (TyCon "ModuleFileCodec") (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyCon "FileVerdict")))))
(DFunDef false "headerVerdictOf" ((PVar "codec") (PVar "key") (PVar "text")) (EMatch (EApp (EApp (EVar "readModuleFileKeyWith") (EVar "codec")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault")))) (arm (PCon "Ok" (PVar "stored")) () (EMatch (EApp (EApp (EVar "keyDifference") (EVar "key")) (EVar "stored")) (arm (PCon "Some" (PVar "component")) () (EApp (EVar "FileStale") (EVar "component"))) (arm (PCon "None") () (EVar "FileLoaded"))))))
(DTypeSig true "moduleFileVerdicts" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileVerdict"))))))))
(DFunDef false "moduleFileVerdicts" ((PVar "inputs") (PVar "root") (PVar "modulePaths")) (EMatch (EApp (EApp (EApp (EVar "loadedVerdicts") (EVar "inputs")) (EVar "root")) (EVar "modulePaths")) (arm (PCon "Some" (PVar "verdicts")) () (EVar "verdicts")) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EApp (EApp (EVar "aloneVerdict") (EVar "inputs")) (EVar "root")) (EVar "p"))))) (EVar "modulePaths")))))
(DTypeSig false "loadedVerdicts" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileVerdict")))))))))
(DFunDef false "loadedVerdicts" ((PVar "inputs") (PVar "root") (PVar "modulePaths")) (EMatch (EApp (EApp (EVar "loadModuleClosure") (EVar "root")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "moduleIdUnder") (EVar "root"))) (EVar "modulePaths"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "mods")) () (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "mods"))) (EApp (EApp (EVar "moduleFileKeys") (EVar "inputs")) (EVar "mods")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EApp (EApp (EVar "verdictAmong") (EVar "keys")) (EVar "root")) (EVar "p"))))) (EVar "modulePaths"))))))))
(DTypeSig false "aloneVerdict" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict"))))))
(DFunDef false "aloneVerdict" ((PVar "inputs") (PVar "root") (PVar "path")) (EMatch (EApp (EApp (EApp (EVar "loadedVerdicts") (EVar "inputs")) (EVar "root")) (EListLit (EVar "path"))) (arm (PCon "Some" (PList (PTuple PWild (PVar "verdict")))) () (EVar "verdict")) (arm PWild () (EApp (EVar "FileStale") (ELit (LString "source"))))))
(DTypeSig false "verdictAmong" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKey"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict"))))))
(DFunDef false "verdictAmong" ((PVar "keys") (PVar "root") (PVar "path")) (EMatch (EApp (EApp (EVar "moduleIdUnder") (EVar "root")) (EVar "path")) (arm (PCon "None") () (EApp (EVar "FileStale") (ELit (LString "source")))) (arm (PCon "Some" (PVar "mid")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "keys")) (arm (PCon "None") () (EApp (EVar "FileStale") (ELit (LString "source")))) (arm (PCon "Some" (PVar "key")) () (EMatch (EApp (EVar "readFile") (EApp (EVar "moduleInterfacePath") (EVar "path"))) (arm (PCon "Err" PWild) () (EVar "FileMissing")) (arm (PCon "Ok" (PVar "facts")) () (EMatch (EApp (EApp (EApp (EVar "headerVerdictOf") (EVar "factsFileCodec")) (EVar "key")) (EVar "facts")) (arm (PCon "FileLoaded") () (EMatch (EApp (EVar "readFile") (EBinOp "++" (EVar "path") (ELit (LString "e")))) (arm (PCon "Err" PWild) () (EApp (EVar "FileStale") (ELit (LString "marked trees (.mdke) missing")))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "receiver") (ERecordCreate "ModuleKey" ((fa "mkModule" (EVar "mid")) (fa "mkSource" (ELit (LString ""))) (fa "mkImports" (EListLit)) (fa "mkGraph" (ELit (LString "")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "decodeModuleFileGatedWith") (EApp (EVar "treeFileCodec") (EVar "facts"))) (EApp (EVar "keyDifference") (EVar "key"))) (EVar "receiver")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "marked trees (.mdke) ")) (EApp (EVar "$core.display") (EApp (EVar "faultComponent") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "syntaxVerdict") (EVar "key")) (EVar "path"))))))))) (arm (PVar "other") () (EVar "other"))))))))))
(DTypeSig false "syntaxVerdict" (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "FileVerdict")))))
(DFunDef false "syntaxVerdict" ((PVar "key") (PVar "path")) (EMatch (EApp (EVar "readFile") (EBinOp "++" (EVar "path") (ELit (LString "d")))) (arm (PCon "Err" PWild) () (EApp (EVar "FileStale") (ELit (LString "parsed declarations (.mdkd) missing")))) (arm (PCon "Ok" (PVar "syntax")) () (EMatch (EApp (EApp (EVar "checkModuleParts") (EApp (EApp (EApp (EVar "moduleDeclsGate") (EFieldAccess (EVar "key") "fkModule")) (EFieldAccess (EVar "key") "fkSource")) (EFieldAccess (EVar "key") "fkCompiler"))) (EVar "syntax")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "parsed declarations (.mdkd) ")) (EApp (EVar "$core.display") (EApp (EVar "faultComponent") (EVar "fault")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EVar "FileLoaded"))))))
(DTypeSig true "highWaterOfSections" (TyFun (TyApp (TyCon "List") (TyCon "ModuleSection")) (TyCon "Int")))
(DFunDef false "highWaterOfSections" ((PVar "sections")) (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "max")) (ELit (LInt 0))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "s") "msInterface") "miExistentials") (EFieldAccess (EFieldAccess (EVar "s") "msInterface") "miPatternAuth")))) (EVar "sections"))))
(DTypeSig true "driveJoin" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "driveJoin" (PWild) (EBlock (DoLet false false (PVar "gctx") (EApp (EVar "probeGraphCtx") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "populateEffectDomainsGraph") (EVar "gctx")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EVar "ioJoinAtoms") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomains") "value")) (EFieldAccess (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)) "diIoJoinGrants")))))
(DTypeSig true "seedCheckedLibraries" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "ServedLibraries")))))))
(DFunDef false "seedCheckedLibraries" ((PVar "stop") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "notice")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "stop")) (EVar "None")) (EVar "notice"))) (DoExpr (EVar "served"))))
(DTypeSig true "seedCheckedNotice" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "ServedLibraries") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "seedCheckedNotice" ((PVar "inputs") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedModuleFiles") (EApp (EApp (EVar "FactFiles") (EVar "None")) (EVar "None"))) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (ETuple (ERecordCreate "ServedLibraries" ((fa "slIds" (EApp (EVar "omKeys") (EFieldAccess (EVar "done") "sdSeeded"))) (fa "slDiags" (EFieldAccess (EVar "done") "sdCarried")))) (EApp (EVar "moduleStaleLine") (EApp (EVar "reverse") (EFieldAccess (EVar "done") "sdVerdicts")))))))
(DTypeSig true "seedNamedLibraries" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyTuple (TyCon "ServedLibraries") (TyApp (TyCon "OrdMap") (TyCon "String"))))))))))
(DFunDef false "seedNamedLibraries" ((PVar "notice") (PVar "maker") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EApp (EApp (EVar "libraryIdentities") (EVar "maker")) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedModuleFiles") (EApp (EApp (EVar "FactFiles") (EVar "None")) (EApp (EVar "Some") (EVar "named")))) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "notice")) (EApp (EMethodRef "toList") (EApp (EVar "moduleStaleLine") (EApp (EVar "reverse") (EFieldAccess (EVar "done") "sdVerdicts")))))) (DoExpr (ETuple (ERecordCreate "ServedLibraries" ((fa "slIds" (EApp (EVar "omKeys") (EFieldAccess (EVar "done") "sdSeeded"))) (fa "slDiags" (EFieldAccess (EVar "done") "sdCarried")))) (EFieldAccess (EVar "done") "sdSeeded")))))
(DTypeSig false "servedHeads" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))
(DFunDef false "servedHeads" ((PVar "inputs") (PVar "served") (PVar "loaded")) (EBlock (DoLet false false (PVar "headed") (EApp (EApp (EApp (EVar "headedOf") (EVar "inputs")) (EVar "served")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "headsBefore") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (ELam (PWild) (EVar "False"))) (EVar "loaded")))))
(DTypeSig false "headedOf" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "headedOf" ((PVar "inputs") (PVar "served") (PVar "loaded")) (EBlock (DoLet false false (PVar "seeded") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "served") "slIds")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "headedAmong") (EVar "inputs")) (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "seeded")))) (EVar "loaded")))))
(DTypeSig true "headedAmong" (TyFun (TyCon "DriveInputs") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "headedAmong" ((PVar "inputs") (PVar "eligible") (PVar "loaded")) (EBlock (DoLet false false (PVar "capture") (EApp (EApp (EVar "captureModulesOf") (EVar "inputs")) (EVar "None"))) (DoLet false false (PVar "sharers") (EApp (EVar "symbolSharers") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "loaded")))) (DoExpr (EApp (EApp (EVar "headedModules") (ELam ((PVar "mid")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "eligible") (EVar "mid")) (EApp (EApp (EApp (EVar "fileServable") (EFieldAccess (EVar "inputs") "diSibling")) (EVar "capture")) (EVar "mid"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "sharers")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "modId") (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EFieldAccess (EVar "m") "decls")))))) (EVar "loaded"))))))
(DTypeSig true "servedFromHeads" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))))
(DFunDef false "servedFromHeads" ((PVar "inputs") (PVar "served") (PVar "partial") (PVar "loaded")) (EBlock (DoLet false false (PVar "headed") (EApp (EApp (EApp (EVar "headedOf") (EVar "inputs")) (EVar "served")) (EVar "loaded"))) (DoLet false false (PVar "read") (EApp (EApp (EVar "omFromNames") (EVar "partial")) (EVar "omEmpty"))) (DoLet false false (PVar "checkedAsHeads") (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "path")) (EVar "read")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "headed")))))) (EApp (EVar "initList") (EVar "loaded"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "path")) (EVar "read")))) (EApp (EVar "last") (EVar "loaded"))))) (DoExpr (EIf (EBinOp "||" (EVar "checkedAsHeads") (EApp (EVar "isSome") (EUnOp "!" (EVar "selectedProfile")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "headsBefore") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (ELam ((PVar "path")) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EVar "loaded")))))))
(DTypeSig true "readAsLoaded" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyEffect ("IO") None (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "readAsLoaded" ((PVar "loaded") (PVar "held")) (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (ETuple (EFieldAccess (EVar "m") "path") (EVar "src")))) (EApp (EVar "loadedSourceOf") (EFieldAccess (EVar "m") "path"))))) (EVar "loaded"))) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources")) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "Some") (EVar "src"))) (arm (PCon "None") () (EApp (EVar "held") (EVar "path"))))))))
(DTypeSig true "servedHeadsUnlessProfile" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "LoadedDecls")))))))
(DFunDef false "servedHeadsUnlessProfile" ((PVar "inputs") (PVar "served") (PVar "loaded")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "servedHeads") (EVar "inputs")) (EVar "served")) (EVar "loaded")))) (arm (PCon "Some" PWild) () (EVar "None"))))
(DTypeSig true "headsBefore" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "List") (TyCon "LoadedDecls"))))))
(DFunDef false "headsBefore" ((PVar "heads") (PVar "already") (PVar "loaded")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PList (PVar "entry"))) (EListLit (EVar "entry"))) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoLet false false (PVar "kept") (EIf (EBinOp "&&" (EApp (EVar "heads") (EFieldAccess (EVar "m") "modId")) (EApp (EVar "not") (EApp (EVar "already") (EFieldAccess (EVar "m") "path")))) (EApp (EVar "headsOfModule") (EFieldAccess (EVar "m") "decls")) (EFieldAccess (EVar "m") "decls"))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "m") ((fa "decls" (EVar "kept")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "loaded"))))
(DTypeSig false "seedModuleFiles" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "SeedState")))))))
(DFunDef false "seedModuleFiles" ((PVar "source") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedFilesFrom") (EVar "source")) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EVar "forgetModuleInterfaces") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "done") "sdSeeded")) (EVar "None") (EApp (EVar "Some") (EVar "mid"))))) (EFieldAccess (EVar "done") "sdVerdicts")))) (DoExpr (EVar "done"))))
(DData Abstract "FactReceipt" () ((variant "FactReceipt" (ConPos (TyCon "String") (TyCon "FileKey") (TyCon "Int") (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "TcDiag"))))) ())
(DData Private "FactMemo" () ((variant "FactMemo" (ConPos (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")) (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt")))))) ())
(DData Private "SeedFiles" () ((variant "FactFiles" (ConPos (TyApp (TyCon "Option") (TyCon "FactMemo")) (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "String"))))) (variant "TreeFiles" (ConPos (TyCon "Int") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "LoadedModule") (TyFun (TyCon "FileKey") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (variant "StoreFacts" (ConPos (TyFun (TyCon "FileKey") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))) ())
(DTypeSig true "seedSessionFacts" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "FactReceipt"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String")))))))))
(DFunDef false "seedSessionFacts" ((PVar "cache") (PVar "notice") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cache")) (EVar "omEmpty"))) (DoExpr (EVar "omEmpty"))) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedFilesFrom") (EApp (EApp (EVar "FactFiles") (EApp (EVar "Some") (EApp (EApp (EVar "FactMemo") (EUnOp "!" (EVar "cache"))) (EVar "kept")))) (EVar "None"))) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cache")) (EUnOp "!" (EVar "kept")))) (DoExpr (EMatch (EApp (EVar "moduleStaleLine") (EApp (EApp (EMethodRef "filter") (EVar "editorFileNotice")) (EApp (EVar "reverse") (EFieldAccess (EVar "done") "sdVerdicts")))) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "notice") (EVar "msg"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EFieldAccess (EVar "done") "sdSeeded")))))
(DTypeSig false "editorFileNotice" (TyFun (TyTuple (TyCon "String") (TyCon "FileVerdict")) (TyCon "Bool")))
(DFunDef false "editorFileNotice" ((PTuple PWild (PCon "FileStale" (PLit (LString "source"))))) (EVar "False"))
(DFunDef false "editorFileNotice" ((PTuple PWild (PCon "FileStale" (PLit (LString "imports"))))) (EVar "False"))
(DFunDef false "editorFileNotice" (PWild) (EVar "True"))
(DTypeSig true "seedStdlibTreeFiles" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String")))))))))
(DFunDef false "seedStdlibTreeFiles" ((PVar "stop") (PVar "inputs") (PVar "owned") (PVar "loaded") (PVar "desugared")) (EMatch (EApp (EVar "heldPreludeEvCounter") (ELit LUnit)) (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "floor")) () (EBlock (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedFilesFrom") (EApp (EApp (EApp (EApp (EApp (EVar "TreeFiles") (EVar "floor")) (EApp (EApp (EVar "omFromPairs") (EVar "desugared")) (EVar "omEmpty"))) (ELam ((PVar "m") PWild) (EFieldAccess (EVar "m") "lmPath"))) (EVar "omEmpty")) (EVar "omEmpty"))) (EVar "inputs")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "stop")) (EVar "None")) (EApp (EVar "moduleStaleLine") (EApp (EVar "reverse") (EFieldAccess (EVar "done") "sdVerdicts"))))) (DoExpr (EFieldAccess (EVar "done") "sdSeeded"))))))
(DTypeSig false "seedFilesFrom" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "SeedState")))))))
(DFunDef false "seedFilesFrom" ((PVar "source") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EIf (EApp (EVar "interfacesDisabled") (ELit LUnit)) (EVar "emptySeed") (EBlock (DoLet false false (PVar "mods") (EApp (EApp (EApp (EVar "stdlibModulesOf") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EVar "seedModules") (EVar "source")) (EApp (EApp (EVar "zip") (EVar "mods")) (EApp (EApp (EVar "moduleFileKeys") (EVar "inputs")) (EVar "mods"))))))))
(DTypeSig false "emptySeed" (TyCon "SeedState"))
(DFunDef false "emptySeed" () (ERecordCreate "SeedState" ((fa "sdSeeded" (EVar "omEmpty")) (fa "sdAgreeing" (EVar "omEmpty")) (fa "sdExpected" (EVar "omEmpty")) (fa "sdCarried" (EVar "omEmpty")) (fa "sdHigh" (ELit (LInt 0))) (fa "sdVerdicts" (EListLit)))))
(DTypeSig false "seedModules" (TyFun (TyCon "SeedFiles") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey"))) (TyEffect ("IO") None (TyCon "SeedState")))))
(DFunDef false "seedModules" ((PVar "source") (PVar "keyed")) (EApp (EApp (EApp (EApp (EVar "seedModulesAfter") (EVar "emptySeed")) (EVar "source")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EFieldAccess (EApp (EVar "fst") (EVar "p")) "lmId"))) (EVar "keyed"))) (EVar "omEmpty"))) (EVar "keyed")))
(DTypeSig false "seedModulesAfter" (TyFun (TyCon "SeedState") (TyFun (TyCon "SeedFiles") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey"))) (TyEffect ("IO") None (TyCon "SeedState")))))))
(DFunDef false "seedModulesAfter" ((PVar "before") PWild PWild (PList)) (EVar "before"))
(DFunDef false "seedModulesAfter" ((PVar "before") (PVar "source") (PVar "ids") (PVar "keyed")) (EBlock (DoLet false false (PVar "join") (EApp (EVar "driveJoin") (ELit LUnit))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EApp (EVar "seedOne") (EVar "source")) (EVar "join")) (EVar "ids"))) (EVar "before")) (EVar "keyed"))) (DoExpr (EApp (EVar "raiseHighWaterTo") (EFieldAccess (EVar "done") "sdHigh"))) (DoExpr (EVar "done"))))
(DTypeSig true "seedStoredFactFiles" (TyFun (TyFun (TyCon "FileKey") (TyCon "String")) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "FactSeed"))))))))))
(DFunDef false "seedStoredFactFiles" ((PVar "base") (PVar "inputs") (PVar "owned") (PVar "libraries") (PVar "saved") (PVar "loaded") (PVar "desugared")) (EBlock (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "filterMap") (EVar "loadedModuleOf")) (EApp (EVar "initList") (EVar "loaded")))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "omFromPairs") (EVar "desugared")) (EVar "omEmpty"))) (DoLet false true (PVar "observed") (ELam ((PVar "among")) (ELam ((PVar "mid")) (ELam ((PVar "decls")) (EBinOp "++" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "owned")) (ELit (LString "stdlib\n")) (ELit (LString ""))) (EApp (EApp (EApp (EVar "observedUnminted") (EVar "among")) (EVar "mid")) (EVar "decls"))))))) (DoLet false false (PTuple (PVar "content") (PVar "keys")) (EApp (EApp (EApp (EApp (EApp (EVar "observedFileKeys") (EVar "saved")) (EVar "observed")) (EVar "inputs")) (EVar "declarations")) (EVar "mods"))) (DoLet false false (PVar "keyed") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "m") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "libraries"))))) (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "keys")))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EApp (EVar "seedModulesAfter") (ERecordUpdate (EVar "emptySeed") ((fa "sdSeeded" (EVar "libraries"))))) (EApp (EApp (EVar "StoreFacts") (EVar "base")) (EVar "content"))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "lmId"))) (EVar "mods"))) (EVar "omEmpty"))) (EVar "keyed"))) (DoExpr (ERecordCreate "FactSeed" ((fa "fsSeeded" (EFieldAccess (EVar "done") "sdSeeded")) (fa "fsAgreeing" (EFieldAccess (EVar "done") "sdAgreeing")) (fa "fsExpected" (EFieldAccess (EVar "done") "sdExpected")) (fa "fsContent" (EVar "content")) (fa "fsCarried" (EFieldAccess (EVar "done") "sdCarried")) (fa "fsKeyed" (EVar "keyed")) (fa "fsGraph" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "lmId") (EFieldAccess (EVar "m") "lmImports")))) (EVar "mods"))))))))
(DData Public "FactSeed" () ((variant "FactSeed" (ConNamed (field "fsSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fsAgreeing" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fsExpected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fsContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fsCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "fsKeyed" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey")))) (field "fsGraph" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig true "seedStoredTreeFiles" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyFun (TyCon "FileKey") (TyCon "String")) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "TreeSeed"))))))))))
(DFunDef false "seedStoredTreeFiles" ((PVar "cutoff") (PVar "headed") (PVar "saved") (PVar "base") (PVar "inputs") (PVar "loaded") (PVar "desugared")) (EBlock (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "filterMap") (EVar "loadedModuleOf")) (EApp (EVar "initList") (EVar "loaded")))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "omFromPairs") (EVar "desugared")) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "content") (PVar "keys")) (EIf (EVar "cutoff") (EApp (EApp (EApp (EApp (EApp (EVar "observedFileKeys") (EVar "saved")) (EVar "observedDecls")) (EVar "inputs")) (EVar "declarations")) (EVar "mods")) (ETuple (EVar "omEmpty") (EApp (EApp (EVar "moduleFileKeys") (EVar "inputs")) (EVar "mods"))))) (DoLet false false (PVar "keyed") (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "keys"))) (DoExpr (EMatch (EApp (EVar "heldPreludeEvCounter") (ELit LUnit)) (arm (PCon "None") () (ERecordCreate "TreeSeed" ((fa "tsSeeded" (EVar "omEmpty")) (fa "tsAgreeing" (EVar "omEmpty")) (fa "tsCarried" (EVar "omEmpty")) (fa "tsContent" (EVar "omEmpty")) (fa "tsKeyed" (EVar "keyed"))))) (arm (PCon "Some" (PVar "floor")) () (EBlock (DoLet false false (PVar "source") (EApp (EApp (EApp (EApp (EApp (EVar "TreeFiles") (EVar "floor")) (EVar "declarations")) (ELam (PWild (PVar "key")) (EApp (EVar "base") (EVar "key")))) (EVar "content")) (EVar "headed"))) (DoLet false false (PVar "done") (EApp (EApp (EVar "seedModules") (EVar "source")) (EVar "keyed"))) (DoExpr (ERecordCreate "TreeSeed" ((fa "tsSeeded" (EFieldAccess (EVar "done") "sdSeeded")) (fa "tsAgreeing" (EFieldAccess (EVar "done") "sdAgreeing")) (fa "tsCarried" (EFieldAccess (EVar "done") "sdCarried")) (fa "tsContent" (EVar "content")) (fa "tsKeyed" (EVar "keyed")))))))))))
(DData Public "TreeSeed" () ((variant "TreeSeed" (ConNamed (field "tsSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tsAgreeing" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tsCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "tsContent" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tsKeyed" (TyApp (TyCon "List") (TyTuple (TyCon "LoadedModule") (TyCon "FileKey"))))))) ())
(DTypeSig false "factsAlone" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "factsAlone" ((PCon "TreeFiles" PWild (PVar "declarations") PWild PWild PWild) (PVar "mid")) (EApp (EApp (EDictApp "any") (EVar "hasHeadBody")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "declarations")))))
(DFunDef false "factsAlone" ((POr (PCon "FactFiles" PWild PWild) (PCon "StoreFacts" PWild PWild)) PWild) (EVar "False"))
(DTypeSig false "observedFileKeys" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))) (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "FileKey")))))))))
(DFunDef false "observedFileKeys" ((PVar "saved") (PVar "observed") (PVar "inputs") (PVar "declarations") (PVar "mods")) (EBlock (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "declarations"))) (EVar "omEmpty"))) (DoLet false false (PVar "digests") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "saved")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "declarations"))) (arm (PTuple (PCon "Some" (PVar "digest")) PWild) () (EVar "digest")) (arm (PTuple PWild (PCon "Some" (PVar "decls"))) () (EApp (EVar "sha256Hex") (EApp (EApp (EApp (EVar "observed") (EVar "among")) (EFieldAccess (EVar "m") "lmId")) (EVar "decls")))) (arm PWild () (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource")))))) (EVar "mods"))) (DoLet false false (PVar "keys") (EApp (EApp (EApp (EApp (EApp (EVar "fileKeysFromDigests") (EVar "sha256Hex")) (EVar "moduleFormatVersion")) (EListLit (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc")))) (EFieldAccess (EVar "inputs") "pnCompiler")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "digest"))) (ETuple (EFieldAccess (EVar "m") "lmId") (EVar "digest") (EFieldAccess (EVar "m") "lmImports")))) (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "digests"))))) (DoExpr (ETuple (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "digest"))) (ETuple (EFieldAccess (EVar "m") "lmId") (EVar "digest")))) (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "digests")))) (EVar "omEmpty")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ERecordUpdate (EVar "key") ((fa "fkSource" (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource"))))))) (EApp (EApp (EVar "zip") (EVar "mods")) (EVar "keys")))))))
(DTypeSig false "observedUnminted" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "observedUnminted" ((PVar "among") (PVar "mid") (PVar "decls")) (EApp (EApp (EVar "observedText") (EVar "mid")) (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EApp (EApp (EApp (EVar "observedRead") (EVar "among")) (EVar "mid")) (EVar "decls")))))
(DTypeSig false "loadedModuleOf" (TyFun (TyCon "LoadedDecls") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadedModule")))))
(DFunDef false "loadedModuleOf" ((PRec "LoadedDecls" ((rf "modId" (PVar "mid")) (rf "path" None) (rf "decls" None)) false)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (ERecordCreate "LoadedModule" ((fa "lmId" (EVar "mid")) (fa "lmPath" (EVar "path")) (fa "lmSource" (EVar "src")) (fa "lmImports" (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls")))))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))
(DTypeSig true "packageSourceDigests" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "packageSourceDigests" ((PVar "inputs") (PVar "loaded")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PTuple (PVar "mid") (PVar "path"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (ETuple (EVar "mid") (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (ETuple (EVar "mid") (EFieldAccess (EVar "m") "path")))) (EApp (EApp (EVar "moduleIdUnder") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EFieldAccess (EVar "m") "path"))))) (EVar "loaded")))) (ELam ((PVar "rows")) (EApp (EVar "Some") (EBinOp "::" (ETuple (ELit (LString "runtime")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (EBinOp "::" (ETuple (ELit (LString "core")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "rows")))))))
(DTypeSig true "loadsStdlibModule" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyCon "Bool")))))
(DFunDef false "loadsStdlibModule" ((PVar "stdlibDir") (PVar "owned") (PVar "loaded")) (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "isStdlibModule") (EVar "stdlibDir")) (EApp (EApp (EVar "omFromNames") (EVar "owned")) (EVar "omEmpty")))) (EApp (EVar "initList") (EVar "loaded"))))
(DTypeSig false "stdlibModulesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "LoadedModule")))))))
(DFunDef false "stdlibModulesOf" ((PVar "stdlibDir") (PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PVar "ownedSet") (EApp (EApp (EVar "omFromNames") (EVar "owned")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EIf (EApp (EApp (EApp (EVar "isStdlibModule") (EVar "stdlibDir")) (EVar "ownedSet")) (EVar "m")) (EApp (EVar "loadedModuleOf") (EVar "m")) (EVar "None")))) (EApp (EVar "initList") (EVar "loaded"))))))
(DTypeSig false "isStdlibModule" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LoadedDecls") (TyCon "Bool")))))
(DFunDef false "isStdlibModule" ((PVar "stdlibDir") (PVar "owned") (PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "owned")) (EBinOp "==" (EApp (EApp (EVar "moduleIdUnder") (EVar "stdlibDir")) (EFieldAccess (EVar "m") "path")) (EApp (EVar "Some") (EFieldAccess (EVar "m") "modId")))))
(DData Private "SeedState" () ((variant "SeedState" (ConNamed (field "sdSeeded" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sdAgreeing" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sdExpected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sdCarried" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TcDiag")))) (field "sdHigh" (TyCon "Int")) (field "sdVerdicts" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileVerdict"))))))) ())
(DTypeSig false "seedOne" (TyFun (TyCon "SeedFiles") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "SeedState") (TyFun (TyTuple (TyCon "LoadedModule") (TyCon "FileKey")) (TyEffect ("IO") None (TyCon "SeedState"))))))))
(DFunDef false "seedOne" ((PVar "source") (PVar "join") (PVar "ids") (PVar "st") (PTuple (PVar "m") (PVar "key"))) (EBlock (DoLet false false (PVar "beside") (EMatch (EVar "source") (arm (PCon "FactFiles" PWild PWild) () (EFieldAccess (EVar "m") "lmPath")) (arm (PCon "TreeFiles" PWild PWild (PVar "base") PWild PWild) () (EApp (EApp (EVar "base") (EVar "m")) (EVar "key"))) (arm (PCon "StoreFacts" (PVar "base") PWild) () (EApp (EVar "base") (EVar "key"))))) (DoLet false false (PVar "alone") (EApp (EApp (EVar "factsAlone") (EVar "source")) (EFieldAccess (EVar "m") "lmId"))) (DoLet false false (PVar "path") (EMatch (EVar "source") (arm (PCon "TreeFiles" PWild PWild PWild PWild PWild) ((GBool (EApp (EVar "not") (EVar "alone")))) (EBinOp "++" (EVar "beside") (ELit (LString "e")))) (arm PWild () (EApp (EVar "moduleInterfacePath") (EVar "beside"))))) (DoLet false false (PVar "content") (EMatch (EVar "source") (arm (PCon "FactFiles" PWild PWild) () (EVar "omEmpty")) (arm (PCon "TreeFiles" PWild PWild PWild (PVar "named") PWild) () (EVar "named")) (arm (PCon "StoreFacts" PWild (PVar "named")) () (EVar "named")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "i")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "i")) (EFieldAccess (EVar "st") "sdSeeded")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "ids")))) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "content"))))) (EFieldAccess (EVar "m") "lmImports"))) (EBlock (DoLet false false (PVar "header") (EMatch (EVar "source") (arm (PCon "TreeFiles" PWild PWild PWild PWild PWild) ((GBool (EApp (EVar "not") (EVar "alone")))) (EApp (EVar "treeFileCodec") (ELit (LString "")))) (arm PWild () (EVar "factsFileCodec")))) (DoExpr (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EApp (EApp (EApp (EVar "headerVerdict") (EVar "header")) (EVar "key")) (EVar "path"))))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EVar "FileMissing"))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "recorded") (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "content")) (EApp (EVar "readObserved") (EVar "beside")) (EApp (EVar "Some") (EApp (EApp (EVar "Observed") (ELit (LString ""))) (EVar "omEmpty"))))) (DoExpr (EMatch (EVar "recorded") (arm (PCon "None") () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EVar "FileMissing"))) (arm (PCon "Some" (PVar "observed")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedDecoded") (EVar "source")) (EVar "join")) (EVar "st")) (EVar "m")) (EVar "key")) (EVar "beside")) (EVar "text")) (EVar "observed"))))))))))))
(DTypeSig false "seedDecoded" (TyFun (TyCon "SeedFiles") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "SeedState") (TyFun (TyCon "LoadedModule") (TyFun (TyCon "FileKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Observed") (TyEffect ("IO") None (TyCon "SeedState")))))))))))
(DFunDef false "seedDecoded" ((PVar "source") (PVar "join") (PVar "st") (PVar "m") (PVar "key") (PVar "beside") (PVar "text") (PCon "Observed" (PVar "own") (PVar "imports"))) (EBlock (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EApp (EVar "receiverKey") (EVar "join")) (EVar "imports")) (EVar "st")) (EVar "m"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readSeedSection") (EVar "source")) (EVar "beside")) (EVar "key")) (EVar "join")) (EVar "receiver")) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))))) (arm (PCon "Ok" (PTuple PWild (PCon "None"))) () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EVar "FileMissing"))) (arm (PCon "Ok" (PTuple (PVar "high") (PCon "Some" (PTuple (PVar "stored") (PVar "carried"))))) () (EMatch (EApp (EApp (EApp (EVar "seedValue") (EVar "source")) (EVar "m")) (EVar "stored")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "withVerdict") (EVar "st")) (EVar "m")) (EApp (EVar "FileStale") (ELit (LString "binder span"))))) (arm (PCon "Some" (PVar "read")) () (EBlock (DoLet false false (PVar "mi") (ERecordUpdate (EVar "read") ((fa "miContent" (EMatch (EVar "source") (arm (PCon "FactFiles" PWild (PCon "Some" (PVar "named"))) () (EApp (EApp (EVar "optionOr") (EVar "own")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "named")))) (arm PWild () (EVar "own"))))))) (DoExpr (EApp (EVar "seedModuleInterfaces") (EListLit (EVar "mi")))) (DoLet false false (PVar "agrees") (EApp (EApp (EDictApp "all") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "imports")) (arm (PCon "Some" (PVar "ident")) () (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "i")) (EFieldAccess (EVar "st") "sdSeeded")) (EApp (EVar "Some") (EVar "ident")))) (arm (PCon "None") () (EVar "True"))))) (EFieldAccess (EVar "m") "lmImports"))) (DoExpr (EApp (EApp (EApp (EVar "withVerdict") (ERecordUpdate (EVar "st") ((fa "sdSeeded" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmId")) (EApp (EVar "moduleInterfaceIdentity") (EVar "mi"))) (EFieldAccess (EVar "st") "sdSeeded"))) (fa "sdAgreeing" (EIf (EVar "agrees") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmId")) (EApp (EVar "observedMark") (EApp (EApp (EVar "Observed") (EVar "own")) (EVar "imports")))) (EFieldAccess (EVar "st") "sdAgreeing")) (EFieldAccess (EVar "st") "sdAgreeing"))) (fa "sdExpected" (EMatch (EVar "source") (arm (PCon "StoreFacts" PWild PWild) () (EApp (EApp (EApp (EVar "expectedWith") (EVar "st")) (EFieldAccess (EVar "m") "lmImports")) (EVar "imports"))) (arm PWild () (EFieldAccess (EVar "st") "sdExpected")))) (fa "sdCarried" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmId")) (EVar "carried")) (EFieldAccess (EVar "st") "sdCarried"))) (fa "sdHigh" (EApp (EApp (EMethodRef "max") (EFieldAccess (EVar "st") "sdHigh")) (EVar "high")))))) (EVar "m")) (EVar "FileLoaded")))))))))))
(DTypeSig false "expectedWith" (TyFun (TyCon "SeedState") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "expectedWith" ((PVar "st") (PVar "mods") (PVar "imports")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "i")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "imports")) (arm (PCon "Some" (PVar "ident")) ((GBool (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "i")) (EFieldAccess (EVar "st") "sdSeeded")) (EApp (EApp (EVar "omHasKey") (EVar "i")) (EVar "acc")))))) (EApp (EApp (EApp (EVar "omInsert") (EVar "i")) (EVar "ident")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EFieldAccess (EVar "st") "sdExpected")) (EVar "mods")))
(DTypeSig false "libraryIdentities" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String"))))))))
(DFunDef false "libraryIdentities" ((PVar "maker") (PVar "inputs") (PVar "owned") (PVar "loaded")) (EApp (EApp (EApp (EVar "libraryIdentitiesOf") (EVar "maker")) (EVar "inputs")) (EApp (EApp (EApp (EVar "stdlibModulesOf") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "owned")) (EVar "loaded"))))
(DTypeSig false "libraryIdentitiesOf" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "LoadedModule")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "libraryIdentitiesOf" ((PVar "maker") (PVar "inputs") (PVar "mods")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "key"))) (ETuple (EFieldAccess (EVar "m") "lmId") (EApp (EVar "sha256Hex") (EBinOp "++" (EBinOp "++" (ELit (LString "mdk-library-2\n")) (EApp (EVar "$core.display") (EApp (EVar "fileKeyText") (EVar "key")))) (ELit (LString ""))))))) (EApp (EApp (EVar "zip") (EVar "mods")) (EApp (EApp (EVar "moduleFileKeys") (ERecordUpdate (EVar "inputs") ((fa "pnCompiler" (EVar "maker"))))) (EVar "mods"))))) (EVar "omEmpty")))
(DData Abstract "Observed" () ((variant "Observed" (ConPos (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "String"))))) ())
(DTypeSig false "observedMark" (TyFun (TyCon "Observed") (TyCon "String")))
(DFunDef false "observedMark" ((PCon "Observed" (PVar "own") (PVar "imports"))) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "::" (EVar "own") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "imports"))))) (ELit (LString ""))))) (EApp (EVar "omKeys") (EVar "imports")))))))
(DTypeSig true "recordedNow" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "recordedNow" ((PVar "identity") (PVar "base")) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "Observed" (PVar "own") (PVar "imports"))) (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "i")) (EBinOp "==" (EApp (EVar "identity") (EVar "i")) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "imports"))))) (EApp (EVar "omKeys") (EVar "imports"))) (EApp (EVar "Some") (EApp (EVar "observedMark") (EApp (EApp (EVar "Observed") (EVar "own")) (EVar "imports")))) (EVar "None")))) (EApp (EVar "readObserved") (EVar "base"))))
(DTypeSig true "observedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "observedPath" ((PVar "base")) (EBinOp "++" (EVar "base") (ELit (LString "p"))))
(DTypeSig true "encodeObserved" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "encodeObserved" ((PVar "own") (PVar "imports") (PVar "facts")) (EBinOp "++" (EApp (EVar "renderSExp") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "observed"))) (EApp (EVar "SAtom") (EVar "own")) (EApp (EVar "SAtom") (EApp (EVar "sha256Hex") (EApp (EVar "headerLine") (EVar "facts")))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "ident"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "i")) (EApp (EVar "SAtom") (EVar "ident")))))) (EVar "imports")))))) (ELit (LString "\n"))))
(DTypeSig false "headerLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headerLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "S.indexOf") (ELit (LString "\n"))) (EVar "text")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "S.take") (EVar "at")) (EVar "text"))) (arm (PCon "None") () (EVar "text"))))
(DTypeSig false "readObserved" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Observed")))))
(DFunDef false "readObserved" ((PVar "base")) (EMatch (ETuple (EApp (EVar "readFile") (EApp (EVar "observedPath") (EVar "base"))) (EApp (EVar "readFile") (EApp (EVar "moduleInterfacePath") (EVar "base")))) (arm (PTuple (PCon "Ok" (PVar "text")) (PCon "Ok" (PVar "facts"))) () (EMatch (EApp (EVar "parseSExp") (EVar "text")) (arm (PCon "Ok" (PCon "SList" (PList (PCon "SAtom" (PLit (LString "observed"))) (PCon "SAtom" (PVar "own")) (PCon "SAtom" (PVar "header")) (PCon "SList" (PVar "imports"))))) () (EIf (EBinOp "==" (EVar "header") (EApp (EVar "sha256Hex") (EApp (EVar "headerLine") (EVar "facts")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pairs")) (EApp (EApp (EVar "Observed") (EVar "own")) (EApp (EApp (EVar "omFromPairs") (EVar "pairs")) (EVar "omEmpty"))))) (EApp (EApp (EMethodRef "traverse") (EVar "observedImport")) (EVar "imports"))) (EVar "None"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "observedImport" (TyFun (TyCon "SExp") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "observedImport" ((PCon "SList" (PList (PCon "SAtom" (PVar "i")) (PCon "SAtom" (PVar "ident"))))) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "ident"))))
(DFunDef false "observedImport" (PWild) (EVar "None"))
(DTypeSig false "readSeedSection" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "String") (TyFun (TyCon "FileKey") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleInterface") (TyApp (TyCon "List") (TyCon "TcDiag"))))))))))))))
(DFunDef false "readSeedSection" ((PVar "source") (PVar "path") (PVar "key") (PVar "join") (PVar "receiver") (PVar "text")) (EBlock (DoLet false false (PVar "decode") (ELam ((PVar "codec")) (EApp (EApp (EApp (EApp (EApp (EVar "decodeModuleSectionCarriedWith") (EVar "codec")) (EApp (EVar "keyDifference") (EVar "key"))) (ELam ((PVar "joins")) (EApp (EApp (EDictApp "any") (ELam ((PVar "j")) (EBinOp "==" (EApp (EVar "joinKey") (EVar "j")) (EApp (EVar "joinKey") (EVar "join"))))) (EVar "joins")))) (EVar "receiver")) (EVar "text")))) (DoExpr (EMatch (EVar "source") (arm (POr (PCon "FactFiles" (PCon "None") PWild) (PCon "StoreFacts" PWild PWild)) () (EApp (EVar "decode") (EApp (EVar "factsFileCodecReading") (EVar "factsSectionReader")))) (arm (PCon "FactFiles" (PCon "Some" (PCon "FactMemo" (PVar "old") (PVar "kept"))) PWild) () (EBlock (DoLet false false (PVar "decoded") (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "key") "fkModule")) (EVar "old")) (arm (PCon "Some" (PCon "FactReceipt" (PVar "bytes") (PVar "valid") (PVar "high") (PVar "mi") (PVar "carried"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "bytes") (EVar "text")) (EApp (EVar "isNone") (EApp (EApp (EVar "keyDifference") (EVar "key")) (EVar "valid")))) (EBinOp "==" (EFieldAccess (EVar "mi") "miKeyText") (EApp (EVar "moduleKeyText") (EVar "receiver")))))) (EApp (EVar "Ok") (ETuple (EVar "high") (EApp (EVar "Some") (ETuple (EVar "mi") (EVar "carried")))))) (arm PWild () (EApp (EVar "decode") (EApp (EVar "factsFileCodecReading") (EVar "fullSectionReader")))))) (DoExpr (EMatch (EVar "decoded") (arm (PCon "Ok" (PTuple (PVar "high") (PCon "Some" (PTuple (PVar "mi") (PVar "carried"))))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "key") "fkModule")) (EApp (EApp (EApp (EApp (EApp (EVar "FactReceipt") (EVar "text")) (EVar "key")) (EVar "high")) (EVar "mi")) (EVar "carried"))) (EUnOp "!" (EVar "kept"))))) (DoExpr (EVar "decoded")))) (arm PWild () (EVar "decoded")))))) (arm (PCon "TreeFiles" PWild PWild PWild PWild PWild) ((GBool (EApp (EApp (EVar "factsAlone") (EVar "source")) (EFieldAccess (EVar "receiver") "mkModule")))) (EApp (EVar "decode") (EApp (EVar "factsFileCodecReading") (EVar "factsSectionReader")))) (arm (PCon "TreeFiles" PWild PWild PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam (PWild) (EApp (EVar "StaleKey") (ELit (LString "interface (.mdki) missing"))))) (EApp (EVar "readFile") (EApp (EVar "moduleInterfacePath") (EVar "path"))))) (ELam ((PVar "facts")) (EApp (EVar "decode") (EApp (EVar "treeFileCodec") (EVar "facts"))))))))))
(DTypeSig false "seedValue" (TyFun (TyCon "SeedFiles") (TyFun (TyCon "LoadedModule") (TyFun (TyCon "ModuleInterface") (TyApp (TyCon "Option") (TyCon "ModuleInterface"))))))
(DFunDef false "seedValue" ((PCon "FactFiles" PWild PWild) PWild (PVar "mi")) (EApp (EVar "Some") (EVar "mi")))
(DFunDef false "seedValue" ((PCon "StoreFacts" PWild PWild) PWild (PVar "mi")) (EApp (EVar "Some") (EVar "mi")))
(DFunDef false "seedValue" ((PAs "source" (PCon "TreeFiles" PWild PWild PWild PWild PWild)) (PVar "m") (PVar "mi")) (EIf (EApp (EApp (EVar "factsAlone") (EVar "source")) (EFieldAccess (EVar "m") "lmId")) (EApp (EVar "Some") (EVar "mi")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "seedValue" ((PCon "TreeFiles" (PVar "floor") (PVar "declarations") PWild PWild (PVar "headed")) (PVar "m") (PVar "mi")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "mi") "miTrees")) (ELam ((PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmId")) (EVar "declarations"))) (ELam ((PVar "decls")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "binderSpan") (EFieldAccess (EVar "trees") "mtMarked"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ownedBinderSpan") (EVar "decls"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "owner") (PVar "target")) () (EIf (EBinOp "/=" (EFieldAccess (EVar "source") "brCount") (EFieldAccess (EVar "target") "brCount")) (EVar "None") (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "reserveModuleEvidence") (EVar "floor")) (EFieldAccess (EVar "trees") "mtEvCount"))) (DoLet false false (PVar "placed") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "relocateTreeInterface") (EVar "owner")) (EVar "source")) (EVar "target")) (EVar "first")) (EVar "mi")) (EVar "trees"))) (DoExpr (EApp (EVar "Some") (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "lmId")) (EVar "headed")) (EApp (EVar "withoutBodies") (EVar "placed")) (EVar "placed")))))))))))))))))
(DTypeSig false "withoutBodies" (TyFun (TyCon "ModuleInterface") (TyCon "ModuleInterface")))
(DFunDef false "withoutBodies" ((PVar "mi")) (ERecordUpdate (EVar "mi") ((fa "miTrees" (EApp (EApp (EMethodRef "map") (ELam ((PVar "trees")) (ERecordUpdate (EVar "trees") ((fa "mtMarked" (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "False"))) (EFieldAccess (EVar "trees") "mtMarked"))))))) (EFieldAccess (EVar "mi") "miTrees"))))))
(DTypeSig false "withVerdict" (TyFun (TyCon "SeedState") (TyFun (TyCon "LoadedModule") (TyFun (TyCon "FileVerdict") (TyCon "SeedState")))))
(DFunDef false "withVerdict" ((PVar "st") (PVar "m") (PVar "verdict")) (ERecordUpdate (EVar "st") ((fa "sdVerdicts" (EBinOp "::" (ETuple (EFieldAccess (EVar "m") "lmId") (EVar "verdict")) (EFieldAccess (EVar "st") "sdVerdicts"))))))
(DTypeSig false "receiverKey" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "SeedState") (TyFun (TyCon "LoadedModule") (TyCon "ModuleKey"))))))
(DFunDef false "receiverKey" ((PVar "join") (PVar "recorded") (PVar "st") (PVar "m")) (ERecordCreate "ModuleKey" ((fa "mkModule" (EFieldAccess (EVar "m") "lmId")) (fa "mkSource" (EApp (EApp (EApp (EVar "moduleSourceKey") (EFieldAccess (EVar "m") "lmId")) (EFieldAccess (EVar "m") "lmPath")) (EFieldAccess (EVar "m") "lmSource"))) (fa "mkImports" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ident")) (ETuple (EVar "i") (EVar "ident")))) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "recorded"))) (EApp (EApp (EVar "omLookup") (EVar "i")) (EFieldAccess (EVar "st") "sdSeeded")))))) (EFieldAccess (EVar "m") "lmImports"))) (fa "mkGraph" (EApp (EVar "joinKey") (EVar "join"))))))
(DTypeSig false "moduleStaleLine" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileVerdict"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "moduleStaleLine" ((PVar "verdicts")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "staleModule")) (EVar "verdicts")) (arm (PList) () (EVar "None")) (arm (PVar "stale") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib module interfaces stale: checking ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "stale")))) (ELit (LString "")))))))
(DTypeSig false "staleModule" (TyFun (TyTuple (TyCon "String") (TyCon "FileVerdict")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "staleModule" ((PTuple (PVar "mid") (PCon "FileStale" (PVar "component")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib/")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "S.replaceFirst") (ELit (LString "."))) (ELit (LString "/"))) (EVar "mid")))) (ELit (LString ".mdk ("))) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleModule" (PWild) (EVar "None"))
