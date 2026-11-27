# META
source_lines=2811
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/build_cmd.mdk — `medaka build`, self-hosted
-- (Stage 4 Phase B.11).  Compiles a
-- user .mdk program to a native binary via the Medaka-hosted LLVM emitter
-- (compiler/entries/llvm_emit_modules_main.mdk) + clang + the C runtime + Boehm GC.
--
-- EMIT STEP = SHELL-OUT (option b).  The
-- emitter is a heavy Medaka program carrying global Ref state (arg-stamp tables,
-- gap log) and writes IR to stdout via putStr.  Driving it in-process would mean
-- importing the entire emitter module graph into this driver AND risking Ref
-- bleed across the build's own elaboration — exactly the fragility the OCaml
-- driver cites for shelling out.  Running a FRESH `medaka run <emitter> …`
-- subprocess gives a clean stdout pipe and pristine Ref state per build, which is
-- what every working harness (test/diff_compiler_llvm_modules.sh, build_cmd.sh)
-- already relies on.  runCommand (#18, native-emittable) is the new capability
-- that makes this expressible in Medaka.
--
-- PATHS.  Selfhost has no Sys.executable_name / getcwd extern, so the driver
-- reads the medaka exe and repo root from the environment (MEDAKA, MEDAKA_ROOT)
-- — supplied by the gate script — falling back to "medaka" / "." .  Backend
-- assets (runtime.mdk, core.mdk, the emitter, medaka_rt.c, the compiler + stdlib
-- dirs) resolve repo-relative exactly as build_cmd.ml does.
--
-- GAP POLICY.  Hard-error (mirrors the MVP): a non-zero emitter exit (an
-- unemittable construct → `panic: … gap …`) or empty IR aborts the build with
-- the emitter's own diagnostic surfaced.

import support.path.{hostText}
import support.diag_codes.{DiagCode(..)}
import list.{take}
import support.util.{joinWith, joinNl, lookupAssoc}
import string.{words, contains, startsWith, endsWith, split, trimAscii, lines}
import frontend.desugar_cache.{
  desugaredPrelude, preludeGeneration, registerPreludeDecls
}
import frontend.desugar.{reserveBinderOrdinals}
import frontend.ast.{Decl}
import types.tc_types.{DriveInputs(..)}
import types.interface_frame.{InterfaceFault(..), KeyGate, sha256Hex}
import types.interface_sexp.{
  InterfaceSection, readInterfaceGated, readInterfaceKey, cacheOfSections,
  interfaceFormatVersion
}
import types.prelude_interface.{
  InterfaceKey, interfaceKeyOf, keysMatch, seedPreludeInterface
}
import types.prelude_elab.{
  PreludeElab, elabKeyOf, readElabFileGated, readElabKeyGated, relocDecls,
  seedPreludeElab
}
import types.prelude_decls.{
  PreludeDecls(..), PreludeTree(..), acceptedDeclsBody, declsKeyOf,
  readDeclsFramedGated
}
import support.stage_count.{forwardStageLines}
import io.{runCommandOk}
import driver.build_vm_runtime.{linkVmRuntime}
import support.timer.{perfEnabled, now, emitPhase}
import driver.loader.{
  entrySearchRoots,
  findProjectRootOrSelf,
  loadErrorMessage,
  packageFaultsOf,
  readDeps,
  readForeignLibs,
  targetSearchRoots,
}
import support.path.{
  dirOf, baseOf, cacheRootOf, chopExt, joinPath, canonicalOrSelf
}
import frontend.parser.{parseResult}
import frontend.parse_cache.{notePreludeParse}
import types.target_profile.{
  TargetProfile, selectedProfile, profileName, targetProfileEnv
}
import backend.wasm_loader.{edgeLoader, edgeBytesLoader}
import backend.runtime_layout.{abiVersion}
import driver.front_gate.{
  GateAsk,
  gateAssignments,
  noGateAssignments,
  readDiagJson,
}
import driver.diagnostics.{
  Diag,
  Severity(..),
  emitDiagExitCode,
  siblingTargetEnv,
  mkDiag,
  parseErrDiag,
  ppDiag,
  ppDiagCliSrc,
}

-- What a build reports back.  `status` is the one human line the CLI prints
-- ("built <in> -> <out>", or the error); everything else the build learned
-- along the way rides BESIDE it as data rather than concatenated onto it, so a
-- consumer that never renders `status` still sees it — `medaka build --json`
-- would otherwise drop a keep-IR failure on the floor for that reason (#2243).
--
--   keptIr        = where --keep-ir copied the IR, when the copy succeeded
--   emitterStderr = the emitter subprocess's own stderr, verbatim ("" = none)
--   notes         = build-STAGE diagnostics (a failed keep-IR copy today)
--   diagEnvelope  = the `--json` route's (entry key, `check --json` envelope)
--                   the emitter child wrote, when it is the build's answer: a
--                   front-end refusal, or a build that went on to succeed
public export data BuildReport = BuildReport {
  status : String,
  keptIr : Option String,
  emitterStderr : String,
  notes : List Diag,
  diagEnvelope : Option (String, String),
}

-- A build either succeeds (writing the binary) or fails; both arms report the
-- same shape, since a build-stage note is worth surfacing whichever way the
-- rest of the build went.  Spelled out at every use rather than hidden behind
-- a one-armed alias so the `Result` instances (map/andThen) stay reachable.
export
buildOk : String -> Result BuildReport BuildReport
buildOk status = Ok BuildReport {
  status = status,
  keptIr = None,
  emitterStderr = "",
  notes = [],
  diagEnvelope = None,
}

export
buildErr : String -> Result BuildReport BuildReport
buildErr status = Err BuildReport {
  status = status,
  keptIr = None,
  emitterStderr = "",
  notes = [],
  diagEnvelope = None,
}

-- Backend target: TNative = the LLVM/clang native binary (default); TWasm =
-- WasmGC via the wasm_emit entry + wasm-tools assemble/validate.
public export data BuildTarget = TNative | TWasm

-- Attach the build-stage findings to a report, whichever arm it is — a
-- --keep-ir note and the emitter's stderr are worth seeing whether the rest of
-- the build (clang / wasm-tools) went on to succeed or fail.
withBuildNotes : Option String ->
  String ->
  List Diag ->
  Result BuildReport BuildReport ->
  Result BuildReport BuildReport
withBuildNotes kept emitErr ns (Ok r) =
  Ok ({ r | keptIr = kept, emitterStderr = emitErr, notes = ns })
withBuildNotes kept emitErr ns (Err r) =
  Err ({ r | keptIr = kept, emitterStderr = emitErr, notes = ns })

-- The child's envelope rides on the report only when it is the build's
-- answer: a build that went on to succeed, or (`refusedWith`) the child's own
-- refusal.  A later failure (clang, wasm-tools) is reported as itself.
withEnvelopeOk : Option (String, String) ->
  Result BuildReport BuildReport ->
  Result BuildReport BuildReport
withEnvelopeOk env (Ok r) = Ok ({ r | diagEnvelope = env })
withEnvelopeOk _ err = err

refusedWith : Option (String, String) ->
  String ->
  Result BuildReport BuildReport
refusedWith env status = Err BuildReport {
  status = status,
  keptIr = None,
  emitterStderr = "",
  notes = [],
  diagEnvelope = env,
}

-- The envelope the child wrote, when this build asked for one.
askedEnvelope : Option GateAsk -> String -> <IO> Option (String, String)
askedEnvelope (Some ask) path =
  if ask.askDiagJson then readDiagJson path else None
askedEnvelope None _ = None

-- The plain-CLI rendering of a report: byte-for-byte what `medaka build`
-- printed when these three facts were string-concatenated onto the status
-- line.  Deliberately NOT `ppDiagCliLines`: that renders an unlocated Diag as
-- "warning: <unknown location>: …", and a build note has never had
-- — nor wanted — a location to point at.
export
ppBuildReport : BuildReport -> String
ppBuildReport r =
  r.status
    ++ (match r.keptIr
      Some p => "\nkept IR: " ++ p
      None => "")
    ++ joinWith "" (map (d => "\n" ++ ppDiag d) r.notes)
    ++ (if stringLength r.emitterStderr == 0 then
      ""
    else
      "\n" ++ r.emitterStderr)

-- ---- environment / asset resolution ----

export
envOr : String -> String -> <IO> String
-- Intentional cross-file duplicate of the same helper in lsp_harness_main.mdk; not consolidating (tiny helper / divergent-by-design backend pair).
-- lint-disable-next-line rule-duplicate-body
envOr name dflt = match getEnv name
  Some v => if v == "" then dflt else v
  None => dflt

-- ---- exe-relative install-layout defaults (D1, DISTRIBUTION-DESIGN.md §4) ----
-- A relocated `medaka` binary can't assume it's running inside this repo, so
-- when MEDAKA_ROOT/MEDAKA_EMITTER are unset we derive them from the running
-- executable's OWN location rather than defaulting to "." (cwd) / "" (broken
-- `medaka run <emitter>` fallback).  The layout `make medaka` already produces —
-- `./medaka`, `./medaka_emitter`, and `stdlib/` all siblings at the repo root —
-- IS this default layout, so the in-repo dev build keeps working with no env
-- vars set: `exeDir ()` is the repo root, exactly what MEDAKA_ROOT needs to be.  An
-- explicit env var always wins (envOr only falls back to these when unset).
export
exeDir : Unit -> <IO> String
exeDir () = dirOf (executablePath ())

export
defaultMedakaRoot : Unit -> <IO> String
-- Shares a signature with `test_process.medakaRoot` and nothing else: that one
-- reads the MEDAKA_ROOT env var, this one derives the root from the running
-- binary's own location, which is the fallback used when no env var is set.
-- `rule-stdlib-reimpl` matches on the declared signature alone, so it cannot
-- tell the two apart; taking its suggestion would both change behavior and
-- point the compiler driver at a test-support module.
-- lint-disable-next-line rule-stdlib-reimpl
defaultMedakaRoot () = exeDir ()

export
defaultMedakaEmitter : Unit -> <IO> String
defaultMedakaEmitter () = joinPath (exeDir ()) "medaka_emitter"

-- Reads a stdlib prelude file (stdlib/runtime.mdk or stdlib/core.mdk) and, on
-- failure, wraps the bare strerror `readFile` returns (e.g. "No such file or
-- directory") in an ACTIONABLE message naming the resolved path and the fix —
-- same style as the MEDAKA_WASM_EMITTER hint below.  Without this, a relocated
-- `medaka` binary with no exe-relative stdlib/ sibling (and no MEDAKA_ROOT set)
-- fails every subcommand with a bare, contextless "No such file or directory"
-- (#132) — the structural exe-relative/MEDAKA_ROOT lookup (above) is correct,
-- but a MISS gave the user nothing to act on.  Prelude reads only — a missing
-- USER file should keep reporting its own bare "No such file or directory:
-- <path>", which is already unambiguous.
-- A parse error in the prelude (stdlib/core.mdk or stdlib/runtime.mdk) would
-- otherwise surface as a bare unlocated `runtime error [E-PANIC]: parse error`: every
-- caller here parses the returned source with the PANICKING `parse`, so a syntax
-- error anywhere in the implicit prelude makes EVERY command die identically with
-- no file, no line, no mention of the prelude — the compiler looks "globally,
-- inexplicably broken" to whoever is editing core.mdk (#510).  Since every
-- command reads the prelude through THIS one function and already renders the
-- `Err` and exits nonzero, validate the parse HERE (via the non-panicking
-- `parseResult`) and, on failure, return the SAME located `file:L:C:` diagnostic
-- `medaka check` prints for a user file — rendered through the shared
-- `parseErrDiag`/`ppDiagCliSrc` machinery — plus a context line naming it as the
-- prelude.  Same shape as the #892 fix for `medaka test`.
--
-- #2234: that validating parse is no longer EXTRA.  Discarding its decls
-- (`Ok _ => Ok src`) and re-parsing the source three more times
-- downstream costs 54.15% of a hello-world `medaka check`, parsing the two
-- prelude files four times each.  The `Ok` payload is published to the
-- prelude parse memo (`frontend/parse_cache.mdk`), so this validation IS the one
-- parse and every downstream `parsePrelude` hits it.  Keep the return type as the
-- SOURCE text: eleven call-site pairs and the whole `analyzeFrom` surface consume
-- it as a String, and the memo reaches them without re-signing any of them.
export
readPreludeFile : String -> <IO> Result String String
readPreludeFile path = do
  src <- readPreludeText path
  validatedPrelude path src

readPreludeText : String -> <IO> Result String String
readPreludeText path = match readFile path
  Err e =>
    Err
      "error: cannot read the stdlib prelude at `\{path}`: \{hostText e}; set MEDAKA_ROOT to your medaka checkout"
  Ok src => Ok src

validatedPrelude : String -> String -> Result String String
validatedPrelude path src = match parseResult src
  Err pe =>
    Err
      "\{ppDiagCliSrc src path (parseErrDiag path pe)}\n  (while loading the implicit prelude)"
  Ok decls =>
    notePreludeParse src decls
    Ok src

-- The two prelude texts in [stdlibDir], `runtime.mdk` then `core.mdk`, as the
-- inputs the running binary reads the prelude's files for, for a verb that
-- drives them.  When `core.mdkd` is fresh for them the desugar memo takes
-- its trees and neither text is parsed: the file's key holds both texts' hashes,
-- and `medaka interface write` writes no file for a text that does not parse.
-- Otherwise each is parsed as `readPreludeFile` parses it, and a failure is
-- reported in the same order: the runtime text's parse error before an
-- unreadable core.
export
readPreludeSources : String -> <IO> Result String PreludeInputs
readPreludeSources stdlibDir =
  readPreludeSourcesAs (buildFingerprint ()) stdlibDir

-- `readPreludeSources` for the files [compiler] wrote: a binary built without
-- an identity of its own (a test) names the writer it trusts.
readPreludeSourcesAs : String -> String -> <IO> Result String PreludeInputs
readPreludeSourcesAs compiler stdlibDir =
  let rtPath = joinPath stdlibDir "runtime.mdk"
  let corePath = joinPath stdlibDir "core.mdk"
  do
    rsrc <- readPreludeText rtPath
    match readPreludeText corePath
      Err e => do
        _ <- validatedPrelude rtPath rsrc
        Err e
      Ok csrc =>
        let inputs = { shippedInputs stdlibDir rsrc csrc |
          pnCompiler = compiler,
        }
        if takePreludeDecls inputs then
          Ok inputs
        else do
          _ <- validatedPrelude rtPath rsrc
          _ <- validatedPrelude corePath csrc
          Ok inputs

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
  | envOr "MEDAKA_NO_INTERFACE" "" /= "" = (FileDisabled, None)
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
  | inputs.pnCompiler == "" || key.ikCompiler == "" = Some "compiler"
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
  | envOr "MEDAKA_NO_INTERFACE" "" /= "" = (FileDisabled, None)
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
-- of prose on stderr.
export
reportStaleLine : (String -> <IO> Unit) ->
  Option (String -> Unit) ->
  Option String ->
  <IO> Unit
reportStaleLine _ _ None = ()
reportStaleLine stop staging (Some msg)
  | envOr "MEDAKA_STRICT" "" /= "" = stop msg
  | otherwise = match staging
    Some stage => stage msg
    None => ePutStrLn msg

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

-- ---- the trailing-Unit auto-print trim ----
-- The interpreter auto-prints main's Unit as a trailing "()\n"; the emitter's
-- IR is captured via subprocess stdout, so strip a trailing "()\n" if present
-- (mirrors strip_trailing_unit in build_cmd.ml).
stripTrailingUnit : String -> String
stripTrailingUnit s =
  let n = stringLength s
  if n >= 3 && stringSlice (n - 3) n s == "()\n" then
    stringSlice 0 (n - 3) s
  else
    s

-- ---- per-invocation scratch directory ----
-- SCRATCH-PATH INVARIANT.  Every temp file this driver stages — the emitted
-- .ll / .wat, and the bare-`-lgc` probe source + probe binary — lives inside ONE
-- directory created by `mktemp -d`, unique to this `medaka build` process, and
-- removed before the driver returns.
--
-- This is the only scheme that is actually collision-proof.  Two earlier ones
-- were not:
--   * keying the IR path on the OUTPUT BASENAME (`/tmp/medaka_build_<base>.ll`)
--     is only *basename*-safe.  /tmp is GLOBAL: two concurrent builds of
--     DIFFERENT inputs that both write `-o <somedir>/out` — different worktrees,
--     different sessions, different repos — collided on one
--     /tmp/medaka_build_out.ll and linked each other's IR.  The failure was not
--     a crash but a stable-looking WRONG binary.
--   * the gc probe paths (/tmp/medaka_build_gcprobe.{c,out}) were FIXED — not
--     uniquified at all.
-- Even keying on the ABSOLUTE output path would not suffice: a rebuild racing
-- itself writes the same output path.  mktemp -d allocates the directory
-- atomically, so uniqueness depends on nothing but the process.  The 6-X
-- template is accepted by both GNU and BSD mktemp (dual-platform).
export
makeTempDir : Unit -> <IO> Result String String
makeTempDir _ =
  let candidates =
    scratchCandidatesFrom
      (envOr "TMPDIR" "")
      (envOr "MEDAKA_SCRATCH" defaultScratchRoot)
  match firstScratchDir candidates
    Ok dir => Ok dir
    Err e => Err (trimAscii e)

-- Returns the first candidate root that yields a directory.  When every
-- candidate fails, the error names each one.
firstScratchDir : List String -> <IO> Result String String
firstScratchDir [] = Err "no scratch directory candidate"
firstScratchDir [root] = makeScratchIn root
firstScratchDir (root :: rest) = match makeScratchIn root
  Ok dir => Ok dir
  Err e => match firstScratchDir rest
    Ok dir => Ok dir
    Err e2 => Err "\{e}; \{e2}"

-- `mkdir -p` alone succeeds on a directory the user cannot write to, so the
-- write test is part of the same probe.
makeScratchIn : String -> <IO> Result String String
makeScratchIn root = match runCommand "sh" [
  "-c",
  "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }",
  "sh",
  root,
]
  Err e => Err e
  Ok (0, _, _) => do
    (out, _) <- runCommandOk "mktemp" [
      "-d",
      joinPath root "medaka_build_XXXXXX",
    ]
    let dir = trimAscii out
    if dir == "" then Err "mktemp -d printed no path" else Ok dir
  Ok (_, _, err) => Err (trimAscii err)

-- `mktemp -d` ignores TMPDIR once its template names a directory, so the root
-- is spelled into the template.  Mirrors test/lib_scratch.sh's routing.
export
defaultScratchRoot : String
defaultScratchRoot = "/var/tmp/medaka-scratch"

-- `/tmp` spelled with or without its trailing slash is the same RAM-backed
-- directory and routes the same way.
isTmpRoot : String -> Bool
isTmpRoot dir = dir == "/tmp" || dir == "/tmp/"

-- An explicit TMPDIR other than /tmp is the user's choice and gets no fallback:
-- an unusable one fails the build rather than landing on the RAM-backed /tmp.
isExplicitScratch : String -> Bool
isExplicitScratch tmpdir = tmpdir /= "" && not (isTmpRoot tmpdir)

scratchCandidatesFrom : String -> String -> List String
scratchCandidatesFrom tmpdir scratch =
  if isExplicitScratch tmpdir then [tmpdir] else [scratch, "/tmp"]

-- The manifest a scratch project gets when a probe for `target` is compiled
-- outside the target's own tree.  It carries the target project's own
-- `[dependencies]`, because dependency names are resolved from the ENTRY's
-- manifest, never from the module search roots (`loader.mdk`'s `readDeps` ->
-- path resolution): a scratch manifest with no `[dependencies]` makes every
-- cross-project import of the target unresolvable in the probe, however many
-- roots the emitter is handed.
--
-- Every dep path is absolutized by canonicalizing the project root FIRST.
-- `readDeps` joins each declared path onto the root literally, so a relatively
-- named target yields a relatively named dep (`sqlite/../parsec`) that would be
-- re-resolved against the scratch dir — a wrong path, and silently so.
export
scratchProjectManifest : String -> String -> <IO> String
scratchProjectManifest projectName target =
  let root = canonicalOrSelf (findProjectRootOrSelf (dirOf target))
  scratchManifestText projectName (readDeps root)

-- A native probe needs the target's declared dependencies AND one private path
-- to the installed stdlib runtime catalog.  The generated dependency name is
-- nonce-qualified by its caller, so it cannot redirect an ordinary target
-- import.  A target that already claims that exact name is an error: replacing
-- it would make a valid project silently compile against another package.
-- The probe's load has the scratch directory as its root package, so the
-- target's own packages are judged here first, from the target: a manifest
-- fault then reads as `check` reports it, naming the project's manifest, and
-- its callers print it as it is.  A git dependency is written as the path of
-- its cache entry, which the probe's load holds to that entry as it would the
-- git line.
export
scratchProbeManifest : String ->
  String ->
  String ->
  <IO> Result ScratchManifestError String
scratchProbeManifest projectName target runtimeDepName =
  let targetRoot = canonicalOrSelf (findProjectRootOrSelf (dirOf target))
  let deps = readDeps targetRoot
  let medakaRoot = canonicalOrSelf (envOr "MEDAKA_ROOT" (defaultMedakaRoot ()))
  let stdlib = joinPath medakaRoot "stdlib"
  if scratchDepExists runtimeDepName deps then
    Err
      (ScratchFailure
        ("native probe scratch manifest: target dependency name "
          ++ runtimeDepName
          ++ " is already declared"))
  else match packageFaultsOf target (targetSearchRoots stdlib target)
    Some fault => Err (TargetPackages (loadErrorMessage fault))
    None =>
      Ok (scratchManifestText projectName (deps ++ [(runtimeDepName, stdlib)]))

-- Why a native probe has no scratch manifest: the target project's packages
-- are invalid (the fault as `check` words it), or the manifest cannot be made
-- (why).  Both are failures, printed differently, not failure and success.
-- lint-disable-next-line rule-clone-type
public export data ScratchManifestError =
  | TargetPackages String
  | ScratchFailure String
  deriving (Eq, Debug)

scratchDepExists : String -> List (String, String) -> Bool
scratchDepExists _ [] = False
scratchDepExists wanted ((name, _) :: rest) =
  name == wanted || scratchDepExists wanted rest

scratchManifestText : String -> List (String, String) -> String
scratchManifestText projectName deps = stringConcat [
  "[project]\nname = \"",
  projectName,
  "\"\n",
  renderScratchDeps deps,
]

renderScratchDeps : List (String, String) -> String
renderScratchDeps [] = ""
renderScratchDeps deps =
  stringConcat ["\n[dependencies]\n", joinNl (map renderScratchDep deps), "\n"]

renderScratchDep : (String, String) -> String
renderScratchDep (name, path) = stringConcat [name, " = \"", path, "\""]

-- Best-effort unlink of every entry the build staged in the scratch dir.  The
-- driver only ever writes flat files there, so removeFile suffices.
removeEntries : String -> List String -> <IO> Unit
removeEntries _ [] = ()
removeEntries dir (n :: rest) =
  bestEffort
    "unlinking staged scratch files at teardown; a leftover file is swept by the next build's startup sweep"
    (removeFile (joinPath dir n))
  removeEntries dir rest

-- Tear the scratch dir down so a build leaks nothing into the scratch root.  Every Result is
-- discarded on purpose: a cleanup failure must never fail an otherwise-good build.
export
cleanupTempDir : String -> <IO> Unit
cleanupTempDir dir = match listDir dir
  Err _ => ()
  Ok entries =>
    removeEntries dir entries
    bestEffort
      "removing the emptied scratch dir at teardown; a leftover dir is swept by the next build's startup sweep"
      (removeDir dir)

-- ---- startup sweep of leaked scratch dirs (issue #97) ----
-- A build stages scratch under makeTempDir's medaka_build_* dir in the scratch root and removes
-- it on the NORMAL exit path (cleanupTempDir).  A build KILLED before that runs —
-- `timeout`, Ctrl-C, OOM, SIGKILL — leaks its dir.  Over a long multi-agent
-- session these accumulated to 96% of a 16 GB RAM-backed tmpfs (1,041 dirs).  A
-- signal trap cannot cover SIGKILL, so instead every build, at startup, sweeps
-- dirs that are provably NOT in use BEFORE creating its own (issue #97 option 2).
--
-- CONCURRENCY SAFETY is the hard constraint: this is the exact file whose
-- per-process-dir design fixed a 19/20 silent-WRONG-binary race, and a sweep that
-- deletes a LIVE build's dir reintroduces it.  The guard is AGE: a dir is removed
-- only if its mtime is older than 6 HOURS — far beyond any real build (seconds to
-- minutes).  A just-created or in-progress dir has a recent mtime, so a
-- concurrently-starting build (parallel worktrees on the same box) is never
-- swept — the age gate IS the concurrency guard.  The predicate is evaluated by
-- `find -mmin +360`, atomic w.r.t. the filesystem and supported by BOTH GNU find
-- (Linux) and BSD find (macOS), so no "now" primitive is needed and the module
-- stays self-contained.
--
-- BEST-EFFORT: the sweep must never fail or slow a build.  Every failure mode —
-- `find` absent, a foreign user's dir we cannot remove, a dir another process
-- removed mid-sweep — is swallowed (the Err arm is (), and cleanupTempDir already
-- discards every Result).  A leaked dir only ever holds the flat files a build
-- stages (program.ll, the gc probe, a stub .mdk / obj), so cleanupTempDir's
-- listDir + flat removeFile + removeDir tears it down exactly as for a live build.
sweepStaleTempDirs : Unit -> <IO> Unit
sweepStaleTempDirs _ =
  sweepEachRoot
    (sweepRootsFrom
      (envOr "TMPDIR" "")
      (envOr "MEDAKA_SCRATCH" defaultScratchRoot))

-- Every root a build may have staged under, and /tmp.
sweepRootsFrom : String -> String -> List String
sweepRootsFrom tmpdir scratch =
  if isExplicitScratch tmpdir then [tmpdir, "/tmp"] else [scratch, "/tmp"]

sweepEachRoot : List String -> <IO> Unit
sweepEachRoot [] = ()
sweepEachRoot (r :: rest) =
  sweepRoot r
  sweepEachRoot rest

sweepRoot : String -> <IO> Unit
sweepRoot root =
  let findArgs = [
    "-H",
    root,
    "-mindepth",
    "1",
    "-maxdepth",
    "1",
    "-type",
    "d",
    "-name",
    "medaka_build_*",
    "-mmin",
    "+360",
  ]
  match runCommand "find" findArgs
    Ok (_, out, _) => sweepEachStale (filter (/= "") (split "\n" out))
    Err _ => ()

sweepEachStale : List String -> <IO> Unit
sweepEachStale [] = ()
sweepEachStale (d :: rest) =
  cleanupTempDir d
  sweepEachStale rest

-- ---- Boehm GC flag detection (GC_PREFIX override → pkg-config → brew → bare -lgc) ----
-- Returns Some (cflags, libs) or None.  tmpDir is the caller's per-invocation
-- scratch dir (the bare-lgc probe is staged inside it).  GC_PREFIX, when set,
-- names a Boehm GC install prefix directly and skips every other probe — the
-- deterministic override libgcMissingError's message has always advertised;
-- previously nothing ever read the env var, so the advice was aspirational.
detectGC : String -> String -> <IO> Option (List String, List String)
detectGC cc tmpDir =
  let gcPrefix = envOr "GC_PREFIX" ""
  if gcPrefix /= "" then
    detectGCPrefix gcPrefix
  else match runCommand "pkg-config" ["--exists", "bdw-gc"]
    -- fail-open-by-design: a pkg-config miss falls through to the brew probe.
    Ok (0, _, _) =>
      let cflags = gcQuery "pkg-config" ["--cflags", "bdw-gc"]
      let archive =
        gcArchiveIn (gcQuery "pkg-config" ["--variable=libdir", "bdw-gc"])
      let libs =
        if archive == "" then
          words (gcQuery "pkg-config" ["--libs", "bdw-gc"])
        else
          gcStaticLibs
            archive
            (words (gcQuery "pkg-config" ["--static", "--libs", "bdw-gc"]))
      Some (words cflags, libs)
    _ => detectGCBrew cc tmpDir

-- The path of the static libgc archive in libDir, or "" when there is none.
-- Linking the archive instead of the shared library lets the linker resolve
-- libgc's thread-local free-list lookup and its internal calls directly, and
-- every allocation pays for those (#503).  Where no archive is installed the
-- build keeps `-lgc`, so a produced binary then needs libgc at run time.
gcArchiveIn : String -> <IO> String
gcArchiveIn libDir =
  let archive = joinPath libDir "libgc.a"
  if libDir /= "" && fileExists archive then archive else ""

-- `pkg-config --static --libs` with `-lgc` replaced by the archive path, which
-- keeps the archive's own dependencies (`-lpthread`, `-ldl` on older glibc).
gcStaticLibs : String -> List String -> List String
gcStaticLibs archive libs = map (t => if t == "-lgc" then archive else t) libs

-- The inverse, for the link retry: each libgc archive path becomes `-L<its dir>
-- -lgc`.  Flags with no archive come back unchanged.
gcSharedLibs : List String -> List String
gcSharedLibs libs = flatMap gcSharedFlag libs

gcSharedFlag : String -> List String
gcSharedFlag t =
  if t == "libgc.a" || endsWith "/libgc.a" t then
    ["-L" ++ dirOf t, "-lgc"]
  else
    [t]

-- Link flags for a Boehm GC install prefix: its archive if it has one.
gcPrefixLibs : String -> <IO> List String
gcPrefixLibs prefix =
  let libDir = joinPath prefix "lib"
  let archive = gcArchiveIn libDir
  if archive == "" then ["-L" ++ libDir, "-lgc"] else [archive]

-- GC_PREFIX override: same header check and flag shape as detectGCBrew's
-- discovered prefix, but skips the `brew --prefix` shell-out since the
-- caller already knows the path — the deterministic construction for
-- "libgc genuinely unfindable" (a nonexistent GC_PREFIX can never resolve,
-- unlike a bare -lgc probe whose failure is entangled with PATH/toolchain
-- state — see detectGCBare's caller-facing note).
detectGCPrefix : String -> <IO> Option (List String, List String)
detectGCPrefix prefix =
  if fileExists (joinPath prefix "include/gc.h") then
    Some (["-I" ++ joinPath prefix "include"], gcPrefixLibs prefix)
  else
    None

-- fail-open-by-design: a nonzero exit here reports "" — same fallback as
-- a spawn failure below — since the caller has no better flags to offer.
gcQuery : String -> List String -> <IO> String
gcQuery prog args = match runCommand prog args
  Ok (_, out, _) => trimAscii out
  Err _ => ""

detectGCBrew : String -> String -> <IO> Option (List String, List String)
detectGCBrew cc tmpDir = match runCommand "brew" ["--prefix", "bdw-gc"]
  -- fail-open-by-design: a brew miss falls through to the bare -lgc probe.
  Ok (0, out, _) =>
    let prefix = trimAscii out
    if prefix /= "" && fileExists (joinPath prefix "include/gc.h") then
      Some (["-I" ++ joinPath prefix "include"], gcPrefixLibs prefix)
    else
      detectGCBare cc tmpDir
  _ => detectGCBare cc tmpDir

-- Bare -lgc probe: compile a trivial gc.h program from a temp source.  Both the
-- probe source and its output binary go in the per-invocation scratch dir — they
-- must not be fixed /tmp paths, which two concurrent builds race on.
detectGCBare : String -> String -> <IO> Option (List String, List String)
detectGCBare cc tmpDir =
  let probe = joinPath tmpDir "gcprobe.c"
  let probeOut = joinPath tmpDir "gcprobe.out"
  match writeFile probe "#include <gc.h>\nint main(void){return 0;}\n"
    -- fail-open-by-design: a failed bare-lgc probe reports "no libgc found"
    -- (None), the final detectGC arm, not a build error of its own.
    Err _ => None
    Ok _ => match runCommand cc [probe, "-lgc", "-o", probeOut]
      Ok (0, _, _) => Some ([], ["-lgc"])
      _ => None

-- The one platform probe for this file: is the host Darwin? A probe that
-- cannot run, or exits non-zero, answers no (fail-open-by-design), so every
-- caller takes the Linux/GNU default. Re-probed per call, never a load-time value.
onDarwin : Unit -> <IO> Bool
onDarwin _ = match runCommand "uname" ["-s"]
  Ok (0, out, _) => trimAscii out == "Darwin"
  _ => False

-- Single platform-aware message for every detectGC failure (issue #2514) —
-- called from all three `None => buildErr …` sites so the three copies —
-- otherwise identical, macOS-only-advice literal strings even on Linux —
-- can't drift again.
libgcMissingError : Unit -> <IO> String
libgcMissingError _ =
  if onDarwin () then
    "error: libgc not found; install it with `brew install bdw-gc` or set GC_PREFIX to its prefix"
  else
    "error: libgc not found; install it with `apt install libgc-dev` or set GC_PREFIX to its prefix"

-- ---- section-level dead-code-elim flags (issue #120) ----
-- -ffunction-sections/-fdata-sections put each fn/global in its own section so
-- the LINKER's real relocation graph (not source-level analysis) decides what
-- survives: source DCE (compiler/ir/dce.mdk) cannot prune an impl — dict-
-- passing means pruning one could be a silent miscompile, so it keeps every
-- DImpl/DInterface WHOLE — but the linker sees the actual call/dict
-- relocations and recovers exactly what source DCE is obliged to leave
-- behind (measured 77% smaller on a sample fixture: 192,336 -> 44,088 bytes,
-- byte-identical program output). Compile flags are identical on both
-- toolchains (GNU as and Apple clang both accept them).
gcSectionsCflags : List String
gcSectionsCflags = ["-ffunction-sections", "-fdata-sections"]

-- The matching LINKER flag differs by platform: GNU ld/gold/lld (Linux) take
-- `--gc-sections`; macOS's ld64 has no such flag and uses `-dead_strip`
-- instead. Detected via onDarwin (rather than hardcoded) so this stays
-- correct on the Mac smoke-test machine — the AGENTS.md dual-platform
-- invariant. Falls back to the GNU flag if the probe fails (matches every
-- other best-effort probe in this file).
gcSectionsLinkFlag : Unit -> <IO> String
gcSectionsLinkFlag _ =
  if onDarwin () then "-Wl,-dead_strip" else "-Wl,--gc-sections"

-- ---- the runtime in the ThinLTO link (#3374) ----
-- The program IR and runtime/medaka_rt.c go through ONE ThinLTO link, so the
-- runtime's one-line helpers (mdk_alloc, mdk_bit_*, mdk_num_*) inline into the
-- program instead of staying calls across an object boundary.  Measured on a
-- PBKDF2-HMAC-SHA-256 loop: 77-83 us/iter linked plain, 42-60 with ThinLTO.
-- The link is faster on a small program and slower on a large one (pds/serve.mdk:
-- 12.6s to 20s), since the program half is one module the backend cannot split.
--
-- Detected per build.  A toolchain that cannot do it gets the plain link, never
-- a failure:
--   * the compiler must be clang (gcc has no -flto=thin);
--   * off Darwin the link needs lld, and only the ld.lld clang itself resolves
--     (`-print-prog-name`), which is the one whose bitcode reader matches the
--     bitcode clang writes.  Apple's ld64 reads ThinLTO bitcode itself
--     (written from its documentation; no Darwin box was available to test).
-- MEDAKA_NO_LTO (any non-empty value) forces the plain link.  It is for a
-- consumer that needs a NATIVE runtime object, which `ld -r` can merge and
-- bitcode it cannot: test/diff_compiler_llvm_ffi.sh and the memcheck probe in
-- pds/test/constant_time_signing.sh.
--
-- One reader for the link, the runtime-object cache and `--emit-rt-obj`, so the
-- three always agree on whether the runtime is bitcode.  Returns the extra
-- linker flags (none on Darwin), or None for the plain link.
detectLto : String -> <IO> Option (List String)
detectLto cc =
  if envOr "MEDAKA_NO_LTO" "" /= "" then
    None
  else match runCommand cc ["--version"]
    Ok (0, out, _) => if contains "clang" out then ltoLinker cc else None
    -- fail-open-by-design: a compiler that cannot report its version gets the
    -- plain link, which is what it got before ThinLTO existed.
    _ => None

ltoLinker : String -> <IO> Option (List String)
ltoLinker cc = if onDarwin () then Some [] else lldFlags cc

lldFlags : String -> <IO> Option (List String)
lldFlags cc = match runCommand cc ["-print-prog-name=ld.lld"]
  Ok (0, out, _) =>
    let path = trimAscii out
    if startsWith "/" path && fileExists path then
      Some ["-fuse-ld=lld"]
    else
      None
  -- fail-open-by-design: no lld is the plain link, not an error.
  _ => None

-- The compile flag every ThinLTO input takes.
ltoCflags : Option (List String) -> List String
ltoCflags None = []
ltoCflags (Some _) = ["-flto=thin"]

ltoLinkFlags : Option (List String) -> List String
ltoLinkFlags None = []
ltoLinkFlags (Some linker) = "-flto=thin" :: linker

-- The name clang records for the program module.  Under ThinLTO it feeds the
-- module hash that suffixes every promoted local symbol (`f.llvm.<hash>`).  Left
-- to default it is the IR file's path, inside a per-build mktemp directory, and
-- two builds of one program would differ in their symbol tables.
programModuleName : String
programModuleName = "source_filename = \"program.ll\"\n"

nativeAbiDefine : String -> Bool
nativeAbiDefine line = match words line
  "#define" :: "MDK_ABI_VERSION" :: _ => True
  "#" :: "define" :: "MDK_ABI_VERSION" :: _ => True
  _ => False

nativeHeaderMatchesAbi : String -> <IO> Bool
nativeHeaderMatchesAbi root =
  match readFile (joinPath root "runtime/medaka_abi.h")
    Ok header => match filter nativeAbiDefine (lines header)
      [definition] =>
        definition == "#define MDK_ABI_VERSION \{intToString abiVersion}"
      _ => False
    Err _ => False

nativeIrMatchesAbi : String -> String -> <IO> Bool
nativeIrMatchesAbi root ir =
  startsWith "; mdk-abi-version \{intToString abiVersion}\n" ir
    && nativeHeaderMatchesAbi root

nativeAbiError : String
nativeAbiError =
  "error: emitter output or runtime header does not match native runtime ABI \{intToString abiVersion}; rebuild with `make medaka` and check MEDAKA_ROOT"

-- ---- keep-IR (--keep-ir / MEDAKA_KEEP_IR) ----
-- Normally the emitted IR lives ONLY inside the per-process scratch dir
-- (makeTempDir) and is gone the instant the build returns — which is exactly
-- the problem for the project's #1 bug class ("check green / build silently
-- wrong"): the IR that actually produced the binary is the evidence, and by
-- default we destroy it.  `--keep-ir` (or the env var, for a build shelled out
-- by something else, e.g. a test harness) copies that IR to a PREDICTABLE
-- path next to the output binary — outPath ++ ".ll" (native) / ".wat" (wasm)
-- — and reports the path in the build's own result message.  Purely additive:
-- with neither the flag nor the env var set, effectiveKeepIr is False and
-- nothing about the scratch-dir lifecycle changes.
--
-- WHY "next to the output binary" is safe under concurrency, even though two
-- DIFFERENT builds sharing one `-o` is the exact shape that broke IR-path
-- uniqueness before (see makeTempDir's doc comment): here the compile itself
-- never reads this path — the kept file is a copy of IR that a build already
-- finished reading out of ITS OWN private tmpDir, written purely for the
-- human afterward.  So a foreign build can never be compiled from another
-- build's IR (the actual historical failure mode — a stable-looking WRONG
-- binary).  What remains is the ordinary last-write-wins race on `outPath`
-- itself when two builds target the same output path concurrently — a
-- pre-existing, accepted property of sharing an output path (the binary at
-- outPath already has it) — the kept-IR file just shares that same, already-
-- understood race, not a new one.
effectiveKeepIr : Bool -> <IO> Bool
effectiveKeepIr cliFlag = cliFlag || envOr "MEDAKA_KEEP_IR" "" /= ""

-- The diagnostic code a failed keep-IR copy reports under.  Registered in
-- compiler/DIAGNOSTIC-CODES-DESIGN.md alongside R-BUILD-FAILED.
export
keepIrFailedCode : DiagCode
keepIrFailedCode = WKeepIrFailed

-- Best-effort: a kept-IR write failure must never fail an otherwise-good
-- build, so its outcome becomes report DATA either way — the destination path
-- on success, a warning `Diag` on failure.  Returning the two separately (and
-- not a rendered string) is what lets `build --json` report the failure at all
-- (#2243); the plain CLI's wording is reassembled by `ppBuildReport`.
keepIrOutcome : String -> String -> <IO> (Option String, List Diag)
keepIrOutcome path contents = match writeFile path contents
  Ok _ => (Some path, [])
  Err e => (
    None,
    [
      mkDiag
        SevWarning
        keepIrFailedCode
        "could not keep IR at \{path}: \{hostText e}"
        None,
    ],
  )

-- ---- the build pipeline ----
-- A build request is two values.  `BuildPaths` names the files and programs a
-- build touches; none has a sensible default, so a caller always supplies all
-- five.  `BuildOptions` holds the switches, which all default off.
--
-- BuildPaths:
--   bpRoot   = repo root (assets live under it)
--   bpMedaka = path to the medaka exe (for the emit shell-out)
--   bpCc     = C compiler
--   bpInput  = absolute path of the user .mdk entry
--   bpOut    = output binary path
public export data BuildPaths = BuildPaths {
  bpRoot : String,
  bpMedaka : String,
  bpCc : String,
  bpInput : String,
  bpOut : String,
}

-- BuildOptions:
--   boKeepIr = True iff `--keep-ir` was passed on the command line (OR'd with
--              MEDAKA_KEEP_IR inside effectiveKeepIr)
--   boQuietEmit = True on the `--json` route only.  On that route the
--              child's verdict reaches stdout as the envelope it writes
--              (`diagEnvelope`), so its stderr is not forwarded:
--              docs/ops/CLI-CONFORMANCE.md exemplar X9 pins empty stderr for the
--              `--json` route.  A failing emit still carries the child's text,
--              through the report's `status` and into `cjBuildFailedJson`, so
--              nothing goes silent.
--   boStamp  = True iff `--stamp-build` was passed: link a provenance object so
--              the binary's own `buildCommit`/`buildFingerprint`/`buildDate` read
--              real strings instead of "" (see provenanceObject).  The wasm target
--              has no such object and ignores it.
--   boExtraRoots = additional search roots appended AFTER the P0-13 inputRoots
--              set; native only.
--   boStrictEmit = arms `MEDAKA_STRICT=1` for the emit subprocess only; native
--              only (see `runBuildNativeRoots`).
--   boProfile = which clang flags the link takes; native only.
--   boRealTarget = the sibling target a synthesized test entry drives, handed to
--              the emitter child; the wasm path always unsets it.
public export data BuildOptions = BuildOptions {
  boKeepIr : Bool,
  boQuietEmit : Bool,
  boStamp : Bool,
  boExtraRoots : List String,
  boStrictEmit : Bool,
  boProfile : BuildProfile,
  boRealTarget : Option String,
}

-- Every switch off; a caller overrides only what it needs.
export
defaultBuildOptions : BuildOptions
defaultBuildOptions = BuildOptions {
  boKeepIr = False,
  boQuietEmit = False,
  boStamp = False,
  boExtraRoots = [],
  boStrictEmit = False,
  boProfile = BuildNormal,
  boRealTarget = None,
}

-- The `BuildPaths` of a native engine's probe build: root, `medaka` and `cc`
-- come from the environment, the entry and output vary per caller.
export
probeBuildPaths : String -> String -> <IO> BuildPaths
probeBuildPaths input out =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  BuildPaths {
    bpRoot = root,
    bpMedaka = envOr "MEDAKA" (joinPath root "medaka"),
    bpCc = envOr "CC" "clang",
    bpInput = input,
    bpOut = out,
  }

-- What `medaka test`'s native engines ask for: a probe link, with the child's
-- staleness check strict.
export
probeBuildOptions : BuildOptions
probeBuildOptions = { defaultBuildOptions |
  boStrictEmit = True,
  boProfile = BuildProbe,
}

-- target = TNative (LLVM/clang) | TWasm (WasmGC + wasm-tools)
-- options = this verb path honours only `boKeepIr`, `boQuietEmit` and `boStamp`
--           (wasm: `boKeepIr` and `boQuietEmit`); every other field is ignored
--           and exists for the engine entry `runBuildNativeRoots`.  The wasm path
--           passes `boRealTarget = None` to `runEmitterFor`: the sibling target
--           stays unset there.
-- frontGate = `Some ask` when the emitter child runs the program's front-end
--             gate (`driver/front_gate.frontGate`): the `build` verb, whose
--             process does no front-end work of its own.  `askDiagJson` (the
--             `--json` route) also has the child write its verdict as
--             `check --json`'s envelope, read back into `diagEnvelope`.  `None`
--             starts the child ungated, as every other caller does.
export
runBuild : BuildTarget ->
  BuildPaths ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuild TNative paths options frontGate =
  sweepStaleTempDirs ()
  runBuildNative paths options frontGate
runBuild TWasm paths options frontGate =
  sweepStaleTempDirs ()
  runBuildWasm paths options frontGate

-- ---- native (LLVM/clang) target — the original path ----
-- Wrapper: the per-invocation scratch dir (see makeTempDir) comes from
-- withBuildScratch, so the .ll is still on disk while clang reads it.
runBuildNative : BuildPaths ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildNative paths options frontGate =
  withBuildScratch (tmpDir => runBuildNativeIn paths tmpDir options frontGate)

-- Runs `build` in a fresh scratch dir and tears it down after, whatever the
-- outcome.  `res` is bound (and so fully forced: Medaka is strict) BEFORE
-- cleanupTempDir runs, so the scratch files are still on disk while the
-- build's last child reads them.
withBuildScratch : (String -> <IO> Result BuildReport BuildReport) ->
  <IO> Result BuildReport BuildReport
withBuildScratch build = match makeTempDir ()
  Err e =>
    buildErr "error: could not create a scratch directory for the build: \{e}"
  Ok tmpDir =>
    let res = build tmpDir
    cleanupTempDir tmpDir
    res

-- The build verb's root set: the plain P0-13 roots with nothing extra appended.
runBuildNativeIn : BuildPaths ->
  String ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildNativeIn paths tmpDir options frontGate =
  runBuildNativeRootsGo
    paths
    tmpDir
    { defaultBuildOptions |
      boKeepIr = options.boKeepIr,
      boQuietEmit = options.boQuietEmit,
      boStamp = options.boStamp,
    }
    frontGate

-- Probe the C compiler before the link, so a missing/misconfigured `cc`
-- (respects CC — never hardcodes "clang") is diagnosed as such instead of
-- surfacing as an opaque "clang failed linking" from deep inside the link step
-- (issue #2514).  It runs after a successful emit, not before it: the emitter
-- child may be the build's front end, and a diagnostic about the program comes
-- before a complaint about a tool.
probeClang : String -> <IO> Option Unit
probeClang cc = match runCommand cc ["--version"]
  -- fail-open-by-design: any non-clean version check reports "missing"
  -- (None), same as a spawn failure, so the caller shows clangMissingError.
  Ok (0, _, _) => Some ()
  _ => None

-- Platform-aware "cc not found" message — via onDarwin, so the install command
-- matches the platform actually running rather than always reading macOS advice.
clangMissingError : String -> <IO> String
clangMissingError cc =
  if onDarwin () then
    "error: \{cc} not found; install the Xcode Command Line Tools with `xcode-select --install`"
  else
    "error: \{cc} not found; install it with `apt install clang`"

-- Like runBuildNativeIn, but callers may supply `boExtraRoots` — additional
-- search roots appended AFTER the P0-13 inputRoots set. Needed by a caller
-- whose entry file lives in a mktemp -d scratch dir, where entrySearchRoots
-- (walking up from the entry's own dir) resolves nothing useful: the native
-- test engines (`native_doctest`, `native_props`, `native_probe`,
-- `native_test_decls`) build a synthesized entry there and must still see the
-- real project's import roots.
--
-- `boStrictEmit` arms `MEDAKA_STRICT=1` for the emit subprocess only (#2679).
-- What it bought is now the default: under ruling 3 shape (a) the child's
-- elaboration gate is HARD for every build, so a probe that does not typecheck
-- can no longer link, run and report `pass` — which is the property #2679 asked
-- for and `diff_compiler_test_native` pins. What the flag still selects in the
-- child is the OTHER thing `MEDAKA_STRICT` governs, the source-fingerprint
-- staleness check ([B-STALENESS]), which it turns from a warning into exit 1 for
-- these synthesized entries.
--
-- The front-end gate is deliberately not a `BuildOptions` field: this exported
-- entry never selects one (`runBuildNativeRootsGo` takes it, `runBuild` supplies it).
export
runBuildNativeRoots : BuildPaths ->
  String ->
  BuildOptions ->
  <IO> Result BuildReport BuildReport
runBuildNativeRoots paths tmpDir options =
  -- The callers are `medaka test`'s native engines: the project profile gates
  -- the test verb's own typecheck, and these synthesized entries are an engine
  -- detail that runs under no profile, so the child is handed none.
  let held = !selectedProfile
  selectedProfile := None
  let res = runBuildNativeRootsGo paths tmpDir options None
  selectedProfile := held
  res

-- `runBuildNativeRoots` with the emitter child's front-end gate selectable
-- (`runBuild`'s `frontGate`); the exported entry never selects it.
runBuildNativeRootsGo : BuildPaths ->
  String ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildNativeRootsGo paths tmpDir options frontGate =
  let root = paths.bpRoot
  let inputAbs = paths.bpInput
  let outPath = paths.bpOut
  let cc = paths.bpCc
  let emitter = joinPath root "compiler/entries/llvm_emit_modules_main.mdk"
  let runtimeP = joinPath root "stdlib/runtime.mdk"
  let preludeP = joinPath root "stdlib/core.mdk"
  let rtC = joinPath root "runtime/medaka_rt.c"
  let compilerDir = joinPath root "compiler"
  let stdlibDir = joinPath root "stdlib"
  -- P0-13: entrySearchRoots gives BOTH the entry's own dir (resolves a bare
  -- sibling import next to the entry, e.g. `src/main.mdk` importing
  -- `src/helper.mdk`'s helper module) and the project root found by walking up from
  -- there (resolves a dotted cross-package import rooted at the project dir) —
  -- see the loader.mdk doc comment. A single `findProjectRoot` root here would
  -- swallow the sibling-import case whenever a `medaka.toml` sits above the
  -- entry's own directory.
  let inputRoots = entrySearchRoots (dirOf inputAbs) ++ options.boExtraRoots
  -- Stage the IR inside THIS invocation's private scratch dir (makeTempDir).  It
  -- must not be /tmp/medaka_build_<output basename>.ll, which is only
  -- basename-unique in a GLOBAL directory — concurrent builds writing the same
  -- output basename (very common: `-o <tmpdir>/out`) overwrite each other's IR.
  let llPath = joinPath tmpDir "program.ll"
  let emitArgsBase =
    [runtimeP, preludeP, inputAbs] ++ inputRoots ++ [compilerDir, stdlibDir]
  let emitter2 = envOr "MEDAKA_EMITTER" (defaultMedakaEmitter ())
  let useNative = emitter2 /= ""
  let emitProg0 = if useNative then emitter2 else paths.bpMedaka
  let emitArgs0 =
    if useNative then emitArgsBase else "run" :: emitter :: emitArgsBase
  -- CI FAST PATH (MEDAKA_PRELUDE_OBJ, issue #118) — the prelude half.  When a
  -- prebuilt prelude.o is on offer, tell the emitter to emit THIS PROGRAM ONLY
  -- (declaring what prelude.o defines): 88% of a small program's IR is prelude, and
  -- clang -O2 re-optimises all of it on every build.  See preludeObjOf below.
  let (emitProg1, emitArgs1) =
    if preludeObjOf () == "" then
      (emitProg0, emitArgs0)
    else
      withEmitHalf "program" emitProg0 emitArgs0
  let (emitProg2, emitArgs2) =
    if options.boStrictEmit then
      withStrictEmit emitProg1 emitArgs1
    else
      (emitProg1, emitArgs1)
  let (emitProg, emitArgs) =
    if useNative then
      withPreludeCompiler emitProg2 emitArgs2
    else
      (emitProg2, emitArgs2)
  -- `[perf] emit-ir`: the emitter subprocess alone.  The CLI's single `emit` row
  -- (medaka_cli.mdk) covers this WHOLE function and is deliberately kept as the
  -- total; these sub-rows decompose it (emit-ir + rt-obj + clang) so a slow build
  -- names its own culprit instead of reporting one opaque 1.4 s number.
  let perfOn = perfEnabled ()
  let tEmit0 = now ()
  let diagPath = joinPath tmpDir "diag.json"
  let emitRes = runEmitterFor frontGate options diagPath emitProg emitArgs
  let tEmit1 = now ()
  emitPhase perfOn "emit-ir" (tEmit1 - tEmit0) inputAbs
  match emitRes
    Err e => buildErr "error: could not run the emitter `\{emitProg}`: \{e}"
    Ok (code, irRaw, emitRaw) =>
      let emitErr = forwardStageLines emitRaw
      let envelope = askedEnvelope frontGate diagPath
      if code == emitDiagExitCode then
        refusedWith envelope (dropTrailingNewline emitErr)
      else if code /= 0 then
        buildErr "error: emitter failed compiling \{inputAbs}\n\{emitErr}"
      else
        -- The child is the build's only typecheck, so its warnings go out here,
        -- on stderr, before clang runs and before the `built <in> -> <out>` line
        -- — the order `check` uses and a build log reads in.  Not on the `--json`
        -- route, where the envelope already carries them; see `boQuietEmit`.
        forwardEmitterStderr options.boQuietEmit emitErr
        let ir = stripTrailingUnit irRaw
        if stringLength ir == 0 then
          buildErr
            "error: emitter produced empty IR for \{inputAbs}\n\{emitErr}"
        else if not (nativeIrMatchesAbi root ir) then
          buildErr nativeAbiError
        else if isNone (probeClang cc) then
          buildErr (clangMissingError cc)
        else match writeFile llPath (programModuleName ++ ir)
          Err e => buildErr (couldNotWrite "IR" e)
          Ok _ =>
            -- --keep-ir / MEDAKA_KEEP_IR: copy the IR to a predictable path next
            -- to the output binary AFTER clangLink returns (success or failure —
            -- a clang failure is exactly the case where seeing the IR matters
            -- most), not before.  This is deliberate, not incidental: two
            -- concurrent builds of DIFFERENT programs sharing one `-o` each run
            -- an independent last-write-wins race on outPath (pre-existing,
            -- inherent to sharing an output path) AND, if we copied the .ll
            -- first, a SEPARATE independent race on outPath++".ll" — the two
            -- races can pick different "winners", pairing build A's binary with
            -- build B's kept IR (silently misleading — measured empirically:
            -- ~1/3 of trials crossed when the .ll copy ran before clangLink).
            -- Writing the copy immediately after clangLink returns collapses the
            -- two races to nearly the same instant in each process's timeline,
            -- so whichever build's clang finishes last is also the one most
            -- likely to finish its .ll copy last. This narrows, but for a
            -- same-`-o` race cannot fully eliminate, the crossing window — see
            -- the concurrency note on effectiveKeepIr for why builds to
            -- DISTINCT `-o` paths (the normal, sane usage) have NO such race at
            -- all.
            -- Foreign libraries declared by the PROJECT's medaka.toml (not `root`,
            -- which is the medaka install root that supplies runtime.mdk/core.mdk):
            -- the project root is found by walking up from the entry, exactly as
            -- readDeps' callers in loader.mdk do.
            let ffiRoot = findProjectRootOrSelf (dirOf inputAbs)
            let res = match readForeignLibs ffiRoot
              Err why => buildErr "error: \{why}"
              Ok libs =>
                clangLink
                  LinkJob {
                    ljCc = cc,
                    ljRtC = rtC,
                    ljLlPath = llPath,
                    ljOut = outPath,
                    ljInput = inputAbs,
                    ljTmpDir = tmpDir,
                    ljProfile = options.boProfile,
                  }
                  ffiRoot
                  libs
                  options.boStamp
            let (keptIr, keepNotes) =
              if effectiveKeepIr options.boKeepIr then
                keepIrOutcome (outPath ++ ".ll") ir
              else
                (None, [])
            withEnvelopeOk envelope (withBuildNotes keptIr "" keepNotes res)

-- ---- wasm (WasmGC + wasm-tools) target ----
-- Structurally identical to runBuildNative: run the emitter (here the WasmGC
-- modules entry) via a fresh subprocess, capture its WAT on stdout, then assemble
-- with `wasm-tools parse` (the clang analogue) and `wasm-tools validate` (GC
-- validation, on by default) instead of clang.
--
-- EMITTER BINARY.  Like the LLVM path, the emitter must be a COMPILED binary, not
-- `medaka run <entry>`: the entry's `main = match args ()` needs the `args` runtime
-- extern, which exists in the native runtime but NOT in the native interpreter's
-- run mode — so `medaka run <emitter>` fails at resolve (`unbound identifier:
-- args`) for the LLVM entry too.  The LLVM path sidesteps this via the compiled
-- MEDAKA_EMITTER binary, which defaults to `<exeDir>/medaka_emitter` (a self-
-- locating default — `make medaka` always builds it alongside `medaka`, so the
-- LLVM path needs no env var in the common case).  The wasm peer has NO such
-- self-locating default (there is no fixed post-build location for the wasm
-- emitter binary), so MEDAKA_WASM_EMITTER MUST be set — build one with
-- `test/wasm/build_wasm_oracle.sh` (produces test/bin/wasm_emit_modules_main).
--
-- ⚠️ T-22 (2026-07-14): this used to fall back to `medaka run <entry>` when unset,
-- on the theory that the failure would be "surfaced clearly" — it was not. `medaka`
-- here is whatever `envOr "MEDAKA" "medaka"` resolves to (a bare PATH-relative name
-- by default, NOT this process's own exeDir), so the fallback typically shells a
-- `medaka` that plain isn't found on PATH — `runCommand` reports that as a bare
-- "No such file or directory", which names neither the missing env var nor the
-- fix. Three separate agents lost time to this. No in-repo caller ever relied on
-- the fallback actually working (every gate that drives --target wasm sets
-- MEDAKA_WASM_EMITTER itself), so it is now an explicit, actionable error instead
-- of a silent, broken code path — the same treatment probeWasmTools already gets
-- below for missing wasm-tools.
-- Args mirror the LLVM root set: the COMPILED binary takes positional
-- <runtime> <core> <entry> <inputDir> <compiler> <stdlib> (the wasm entry takes
-- any number of roots after the entry).
runBuildWasm : BuildPaths ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildWasm paths options frontGate =
  withBuildScratch (tmpDir => runBuildWasmIn paths tmpDir options frontGate)

-- The front-end gate runs in the wasm emitter child, so an unset or missing
-- `MEDAKA_WASM_EMITTER`, or a missing `wasm-tools`, is reported before any
-- diagnostic about the program: without the emitter there is no gate.
runBuildWasmIn : BuildPaths ->
  String ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildWasmIn paths tmpDir options frontGate =
  let root = paths.bpRoot
  let inputAbs = paths.bpInput
  let outPath = paths.bpOut
  let runtimeP = joinPath root "stdlib/runtime.mdk"
  let preludeP = joinPath root "stdlib/core.mdk"
  let compilerDir = joinPath root "compiler"
  let stdlibDir = joinPath root "stdlib"
  -- P0-13: see the comment on runBuildNative's inputRoots — same fix.
  let inputRoots = entrySearchRoots (dirOf inputAbs)
  -- Same scratch-path invariant as the native path: the WAT is staged in THIS
  -- invocation's private mktemp dir, not at a globally-shared
  -- /tmp/medaka_build_<output basename>.wat that a concurrent build can clobber.
  let watPath = joinPath tmpDir "program.wat"
  let diagPath = joinPath tmpDir "diag.json"
  let emitArgsBase =
    [runtimeP, preludeP, inputAbs] ++ inputRoots ++ [compilerDir, stdlibDir]
  let wasmEmitter = envOr "MEDAKA_WASM_EMITTER" ""
  -- Surface a missing/unset/mistyped MEDAKA_WASM_EMITTER as an actionable error
  -- here; without this, runCommand fails with a bare "No such file or directory"
  -- that names neither the variable nor the fix.
  let edgeOutErr = edgeOutPathError outPath
  if isSome edgeOutErr then
    buildErr (optionOr "" edgeOutErr)
  else if wasmEmitter == "" then
    buildErr
      "error: --target wasm needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"
  else if not (fileExists wasmEmitter) then
    buildErr
      "error: MEDAKA_WASM_EMITTER points to a missing binary: \{wasmEmitter}; build it with `sh test/wasm/build_wasm_oracle.sh`"
  else match probeWasmTools ()
    None =>
      buildErr
        "error: wasm-tools not found on PATH; install it with `cargo install wasm-tools`"
    Some _ =>
      match (runEmitterFor
        frontGate
        { options | boRealTarget = None }
        diagPath
        wasmEmitter
        emitArgsBase)
        Err e =>
          buildErr
            "error: could not run the wasm emitter `\{wasmEmitter}`: \{e}"
        Ok (code, watRaw, emitRaw) =>
          let emitErr = forwardStageLines emitRaw
          let envelope = askedEnvelope frontGate diagPath
          if code == emitDiagExitCode then
            refusedWith envelope (dropTrailingNewline emitErr)
          else if code /= 0 then
            buildErr
              "error: wasm emitter failed compiling \{inputAbs}\n\{emitErr}"
          else
            forwardEmitterStderr options.boQuietEmit emitErr
            let wat = stripTrailingUnit watRaw
            if stringLength wat == 0 then
              buildErr
                "error: wasm emitter produced empty WAT for \{inputAbs}\n\{emitErr}"
            else match writeFile watPath wat
              Err e => buildErr (couldNotWrite "WAT" e)
              Ok _ =>
                -- Same --keep-ir handling as the native path (.wat instead of
                -- .ll), including the AFTER-assemble ordering — see the comment
                -- on the native path's runBuildNativeIn for why.
                let res =
                  flatMap
                    (r => match writeEdgeLoader root outPath
                      Some e => buildErr e
                      None => Ok r)
                    (wasmAssemble watPath outPath inputAbs)
                let (keptIr, keepNotes) =
                  if effectiveKeepIr options.boKeepIr then
                    keepIrOutcome (outPath ++ ".wat") wat
                  else
                    (None, [])
                withEnvelopeOk envelope (withBuildNotes keptIr "" keepNotes res)

-- The emitter child writes the build's diagnostics to its own stderr.  On a
-- clean emit that stream carries the WARNINGS `medaka build` prints, so it must
-- reach the user's stderr rather than ride into `ppBuildReport`'s stdout line —
-- routed, never suppressed (docs/ops/CLI-CONFORMANCE.md).  A failing emit keeps
-- carrying its text in the report's `status` instead, where the CLI's own error
-- path prints it.
-- The CLI's error path adds its own newline, and the child's stream already
-- ends in one; without this every build diagnostic gained a trailing blank line.
dropTrailingNewline : String -> String
dropTrailingNewline s =
  let n = stringLength s
  if n > 0 && stringSlice (n - 1) n s == "\n" then
    stringSlice 0 (n - 1) s
  else
    s

forwardEmitterStderr : Bool -> String -> <IO> Unit
forwardEmitterStderr quiet err =
  if quiet || stringLength err == 0 then () else ePutStr err

-- Probe `wasm-tools` up front (the wasm analogue of the implicit clang
-- requirement).  `wasm-tools --version` exits 0 iff the tool is reachable.
probeWasmTools : Unit -> <IO> Option Unit
probeWasmTools _ = match runCommand "wasm-tools" ["--version"]
  -- fail-open-by-design: any non-clean version check reports "missing"
  -- (None), same as a spawn failure — the caller reports the tool absent.
  Ok (0, _, _) => Some ()
  _ => None

-- STEP 2 (wasm): assemble the WAT to a .wasm with `wasm-tools parse`, then GC-
-- validate it with `wasm-tools validate`.  Surfaces each tool's own stderr on
-- failure.  `--features=all` matches the gate scripts' validate (GC + tail-call).
-- Once validated, strip the debug `name` custom section with `wasm-tools strip
-- --all` — it is pure debug info (31-42% of emitted bytes, #2377) and this is
-- the one place a user-facing `.wasm` gets produced (`runBuildWasmIn`, the only
-- caller). Validating BEFORE stripping keeps validate's error messages meaningful
-- against the artifact as assembled; gate-consumed WAT/`wasm-tools print` output
-- never goes through this function, so names stay intact there.
wasmAssemble : String -> String -> String -> <IO> Result BuildReport BuildReport
wasmAssemble watPath outPath inputAbs =
  match runCommandOk "wasm-tools" ["parse", watPath, "-o", outPath]
    Err e => buildErr "error: assembling \{inputAbs} failed\n\{e}"
    Ok _ =>
      match runCommandOk "wasm-tools" ["validate", "--features=all", outPath]
        Err e => buildErr "error: validating \{outPath} failed\n\{e}"
        Ok _ =>
          match (runCommandOk "wasm-tools" [
            "strip", "--all", outPath, "-o", outPath
          ])
            Err e => buildErr "error: stripping \{outPath} failed\n\{e}"
            Ok _ => buildOk "built \{inputAbs} -> \{outPath}"

-- An edge build's `-o` is judged before anything is emitted: the loader files are
-- named from it, so a name that is not `.wasm`, or whose loaders would overwrite
-- the host module copy (`medaka_host.mjs`) or the other loader form (`<x>.bytes.mjs`),
-- must leave nothing behind.  `None` is also what every other profile gets.
edgeOutPathError : String -> <IO> Option String
edgeOutPathError outPath = do
  p <- !selectedProfile
  if isNone (edgeLoader p "") then None else edgeOutNameError p outPath

edgeOutNameError : TargetProfile -> String -> Option String
edgeOutNameError p outPath =
  let stem = chopExt (baseOf outPath)
  if not (endsWith ".wasm" outPath) then
    Some
      "error: --target \{profileName p} writes a loader beside the wasm and needs `-o` to end in `.wasm`, got `\{outPath}`"
  else if stem == "medaka_host" || endsWith ".bytes" stem then
    Some
      "error: --target \{profileName p} writes `\{stem}.mjs` and `\{stem}.bytes.mjs` beside the wasm, which would collide with the host module copy or the other loader form; choose a `-o` name other than `medaka_host` or one ending in `.bytes`, got `\{outPath}`"
  else
    None

-- An edge build also writes the loader beside the wasm (compiler/backend/
-- wasm_loader.mdk): `<base>.mjs`, `<base>.bytes.mjs`, and a copy of the host
-- module they import.  `None` is success, and also what every other profile gets.
writeEdgeLoader : String -> String -> <IO> Option String
writeEdgeLoader root outPath = do
  p <- !selectedProfile
  texts <- edgeTexts p (baseOf outPath)
  writeEdgeFiles root outPath p texts

edgeTexts : TargetProfile -> String -> Option (String, String)
edgeTexts p wasmFile = do
  sourceForm <- edgeLoader p wasmFile
  map (b => (sourceForm, b)) (edgeBytesLoader p wasmFile)

writeEdgeFiles : String ->
  String ->
  TargetProfile ->
  (String, String) ->
  <IO> Option String
writeEdgeFiles root outPath _p (sourceForm, bytesForm) =
  let hostSrc = joinPath root "playground/medaka_host.mjs"
  match readFile hostSrc
    Err e =>
      Some
        "error: cannot read the wasm host module at `\{hostSrc}`: \{hostText e}; set MEDAKA_ROOT to your medaka checkout"
    Ok host =>
      let base = chopExt outPath
      firstWriteError [
        (base ++ ".mjs", sourceForm),
        (base ++ ".bytes.mjs", bytesForm),
        (joinPath (dirOf outPath) "medaka_host.mjs", host),
      ]

-- The build error for an artifact that could not be written; [what] names it.
couldNotWrite : String -> String -> String
couldNotWrite what e = "error: could not write \{what}: \{hostText e}"

firstWriteError : List (String, String) -> <IO> Option String
firstWriteError [] = None
firstWriteError ((path, text) :: rest) = match writeFile path text
  Err e => Some (couldNotWrite path e)
  Ok _ => firstWriteError rest

-- EMIT STEP.  Two paths, selected by the MEDAKA_EMITTER env var:
--   * set   → invoke that NATIVE EMITTER BINARY directly (OCaml-free path — the
--             clang(seed) binary from test/bootstrap_from_seed.sh).  Args are the
--             emitter's positional inputs WITHOUT the "run <emitter>" prefix.
--   * unset → fall back to a fresh `medaka run <emitter> …` subprocess (the
--             original OCaml-interpreter path; nothing regresses).
-- Both receive identical <runtime> <prelude> <input> <inputDir> <compiler> <stdlib>
-- args and produce identical IR (the native emitter is the clang-compiled seed,
-- byte-fixpoint with the interpreter — selfcompile_build_fixpoint.sh C3a/C3b).

-- STEP 1: emit LLVM IR via a FRESH subprocess (Ref-state isolation).
-- Roots: inputDir (user modules shadow stdlib), compiler, stdlib — mirrors
-- the loader's root-ordered search and build_cmd.ml's emit_argv.

-- Optimization level is overridable via MEDAKA_CLANG_OPT (default -O2). The
-- oracle build (test/build_oracles.sh) sets a lower level: those are throwaway
-- test binaries where clang -O2 (~half the per-build wall time) buys little
-- runtime on the small gate fixtures they process.  A single reader so the
-- link path and the `--emit-rt-obj` precompile path can never drift on the opt
-- level (a mismatch would make the prebuilt object subtly incompatible).
clangOptFlag : Unit -> <IO> String
clangOptFlag () =
  let optFlagRaw = envOr "MEDAKA_CLANG_OPT" "-O2"
  if optFlagRaw == "" then "-O2" else optFlagRaw

-- Which clang flags a build's link takes.  `BuildNormal` is every build a user
-- asked for; `BuildProbe` is the throwaway binary `medaka test` compiles, runs
-- once and deletes, where -O2 plus ThinLTO is most of the wall time and buys
-- nothing the probe's assertions can observe.
public export data BuildProfile = BuildNormal | BuildProbe

-- (opt flag, whether ThinLTO detection runs) for a profile, given the values of
-- MEDAKA_CLANG_OPT (already defaulted) and MEDAKA_TEST_CLANG_OPT.  Pure so the
-- mapping is unit-testable.  A probe at -O0, whether MEDAKA_TEST_CLANG_OPT is
-- unset, empty or `-O0`, links with no LTO, the only pairing that is cheap: -O0
-- with LTO and -O1 without it each cost several times as much.  A no-LTO link
-- ignores MEDAKA_RT_OBJ, which is ThinLTO bitcode.  A probe at any other level
-- takes it with the normal LTO detection, so `-O2` gives the same link as
-- `BuildNormal`.
profileClang : BuildProfile -> String -> String -> (String, Bool)
profileClang BuildNormal normalOpt _ = (normalOpt, True)
profileClang BuildProbe _ probeOpt =
  if probeOpt == "" || probeOpt == "-O0" then
    ("-O0", False)
  else
    (probeOpt, True)

resolveProfile : BuildProfile -> <IO> (String, Bool)
resolveProfile profile =
  profileClang profile (clangOptFlag ()) (envOr "MEDAKA_TEST_CLANG_OPT" "")

-- One clang link: the IR, the C runtime, where the binary goes, and the scratch
-- dir the probes write into.  `ljInput` is the source entry, named in the
-- link's messages.
data LinkJob = LinkJob {
  ljCc : String,
  ljRtC : String,
  ljLlPath : String,
  ljOut : String,
  ljInput : String,
  ljTmpDir : String,
  ljProfile : BuildProfile,
}

-- STEP 2: clang the IR + C runtime + Boehm GC into a native binary.
--
-- FOREIGN LIBRARIES (medaka.toml `[foreign-libraries]`, loader.readForeignLibs).
-- Declared libraries are PROBED first, then threaded onto the link as
-- `-L<dir>`/`-l<name>` immediately after the object inputs (so they can resolve
-- the objects' undefined symbols) and before the GC libs.  With NO declared
-- libraries the flag list is `[]` and the probe is skipped outright, so the
-- clang argv is byte-identical to the pre-FFI one.
clangLink : LinkJob ->
  String ->
  List (String, String) ->
  Bool ->
  <IO> Result BuildReport BuildReport
clangLink job projRoot libs stampBuild =
  let libErr = foreignLibErr job.ljCc job.ljTmpDir projRoot libs
  if libErr /= "" then
    buildErr libErr
  else match provenanceObject stampBuild job.ljCc job.ljTmpDir projRoot
    Err e => buildErr e
    Ok provObj => clangLinkGo job (libLinkFlags libs) provObj

-- `-L<dir>`/`-l<name>` for each declared library, in declaration order.  A
-- library with no search directory contributes `-l<name>` alone.
libLinkFlags : List (String, String) -> List String
libLinkFlags [] = []
libLinkFlags ((name, dir) :: rest) =
  let here = if dir == "" then ["-l\{name}"] else ["-L\{dir}", "-l\{name}"]
  here ++ libLinkFlags rest

-- Pre-link existence probe for each declared foreign library; "" when all
-- resolve.  WHY A PROBE AND NOT STDERR-SCRAPING: `ld: library not found for
-- -lfoo` is one of several per-platform, per-linker spellings, and by the time
-- it appears it is mixed into whatever else the real link reported — matching
-- on it is a guess about someone else's wording.  WHY NOT AN fileExists SWEEP
-- of a guessed `lib<name>.{so,dylib,a}` under a guessed set of directories: the
-- linker's own search order (sysroot, -L, default dirs, per-distro multiarch
-- paths) is not reconstructible from Medaka, so such a check would report
-- "missing" for libraries that link fine.  Asking the ACTUAL linker to link an
-- empty `main` against exactly this one library answers the exact question the
-- real link will ask, deterministically, with no wording dependency — and the
-- diagnostic below is then ours, not clang's.
--
-- Cost: one trivial clang invocation per DECLARED library.  A project with no
-- `[foreign-libraries]` section pays nothing (the [] clause returns before the
-- probe source is even written).
foreignLibErr : String ->
  String ->
  String ->
  List (String, String) ->
  <IO> String
foreignLibErr _ _ _ [] = ""
foreignLibErr cc tmpDir projRoot libs =
  let probeC = joinPath tmpDir "ffi_lib_probe.c"
  match writeFile probeC "int main(void) { return 0; }\n"
    Err e => couldNotWrite "the foreign-library probe source" e
    Ok _ => foreignLibErrGo cc tmpDir projRoot probeC libs

foreignLibErrGo : String ->
  String ->
  String ->
  String ->
  List (String, String) ->
  <IO> String
foreignLibErrGo cc tmpDir projRoot probeC xs0 = go xs0
  where
    go [] = ""
    go ((name, dir) :: rest) =
      let probeOut = joinPath tmpDir "ffi_lib_probe.out"
      match (runCommand
        cc
        ([probeC, "-o", probeOut] ++ libLinkFlags [(name, dir)]))
        Err e =>
          "error: could not run \{cc} to check the foreign library `\{name}`: \{e}"
        -- bucket-adjacent, not fail-open and not converted: a probe failure here
        -- deliberately replaces the probe's own stderr with missingLibMsg, a
        -- purpose-built diagnostic naming the library/manifest key/searched
        -- dirs — intentional UX, not lost information.
        Ok (0, _, _) => go rest
        Ok (_, _, _) => missingLibMsg projRoot name dir

-- The missing-library diagnostic: names the library, the manifest KEY that
-- declared it, the file that key lives in, where we looked, and the edit that
-- fixes it — instead of clang's bare `ld: library not found for -lfoo`.
missingLibMsg : String -> String -> String -> String
missingLibMsg projRoot name dir =
  let searched =
    if dir == "" then
      "the linker's default search path"
    else
      "\{dir} or on the linker's default search path"
  stringConcat [
    "error [B-FFI-LIB-NOT-FOUND]: foreign library `", name, "` not found in ",
    searched, "; point the key `", name, "` under [foreign-libraries] in ",
    projRoot, "/medaka.toml", " at the directory holding it, such as `", name,
    " = \"vendor/lib\"`"
  ]

-- ---- build provenance (`medaka build --stamp-build`, issue #2960) ---------
-- runtime/medaka_rt.c defines mdk_build_{fingerprint,commit,date}_str WEAK and
-- empty, so every binary that links no provenance object reads "" from the
-- `buildFingerprint`/`buildCommit`/`buildDate` externs.  `--stamp-build` links
-- one, the same way test/build_native_medaka.sh stamps ./medaka itself: the
-- three strings live in their OWN translation unit rather than inside
-- medaka_rt.c, because they change on every build while medaka_rt.c does not —
-- folding them in would defeat the fingerprint-keyed runtime object cache
-- (cachedRtObj) for every build on the machine.  The object is compiled
-- without -flto, so it stays a native object outside the ThinLTO unit
-- (detectLto): the stamps are per-build, and inside the unit they would change
-- the runtime module on every build.
--
-- Opt-in, and silent by default: the four consumers that must keep reading ""
-- — bootstrap_from_seed.sh, selfcompile_fixpoint.sh, stage A of
-- build_native_medaka.sh, and the `--emit-rt-obj` precompile path — pass no
-- flag, link no object, and see an argv byte-identical to the pre-flag one.
--
-- Returns the object to link, or "" when stamping is off.  `Err` only when
-- stamping was ASKED FOR and could not be done: a silently unstamped binary is
-- the one wrong answer for a flag whose whole job is to make a deployed binary
-- say where it came from.
provenanceObject : Bool ->
  String ->
  String ->
  String ->
  <IO> Result String String
provenanceObject False _ _ _ = Ok ""
provenanceObject True cc tmpDir projRoot =
  let provC = joinPath tmpDir "provenance.c"
  let provO = joinPath tmpDir "provenance.o"
  match writeFile provC (provenanceSource projRoot)
    Err e => Err (couldNotWrite "the build-provenance source" e)
    Ok _ =>
      -- Compiled with clangLink's own opt level and section flags, so the
      -- object cannot be built under flags the link does not expect — the same
      -- discipline emitRtObj and emitPreludeObj follow.
      let ccArgs =
        [clangOptFlag (), "-c"] ++ gcSectionsCflags ++ [provC, "-o", provO]
      match runCommandOk cc ccArgs
        Err e => Err "error: compiling the build-provenance stamp failed\n\{e}"
        Ok _ => Ok provO

-- The three stamped strings as the C translation unit that overrides the weak
-- definitions.  `fingerprint` is THIS compiler's own stamp, passed straight
-- through: `buildFingerprint`'s contract is "compiler-source fingerprint this
-- binary was built from", and for a `medaka build` output that is exactly the
-- fingerprint of the medaka that built it — which is what pairs the binary with
-- a `medaka --version` during triage.  `commit` and `date` describe the USER's
-- project and the build, the two fields that answer "which revision of my
-- program is this".
provenanceSource : String -> <IO> String
provenanceSource projRoot =
  let fingerprint = stampSafe (buildFingerprint ())
  let commit = stampSafe (stampCommit projRoot)
  let date = stampSafe (stampDate ())
  stringConcat [
    "const char mdk_build_fingerprint_str[] = \"", fingerprint, "\";\n",
    "const char mdk_build_commit_str[] = \"", commit, "\";\n",
    "const char mdk_build_date_str[] = \"", date, "\";\n"
  ]

-- A stamp value is a hex digest, a short commit hash, or a YYYY-MM-DD date, so
-- none of them can carry a quote, a backslash or a newline.  One that somehow
-- does is dropped rather than escaped: an empty stamp is a documented outcome
-- of every one of these fields, whereas a C source this function had to escape
-- correctly is a second parser nobody asked for.
stampSafe : String -> String
stampSafe s =
  if contains "\"" s || contains "\\" s || contains "\n" s then "" else s

-- `git rev-parse --short HEAD` in the project's own tree, carrying the `-dirty`
-- suffix ./medaka's own stamp carries: a modified tree otherwise reports a
-- clean commit, which is backwards for a field whose only purpose is triaging a
-- deployed binary.  "" when git is missing or the directory is no repository —
-- `buildCommit`'s contract already reads "" for a `.git`-less tree.
stampCommit : String -> <IO> String
stampCommit projRoot =
  match runCommand "git" ["-C", projRoot, "rev-parse", "--short", "HEAD"]
    Ok (0, out, _) =>
      let short = trimAscii out
      if short == "" then "" else short ++ stampDirtySuffix projRoot
    -- fail-open-by-design: no git, no repository, or a detached/empty HEAD all
    -- mean the same thing here — this build has no commit to name.
    _ => ""

-- Only a SUCCESSFUL, empty `git status --porcelain` earns a clean commit,
-- matching test/build_native_medaka.sh's `[ -n "$(... 2>/dev/null)" ]` test
-- byte for byte so that `-dirty` means one thing across the whole tree.
stampDirtySuffix : String -> <IO> String
stampDirtySuffix projRoot =
  match runCommand "git" ["-C", projRoot, "status", "--porcelain"]
    Ok (0, out, _) => if trimAscii out == "" then "" else "-dirty"
    _ => ""

-- UTC build date: the same command and format build_native_medaka.sh stamps,
-- and identical on GNU and BSD `date`.
stampDate : Unit -> <IO> String
stampDate _ = match runCommand "date" ["-u", "+%Y-%m-%d"]
  Ok (0, out, _) => trimAscii out
  _ => ""

-- ---- the automatic C-runtime object cache ------------------------------
-- MEASURED attribution of hello-world's ~1.5 s `medaka build` (this tree, this
-- box; the `[perf]` sub-rows below report it live):
--   typecheck            0.16 s
--   emit-ir (subprocess) 0.12 s
--   clang, of which:     1.33 s
--       runtime/medaka_rt.c -> object   0.76 s   <-- THIS, 50% of the whole build
--       program+prelude IR  -> object   0.51 s
--       link                            0.04 s
-- medaka_rt.c is a FIXED file: byte-for-byte the same object on every build of
-- every program on the machine.  Recompiling it per build is pure waste, and
-- because the cached object is compiled with exactly the flags the inline
-- compile gets (ThinLTO bitcode when detectLto is on, a native object when it
-- is off), substituting it changes nothing about the linked binary — proven
-- byte-identical by test/diff_compiler_rt_obj.sh.  Under ThinLTO the runtime's
-- code generation happens at link time, for only what the program reaches, so
-- the object saves the front end and the optimizer, not the whole compile.
--
-- ⚠️ WHY ONLY THE RUNTIME, AND NOT THE PRELUDE.  The sibling MEDAKA_PRELUDE_OBJ
-- fast path is deliberately NOT auto-enabled here.  Splitting the prelude into
-- its own object costs cross-module inlining, and that cost is real and large —
-- measured over test/bench_fixtures/* with prelude.o linked instead of inlined:
--   dispatch  23,568 -> 28,424 bytes (+20.6%), runtime 0.20 -> 0.34 s (+70%)
--   fib       runtime 0.33 -> 0.50 s (+52%)
--   intsum    runtime 0.03 -> 0.12 s (+300%)
-- which reproduces (and understates) issue #133's relayed +20% binary / +8.4%
-- runtime claim.  The prelude object stays opt-in, for build-throughput-bound
-- CI gates that do not care about the binaries they produce.
--
-- ⚠️ CACHE KEY.  NOT the compiler-source fingerprint (`liveSourceFingerprint`,
-- medaka_cli.mdk) — that hashes `compiler/*.mdk` ONLY, and the object here does
-- not depend on a single one of those files while it DOES depend on things that
-- fingerprint cannot see: medaka_rt.c's own contents, the clang binary and its
-- version, MEDAKA_CLANG_OPT, detectGC's discovered cflags, and whether the
-- object is ThinLTO bitcode (detectLto).  Keying on the
-- compiler fingerprint would be silently wrong the moment medaka_rt.c changed
-- without a compiler-source edit alongside it.  What we hash, exactly and only:
-- the cc name, `cc --version`, the full compile flag list (opt level + -pthread
-- + gcSectionsCflags + detectGC's cflags + -flto=thin when on), and the
-- contents of medaka_rt.c and medaka_abi.h.
--
-- ⚠️ KNOWN GAPS in that key — it is NOT a complete function of everything the
-- object depends on.  Inputs
-- that can change the emitted object WITHOUT changing the key:
--   * the include search path from the environment (CPATH, C_INCLUDE_PATH) — a
--     different gc.h found for the same cc/flags;
--   * an IN-PLACE upgrade of a system header or of libgc that leaves the cc
--     version string untouched (the .c source and flags are unchanged, so the
--     key is too — system headers are not hashed);
--   * on macOS, SDKROOT / MACOSX_DEPLOYMENT_TARGET, which retarget the compile
--     without appearing in the flag list we hash.
-- Each is low-probability on a developer box and none is silent-wrongness in the
-- usual sense (a stale object still links and runs; it is stale, not wrong-for-
-- this-program).  Widening the key to cover them is real design work — hashing a
-- preprocessed translation unit, or the resolved header set — and is tracked as
-- a follow-up rather than bolted on here.  The escape hatch in the meantime is
-- MEDAKA_NO_OBJ_CACHE=1, or deleting the cache directory.
--
-- ⚠️ CONCURRENCY [G-BUILD-RACE].  The cache is written the same way the rest of
-- this driver writes shared paths: compile into an `mktemp`-allocated file
-- INSIDE the cache directory (so the rename is same-filesystem and therefore
-- atomic), then `mv` it into place.  A racing build either sees the old absence
-- and does the same work, or sees the finished object — never a partial one.
--
-- ⚠️ FAIL-OPEN, ALWAYS.  Every failure path here ends in either "" (the caller
-- compiles medaka_rt.c inline exactly as before) or a fresh compile over the bad
-- entry.  No cache problem — unset HOME, unwritable cache dir, missing
-- sha256sum, a failed mv, a truncated object (rtObjUsable) — may ever fail a
-- build that would otherwise succeed.
--
-- Escape hatches: MEDAKA_NO_OBJ_CACHE (any non-empty value) disables it;
-- MEDAKA_CACHE_DIR relocates it; an explicit MEDAKA_RT_OBJ still wins outright,
-- so every existing CI caller (test/build_oracles.sh, the engines gates) is
-- byte-for-byte unaffected.

-- Where the object cache lives.  "" = no cache (disabled, or no home to put it
-- in).  Per-USER and shared across projects on purpose: the object is a pure
-- function of medaka_rt.c, medaka_abi.h and the clang flags, identical for every project on
-- the machine, so a per-project `.medaka/` would store N identical copies and
-- litter user repositories with build droppings for no benefit.
export
objCacheDir : Unit -> <IO> String
objCacheDir _ =
  if envOr "MEDAKA_NO_OBJ_CACHE" "" /= "" then
    ""
  else
    optionOr
      ""
      (cacheRootOf
        (getEnv "MEDAKA_CACHE_DIR")
        (getEnv "XDG_CACHE_HOME")
        (getEnv "HOME"))

-- A missing SHA implementation or unreadable input disables object-cache reuse.
rtObjCacheKey : String ->
  String ->
  String ->
  List String ->
  String ->
  <IO> String
rtObjCacheKey cc rtC optFlag rtCflags tmpDir =
  let flagsPath = joinPath tmpDir "rtobj_flags"
  let flagsText =
    joinWith " " ([optFlag, "-pthread"] ++ gcSectionsCflags ++ rtCflags) ++ "\n"
  match writeFile flagsPath flagsText
    Err _ => ""
    Ok _ =>
      let header = joinPath (dirOf rtC) "medaka_abi.h"
      let runtimeHeader = joinPath (dirOf rtC) "medaka_runtime.h"
      let inputPath = joinPath tmpDir "rtobj_inputs"
      let script = stringConcat [
        "{ printf '%s\\n' \"$1\"; \"$1\" --version 2>/dev/null; ",
        "cat \"$2\" \"$3\" \"$4\" \"$5\"; } > \"$6\" || exit 1; ",
        "if command -v sha256sum >/dev/null 2>&1; then sha256sum \"$6\"; ",
        "elif command -v shasum >/dev/null 2>&1; then shasum -a 256 \"$6\"; ",
        "else exit 1; fi",
      ]
      let hashResult = runCommand "sh" [
        "-c",
        script,
        "sh",
        cc,
        flagsPath,
        rtC,
        header,
        runtimeHeader,
        inputPath,
      ]
      match hashResult
        -- fail-open-by-design: "" on any failure, per cachedRtObj's contract
        -- above (caller skips the cache entirely on a miss).
        Ok (0, out, _) => match words out
          key :: _ => key
          [] => ""
        _ => ""

-- Resolve the cached runtime object, populating the cache on a miss.  Returns
-- the object path, or "" meaning "no cached object — compile the .c inline".
cachedRtObj : String -> String -> String -> List String -> String -> <IO> String
cachedRtObj cc rtC optFlag rtCflags tmpDir =
  let dir = objCacheDir ()
  if dir == "" then
    ""
  else
    let key = rtObjCacheKey cc rtC optFlag rtCflags tmpDir
    if key == "" then
      ""
    else
      let objPath = joinPath dir "rt-\{key}.o"
      let hit = if fileExists objPath then rtObjUsable cc objPath else False
      if hit then
        -- Refresh the entry's mtime on every hit (best-effort; a failed touch
        -- costs nothing) so `sweepStaleObjCacheEntries` below ages out only
        -- entries that are genuinely unused, never one this box still hits on
        -- every build.
        bestEffort
          "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"
          (runCommand "touch" [objPath])
        objPath
      else
        populateRtObj cc rtC optFlag rtCflags dir objPath

-- Sanity-check a cache HIT before trusting it (#2233 item 2).  The population
-- path is already write-then-rename, so a truncated object needs a crash or
-- power loss mid-writeback — but if that happens the object still EXISTS at the
-- expected path, and the next build fails with `undefined reference to 'main'`,
-- an error pointing nowhere near the cache and with no self-repair.
-- medaka_rt.c owns `int main` (see its bottom), so an object that does not
-- define it is not a usable runtime object whatever its size — which makes the
-- symbol a sharper check than a size floor a truncated object could still pass.
--
-- ⚠️ FAIL-OPEN IN BOTH DIRECTIONS, and the two directions differ deliberately:
--   * no `nm` on the box            -> ACCEPT.  Rejecting would silently disable
--     the cache everywhere nm is absent — a far bigger regression than the narrow
--     corruption case this guards.
--   * `nm` runs but cannot read the object, or reads it and finds no `main`
--                                   -> REJECT.  The caller then repopulates over
--     it (mktemp + `mv -f`), so a corrupted entry SELF-REPAIRS rather than
--     needing a manual clear.
-- Matches both `T main` (ELF) and `T _main` (Mach-O's leading underscore), per
-- [B-DUAL-PLATFORM].  Under detectLto the entry is ThinLTO bitcode, which GNU
-- nm reads only with the LLVM gold plugin installed, so the compiler's own
-- llvm-nm is preferred when `cc -print-prog-name` names one that exists.
rtObjUsable : String -> String -> <IO> Bool
rtObjUsable cc objPath =
  let script = stringConcat [
    "n=$(\"$1\" -print-prog-name=llvm-nm 2>/dev/null)\n",
    "case \"$n\" in /*) [ -x \"$n\" ] || n=nm ;; *) n=nm ;; esac\n",
    "command -v \"$n\" >/dev/null 2>&1 || exit 0\n",
    "syms=$(\"$n\" \"$2\" 2>/dev/null) || exit 1\n",
    "printf '%s\\n' \"$syms\" | grep -qE ' T _?main$'\n",
  ]
  match runCommand "sh" ["-c", script, "sh", cc, objPath]
    -- fail-open-by-design: FAIL-OPEN IN BOTH DIRECTIONS, per the comment
    -- above (no `nm` -> accept; `nm` finds no `main` -> reject+self-repair).
    Ok (0, _, _) => True
    _ => False

-- Cache MISS: compile medaka_rt.c with EXACTLY the flags clangLinkGo would have
-- applied to it inline (and exactly the flags emitRtObj uses — the same one
-- reader for the opt level and the same detectGC cflags, so the three can never
-- drift), into an mktemp file inside the cache dir, then atomically rename.
populateRtObj : String ->
  String ->
  String ->
  List String ->
  String ->
  String ->
  <IO> String
populateRtObj cc rtC optFlag rtCflags dir objPath =
  match runCommand "mkdir" ["-p", dir]
    -- fail-open-by-design (all 4 arms below): "" on any failure, per
    -- cachedRtObj's contract above (caller skips the cache entirely and
    -- compiles medaka_rt.c inline instead).

    -- fail-open-by-design: mkdir failure -> "".
    Ok (0, _, _) => match runCommand "mktemp" [joinPath dir "rtobj_XXXXXX"]
      -- fail-open-by-design: mktemp failure -> "".
      Ok (0, tOut, _) =>
        let tmpObj = trimAscii tOut
        if tmpObj == "" then
          ""
        else
          let ccArgs =
            [optFlag, "-pthread"]
              ++ gcSectionsCflags
              ++ rtCflags
              ++ ["-c", rtC, "-o", tmpObj]
          match runCommand cc ccArgs
            -- fail-open-by-design: compile failure -> "".
            Ok (0, _, _) => match runCommand "mv" ["-f", tmpObj, objPath]
              -- fail-open-by-design: mv failure -> "".
              Ok (0, _, _) =>
                -- Opportunistic eviction on write (#2233 item 1) — same shape
                -- as the shell build cache's cache_put -> cache_evict, and
                -- best-effort like sweepStaleTempDirs: a population that just
                -- succeeded must never be failed by a sweep of OTHER entries.
                sweepStaleObjCacheEntries dir
                objPath
              _ =>
                bestEffort
                  "removing the half-built temp object after a failed mv; a leftover tmp file is harmless"
                  (removeFile tmpObj)
                ""
            _ =>
              bestEffort
                "removing the half-built temp object after a failed compile; a leftover tmp file is harmless"
                (removeFile tmpObj)
              ""
      _ => ""
    _ => ""

-- ---- object-cache eviction (#2233 item 1) ----
-- The cache never removed anything: every past revision of medaka_rt.c (or
-- of any compiler/-driven build config) leaves its keyed `rt-*.o` behind
-- forever, one dead file per historical revision on a long-lived box.
--
-- Age, not a count cap, is the eviction signal, because objCacheDir is not
-- guaranteed to hold only one entry class of one fixed size: today it holds
-- `rt-*.o` (~127 KB each), and a directory-scoped cache like this one is
-- expected to gain further entry classes over time (larger, more numerous
-- ones included). A count cap sized for "one object per machine" is the
-- wrong shape the moment a second class with different size/cardinality
-- shares the directory.
--
-- The sweep is nonetheless restricted to `rt-*.o`, this cache's own entry
-- names, because MEDAKA_CACHE_DIR is a user-supplied path: a user may point
-- it at a directory that holds things medaka did not create, and deleting
-- those would be silent data loss no build has any business causing. A
-- future entry class adds its own pattern here; that is a deliberately
-- larger obligation than a shape-agnostic sweep, and the smaller one is not
-- available to a cache that does not own its directory.
-- `cachedRtObj` refreshes an entry's mtime on every HIT, so this can never
-- sweep a file this box is still actually using.
--
-- Same concurrency reasoning as sweepStaleTempDirs (age is the guard: a
-- write in progress has a fresh mtime and is never swept), and the same
-- BEST-EFFORT contract as everything else in this file — `find` absent, an
-- unwritable directory, a file another process just removed: every failure
-- is swallowed, because a sweep must never fail a build that would otherwise
-- succeed.
sweepStaleObjCacheEntries : String -> <IO> Unit
sweepStaleObjCacheEntries dir =
  let findArgs = [
    dir, "-maxdepth", "1", "-type", "f", "-name", "rt-*.o", "-mtime", "+30",
    "-delete"
  ]
  match runCommand "find" findArgs
    Ok _ => ()
    Err _ => ()

-- The `[perf] rt-obj` row's ops field: which of the three runtime-object paths
-- this build actually took, so the row is self-explaining in a log.
rtObjNote : String -> String -> String
rtObjNote rtObjEnv rtCached =
  if rtObjEnv /= "" && rtCached == rtObjEnv then
    "MEDAKA_RT_OBJ (explicit)"
  else if rtCached == "" then
    "inline (no cache)"
  else
    "cache \{rtCached}"

-- Timing wrapper: opens the clang-half stopwatch (and reads MEDAKA_PERF once)
-- before `detectGC` runs, so the gc probe is inside the measured window rather
-- than falling into an unattributed gap between the CLI's rows.  Split out only
-- so the body below keeps its `= match detectGC …` head shape.
clangLinkGo : LinkJob ->
  List String ->
  String ->
  <IO> Result BuildReport BuildReport
clangLinkGo job libFlags provObj =
  clangLinkTimed job libFlags provObj (perfEnabled ()) (now ())

clangLinkTimed : LinkJob ->
  List String ->
  String ->
  Bool ->
  Float ->
  <IO> Result BuildReport BuildReport
clangLinkTimed job libFlags provObj perfOn tLink0 =
  let cc = job.ljCc
  let rtC = job.ljRtC
  let llPath = job.ljLlPath
  let outPath = job.ljOut
  let inputAbs = job.ljInput
  let tmpDir = job.ljTmpDir
  match detectGC cc tmpDir
    None => buildErr (libgcMissingError ())
    Some (gcCflags, gcLibs) =>
      -- `[perf] gc-probe` gets its OWN row rather than being folded into `rt-obj`:
      -- detectGC shells out (pkg-config, then possibly brew, then a real clang
      -- compile of a probe .c), so on a box where pkg-config misses it is not a
      -- rounding error, and charging that to the object cache would misattribute
      -- it to exactly the thing this slice is trying to measure.
      let tGcProbe = now ()
      emitPhase perfOn "gc-probe" (tGcProbe - tLink0) cc
      let (optFlag, ltoAllowed) = resolveProfile job.ljProfile
      let lto = if ltoAllowed then detectLto cc else None
      -- CI FAST PATH (MEDAKA_RT_OBJ).  Every `medaka build` otherwise recompiles the
      -- identical runtime/medaka_rt.c from scratch (~0.6s of clang each).  A gate
      -- that does hundreds of builds can precompile the runtime ONCE (via
      -- `medaka build --emit-rt-obj <path>`, which compiles medaka_rt.c with EXACTLY
      -- these same flags — see emitRtObj) and point MEDAKA_RT_OBJ at the object; we
      -- then link that object instead of recompiling the .c.  The precompile path
      -- reuses clangOptFlag + detectGC, so the object's flags can't drift from the
      -- link's.  Purely additive: unset (or a missing file) → the exact original
      -- behavior, byte-for-byte, so an ordinary user build is unaffected.  The
      -- inline-vs-prebuilt binaries are proven byte-identical by
      -- test/diff_compiler_rt_obj.sh.
      --
      -- This is not the only way to get the prebuilt object:
      -- an explicit MEDAKA_RT_OBJ WINS outright (so every CI caller
      -- keeps its exact behavior), but when it is unset we consult the
      -- automatic, self-managed, fingerprint-keyed object cache above — which is
      -- what makes the ~0.76 s saving the DEFAULT for ordinary users instead of a
      -- CI-only trick.  `cachedRtObj` fails open to "" (⇒ rtC, the inline compile).
      -- `--emit-rt-obj` writes ThinLTO bitcode wherever LTO is detected, which a
      -- link with LTO switched off by its profile cannot read; that link takes
      -- the cache instead of the explicit object.
      let rtObjEnv = if ltoAllowed then envOr "MEDAKA_RT_OBJ" "" else ""
      let rtCached =
        if rtObjEnv /= "" && fileExists rtObjEnv then
          rtObjEnv
        else
          cachedRtObj cc rtC optFlag (gcCflags ++ ltoCflags lto) tmpDir
      let rtInput = if rtCached == "" then rtC else rtCached
      let tRtObj = now ()
      emitPhase
        perfOn
        "rt-obj"
        (tRtObj - tGcProbe)
        (rtObjNote rtObjEnv rtCached)
      -- CI FAST PATH (MEDAKA_PRELUDE_OBJ, issue #118) — the LINK half.  Exactly the
      -- MEDAKA_RT_OBJ trick one level up: the prelude is 88% of a small program's IR,
      -- and clang -O2 re-optimises all of it on every build.  Precompile it ONCE
      -- (`medaka build --emit-prelude-obj <path>`, emitPreludeObj — same clangOptFlag,
      -- same detectGC cflags, so the object's flags cannot drift from the link's) and
      -- link the object instead.  The emitter was told to emit the PROGRAM half above,
      -- so the two are complementary halves of one module: prelude.o defines
      -- `@mdk_core__*`/`@mdk_impl_*`, the program half defines its own code, the
      -- per-program `@mdk_disp_*` dispatchers, and `@mdk_program_main`.
      --
      -- Purely additive: unset (or a missing file) → the exact original behavior,
      -- byte-for-byte, so an ordinary user build is unaffected.  It is opt-in on
      -- purpose and NOT the default for `--release`: separate objects cannot inline
      -- prelude functions into user code without LTO.  Proven output-identical
      -- inline-vs-prebuilt by test/diff_compiler_prelude_obj.sh.
      let preludeObj = preludeObjOf ()
      let runtimeInputs = do
        process <- archiveRuntimeUnit cc rtC optFlag gcCflags tmpDir "process"
        stdio <- archiveRuntimeUnit cc rtC optFlag gcCflags tmpDir "stdio"
        vm <- linkVmRuntime
          cc
          (dirOf rtC)
          ([optFlag, "-pthread"] ++ gcSectionsCflags ++ gcCflags)
          (objCacheDir ())
          tmpDir
        Ok (process :: stdio :: vm)
      let objInputs runtimes =
        if preludeObj == "" then
          [llPath, rtInput] ++ runtimes
        else
          [llPath, preludeObj, rtInput] ++ runtimes
      -- `--stamp-build`'s provenance object, LAST so it overrides the weak,
      -- empty definitions medaka_rt.c contributes; "" (the default) leaves the
      -- input list byte-identical to the unstamped one.
      let linkInputs process =
        if provObj == "" then
          objInputs process
        else
          objInputs process ++ [provObj]
      -- The runtime (runtime/medaka_rt.c) runs the compiled program on a 256 MB
      -- worker thread via GC_pthread_create, so it self-provisions its stack: no
      -- Mach-O-only `-Wl,-stack_size` link flag is needed on either platform.
      -- `-pthread` (thread runtime) and `-lm` (math externs) go on every link.
      let sectionsLink = gcSectionsLinkFlag ()
      let argsWith =
        process libs =>
          [optFlag, "-pthread"]
            ++ ltoLinkFlags lto
            ++ gcSectionsCflags
            ++ gcCflags
            ++ linkInputs process
            ++ libFlags
            ++ libs
            ++ [sectionsLink, "-lm", "-o", outPath]
      -- Bound to a `let` (not matched directly) purely so the stopwatch can be read
      -- ONCE, after the clang child exits, without duplicating the row across three
      -- result arms.  Medaka is strict, so this runs clang exactly where the
      -- `match` would.
      let ccRes = do
        process <- runtimeInputs
        linkWithGcFallback cc (argsWith process) gcLibs
      let tClang = now ()
      emitPhase perfOn "clang" (tClang - tRtObj) inputAbs
      match ccRes
        Err e => buildErr "error: linking \{inputAbs} failed\n\{e}"
        Ok _ => buildOk "built \{inputAbs} -> \{outPath}"

-- Only a strong process API reference extracts a process archive member, and
-- likewise a stdio API reference for the stdio member. The runtime's
-- weak startup hook then initializes it before Medaka code; unrelated programs
-- retain neither the worker nor its queue. Keep the member native so the system
-- archiver needs no LLVM bitcode plugin, including on installed toolchains.
archiveRuntimeUnit : String ->
  String ->
  String ->
  List String ->
  String ->
  String ->
  <IO> Result String String
archiveRuntimeUnit cc rtC optFlag gcCflags tmpDir unit =
  let unitC = joinPath (dirOf rtC) "medaka_\{unit}.c"
  let unitObj = joinPath tmpDir "\{unit}.o"
  let unitLib = joinPath tmpDir "\{unit}.a"
  let args =
    [optFlag, "-pthread"]
      ++ gcSectionsCflags
      ++ gcCflags
      ++ ["-c", unitC, "-o", unitObj]
  do
    _ <- runCommandOk cc args
    match runCommandOk "ar" ["rcs", unitLib, unitObj]
      Ok _ => Ok unitLib
      Err _ => Ok unitObj

-- A link against libgc.a that fails is retried once against the shared library,
-- so an archive this toolchain cannot link (non-PIC, or another compiler's LTO
-- objects) costs a second link instead of the build.  A failed retry reports its
-- own error, the one a build that never saw the archive would have given.
linkWithGcFallback : String ->
  (List String -> List String) ->
  List String ->
  <IO> Result String (String, String)
linkWithGcFallback cc argsWith gcLibs = match runCommandOk cc (argsWith gcLibs)
  Ok out => Ok out
  Err e =>
    let shared = gcSharedLibs gcLibs
    if shared == gcLibs then Err e else runCommandOk cc (argsWith shared)

-- ---- the prelude object (issue #118) ---------------------------------------
-- MEDAKA_PRELUDE_OBJ, honoured only when it names a file that exists (same
-- discipline as MEDAKA_RT_OBJ: a stale/deleted path degrades to the ordinary
-- build, it does not fail it).  ONE reader, consulted by both the emit step (which
-- must then emit the program half) and the link step (which must then link the
-- object) — so the two can never disagree about whether the fast path is on, which
-- would be a half-linked binary.
preludeObjOf : Unit -> <IO> String
preludeObjOf _ =
  let p = envOr "MEDAKA_PRELUDE_OBJ" ""
  if p /= "" && fileExists p then p else ""

-- Run a command with MEDAKA_EMIT_HALF set, via `env` — Medaka has no setEnv extern
-- and runCommand takes no environment, and `env` is POSIX on both platforms.  argv[0]
-- stays the emitter's own absolute path, so its argv[0]-relative asset lookup is
-- unaffected.
withEmitHalf : String -> String -> List String -> (String, List String)
withEmitHalf half prog args =
  ("env", ["MEDAKA_EMIT_HALF=\{half}", prog] ++ args)

-- Same `env` idiom, for the emit subprocess's #2089 gate (see runBuildNativeRoots's
-- `boStrictEmit`).  Composes with withEmitHalf — nesting two `env` calls is a plain
-- POSIX exec chain, and keeping them separate keeps each wrapper single-purpose.
withStrictEmit : String -> List String -> (String, List String)
withStrictEmit prog args = ("env", ["MEDAKA_STRICT=1", prog] ++ args)

-- The same idiom for the native emitter's compiler identity
-- (`preludeCompilerEnv`): the child takes the prelude's shipped trees only under
-- it.  A binary with no identity of its own hands none over.
withPreludeCompiler : String -> List String -> (String, List String)
withPreludeCompiler prog args = match buildFingerprint ()
  "" => (prog, args)
  id => ("env", ["\{preludeCompilerEnv}=\{id}", prog] ++ args)

-- Run the emitter child, handing it the selected target profile and the
-- front-end gate request by the same `env` idiom.  The child checks the program
-- against that profile before it lowers anything
-- (`entries/entry_support.runEmitWith`), so a program `check` would refuse
-- never reaches an emitter.  With no profile selected (a caller other than the
-- `build` verb) the child checks nothing.
runEmitterFor : Option GateAsk ->
  BuildOptions ->
  String ->
  String ->
  List String ->
  <IO> Result String (Int, String, String)
runEmitterFor frontGate options diagPath prog args =
  let profileSet = match !selectedProfile
    Some p => ["\{targetProfileEnv}=\{profileName p}"]
    None => []
  -- A build with no sibling pair must not inherit one: the child would drive an
  -- unrelated entry as a test sibling.
  let siblingSet = match options.boRealTarget
    Some real => ["\{siblingTargetEnv}=\{real}"]
    None => ["-u", siblingTargetEnv]
  let ackPath = joinPath (dirOf diagPath) "gate.ack"
  let gateSet = match frontGate
    Some ask => gateAssignments ask diagPath ackPath
    None => noGateAssignments
  let res =
    runCommand "env" (siblingSet ++ profileSet ++ gateSet ++ [prog] ++ args)
  match (frontGate, res)
    (Some _, Ok (0, _, _)) =>
      if fileExists ackPath then
        res
      else
        Err
          "emitter did not run the front-end gate; rebuild it with `make medaka`"
    _ => res

-- `medaka build --emit-prelude-obj <path>`: emit stdlib/core.mdk ALONE as a
-- library (MEDAKA_EMIT_HALF=prelude) and compile it to a reusable object with
-- EXACTLY the flags clangLink would apply to the program half — the same
-- clangOptFlag opt level, the same `-pthread`, the same gcSectionsCflags, the same
-- detectGC cflags.  Having the COMPILER decide those (rather than a gate
-- hand-rolling a clang line with guessed flags) is the whole point: it removes the
-- drift surface, exactly as emitRtObj does for the C runtime.
--
-- The emitter needs an ENTRY, so we hand it a `main = ()` stub in the scratch dir.
-- The stub contributes nothing (mode 1 emits no `@mdk_program_main`, and a nullary
-- `main` is neither a fn bind nor a value bind) — it exists only to give the loader
-- a graph to walk.  DCE is off in this mode, so what lands in the object is the
-- WHOLE prelude, not what the stub happened to reach.
-- #2514 review F-3: same probeClang gap as emitRtObj above — this entry
-- point had libgcMissingError's dedup but not the clang probe, so it still
-- printed the raw "clang failed compiling the prelude object /
-- No such file or directory" pair when clang was absent.
export
emitPreludeObj : String ->
  String ->
  String ->
  String ->
  <IO> Result BuildReport BuildReport
emitPreludeObj cc root medaka outObjPath = match probeClang cc
  None => buildErr (clangMissingError cc)
  Some _ => match makeTempDir ()
    Err e =>
      buildErr
        "error: could not create a scratch directory for the prelude compile: \{e}"
    Ok tmpDir =>
      let res = emitPreludeObjIn cc root medaka outObjPath tmpDir
      cleanupTempDir tmpDir
      res

emitPreludeObjIn : String ->
  String ->
  String ->
  String ->
  String ->
  <IO> Result BuildReport BuildReport
emitPreludeObjIn cc root medaka outObjPath tmpDir = match detectGC cc tmpDir
  None => buildErr (libgcMissingError ())
  Some (gcCflags, _gcLibs) =>
    let stubPath = joinPath tmpDir "prelude_entry.mdk"
    let llPath = joinPath tmpDir "prelude.ll"
    match writeFile stubPath "main = ()\n"
      Err e => buildErr (couldNotWrite "the prelude-object entry stub" e)
      Ok _ =>
        let emitter =
          joinPath root "compiler/entries/llvm_emit_modules_main.mdk"
        let emitArgsBase = [
          joinPath root "stdlib/runtime.mdk",
          joinPath root "stdlib/core.mdk",
          stubPath,
          tmpDir,
          joinPath root "compiler",
          joinPath root "stdlib",
        ]
        let emitter2 = envOr "MEDAKA_EMITTER" (defaultMedakaEmitter ())
        let useNative = emitter2 /= ""
        let emitProg0 = if useNative then emitter2 else medaka
        let emitArgs0 =
          if useNative then emitArgsBase else "run" :: emitter :: emitArgsBase
        let (emitProg, emitArgs) = withEmitHalf "prelude" emitProg0 emitArgs0
        match runCommand emitProg emitArgs
          Err e =>
            buildErr "error: could not run the emitter `\{emitProg}`: \{e}"
          Ok (code, irRaw, emitRaw) =>
            let emitErr = forwardStageLines emitRaw
            if code /= 0 then
              buildErr
                "error: emitter failed emitting the prelude object\n\{emitErr}"
            else
              let ir = stripTrailingUnit irRaw
              if stringLength ir == 0 then
                buildErr
                  "error: emitter produced empty IR for the prelude object\n\{emitErr}"
              else if not (nativeIrMatchesAbi root ir) then
                buildErr nativeAbiError
              else match writeFile llPath ir
                Err e => buildErr (couldNotWrite "prelude IR" e)
                Ok _ =>
                  -- A native object even under detectLto: the link accepts a
                  -- native input beside bitcode, and this opt-in object is
                  -- compared by program output, not bytes.
                  let optFlag = clangOptFlag ()
                  let ccArgs =
                    [optFlag, "-pthread"]
                      ++ gcSectionsCflags
                      ++ gcCflags
                      ++ ["-c", llPath, "-o", outObjPath]
                  match runCommandOk cc ccArgs
                    Err e =>
                      buildErr
                        "error: clang failed compiling the prelude object\n\{e}"
                    Ok _ =>
                      withBuildNotes
                        None
                        emitErr
                        []
                        (buildOk "compiled prelude object -> \{outObjPath}")

-- ---- precompile the C runtime object (`medaka build --emit-rt-obj <path>`) ----
-- Compile runtime/medaka_rt.c to a standalone object with EXACTLY the flags
-- clangLink would apply to it inline — the same clangOptFlag opt level, the same
-- `-pthread`, and the same detectGC-derived gcCflags — so linking the resulting
-- object is indistinguishable from compiling the .c inline (proven byte-identical
-- by test/diff_compiler_rt_obj.sh).  gcLibs / -lm are link-only and correctly
-- omitted from a `-c` compile.  Having the COMPILER decide the flags (rather than
-- a gate hand-rolling `clang -c medaka_rt.c` with guessed flags) is the whole
-- point: it removes the drift surface that this optimization keeps rediscovering.
-- Under detectLto the object is ThinLTO bitcode, which `ld -r` cannot merge; a
-- caller that needs a native object sets MEDAKA_NO_LTO for this command and for
-- the builds that link it.
export
emitRtObj : String -> String -> String -> <IO> Result BuildReport BuildReport
emitRtObj cc root outObjPath =
  if not (nativeHeaderMatchesAbi root) then
    buildErr nativeAbiError
  else match probeClang cc
    None => buildErr (clangMissingError cc)
    Some _ => emitRtObjGo cc root outObjPath

emitRtObjGo : String -> String -> String -> <IO> Result BuildReport BuildReport
emitRtObjGo cc root outObjPath = match makeTempDir ()
  Err e =>
    buildErr
      "error: could not create a scratch directory for the runtime compile: \{e}"
  Ok tmpDir =>
    let res = match detectGC cc tmpDir
      None => buildErr (libgcMissingError ())
      Some (gcCflags, _gcLibs) =>
        let optFlag = clangOptFlag ()
        let rtC = joinPath root "runtime/medaka_rt.c"
        -- -c (compile-only): the section-GC LINK flag has no meaning here — only
        -- the compile flags (gcSectionsCflags) apply, and they must match
        -- clangLink's exactly so the prebuilt object is indistinguishable from
        -- an inline compile (test/diff_compiler_rt_obj.sh).
        let ccArgs =
          [optFlag, "-pthread"]
            ++ gcSectionsCflags
            ++ gcCflags
            ++ ltoCflags (detectLto cc)
            ++ ["-c", rtC, "-o", outObjPath]
        match runCommandOk cc ccArgs
          Err e => buildErr "error: compiling runtime object failed\n\{e}"
          Ok _ => buildOk "compiled runtime object -> \{outObjPath}"
    cleanupTempDir tmpDir
    res
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "joinNl" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("string") ((mem "words" false) (mem "contains" false) (mem "startsWith" false) (mem "endsWith" false) (mem "split" false) (mem "trimAscii" false) (mem "lines" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false) (mem "registerPreludeDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "reserveBinderOrdinals" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "KeyGate" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "InterfaceSection" false) (mem "readInterfaceGated" false) (mem "readInterfaceKey" false) (mem "cacheOfSections" false) (mem "interfaceFormatVersion" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" false) (mem "interfaceKeyOf" false) (mem "keysMatch" false) (mem "seedPreludeInterface" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "readElabFileGated" false) (mem "readElabKeyGated" false) (mem "relocDecls" false) (mem "seedPreludeElab" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "PreludeDecls" true) (mem "PreludeTree" true) (mem "acceptedDeclsBody" false) (mem "declsKeyOf" false) (mem "readDeclsFramedGated" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "linkVmRuntime" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "entrySearchRoots" false) (mem "findProjectRootOrSelf" false) (mem "loadErrorMessage" false) (mem "packageFaultsOf" false) (mem "readDeps" false) (mem "readForeignLibs" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "cacheRootOf" false) (mem "chopExt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "parse_cache") ((mem "notePreludeParse" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectedProfile" false) (mem "profileName" false) (mem "targetProfileEnv" false))))
(DUse false (UseGroup ("backend" "wasm_loader") ((mem "edgeLoader" false) (mem "edgeBytesLoader" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false) (mem "gateAssignments" false) (mem "noGateAssignments" false) (mem "readDiagJson" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "emitDiagExitCode" false) (mem "siblingTargetEnv" false) (mem "mkDiag" false) (mem "parseErrDiag" false) (mem "ppDiag" false) (mem "ppDiagCliSrc" false))))
(DData Public "BuildReport" () ((variant "BuildReport" (ConNamed (field "status" (TyCon "String")) (field "keptIr" (TyApp (TyCon "Option") (TyCon "String"))) (field "emitterStderr" (TyCon "String")) (field "notes" (TyApp (TyCon "List") (TyCon "Diag"))) (field "diagEnvelope" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "buildOk" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildOk" ((PVar "status")) (EApp (EVar "Ok") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DTypeSig true "buildErr" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildErr" ((PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DData Public "BuildTarget" () ((variant "TNative" (ConPos)) (variant "TWasm" (ConPos))) ())
(DTypeSig false "withBuildNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DTypeSig false "withEnvelopeOk" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withEnvelopeOk" ((PVar "env") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "diagEnvelope" (EVar "env"))))))
(DFunDef false "withEnvelopeOk" (PWild (PVar "err")) (EVar "err"))
(DTypeSig false "refusedWith" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "refusedWith" ((PVar "env") (PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "env"))))))
(DTypeSig false "askedEnvelope" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "askedEnvelope" ((PCon "Some" (PVar "ask")) (PVar "path")) (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "readDiagJson") (EVar "path")) (EVar "None")))
(DFunDef false "askedEnvelope" ((PCon "None") PWild) (EVar "None"))
(DTypeSig true "ppBuildReport" (TyFun (TyCon "BuildReport") (TyCon "String")))
(DFunDef false "ppBuildReport" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "r") "status") (EMatch (EFieldAccess (EVar "r") "keptIr") (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (ELit (LString "\nkept IR: ")) (EVar "p"))) (arm (PCon "None") () (ELit (LString ""))))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "ppDiag") (EVar "d"))))) (EFieldAccess (EVar "r") "notes")))) (EIf (EBinOp "==" (EApp (EVar "stringLength") (EFieldAccess (EVar "r") "emitterStderr")) (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (ELit (LString "\n")) (EFieldAccess (EVar "r") "emitterStderr")))))
(DTypeSig true "envOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "envOr" ((PVar "name") (PVar "dflt")) (EMatch (EApp (EVar "getEnv") (EVar "name")) (arm (PCon "Some" (PVar "v")) () (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (EVar "dflt") (EVar "v"))) (arm (PCon "None") () (EVar "dflt"))))
(DTypeSig true "exeDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "exeDir" ((PLit LUnit)) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "defaultMedakaRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaRoot" ((PLit LUnit)) (EApp (EVar "exeDir") (ELit LUnit)))
(DTypeSig true "defaultMedakaEmitter" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaEmitter" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "exeDir") (ELit LUnit))) (ELit (LString "medaka_emitter"))))
(DTypeSig true "readPreludeFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeFile" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EVar "validatedPrelude") (EVar "path")) (EVar "src")))))
(DTypeSig false "readPreludeText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeText" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the stdlib prelude at `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src")))))
(DTypeSig false "validatedPrelude" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "validatedPrelude" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "pe")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path")) (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "pe"))))) (ELit (LString "\n  (while loading the implicit prelude)"))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoExpr (EApp (EApp (EVar "notePreludeParse") (EVar "src")) (EVar "decls"))) (DoExpr (EApp (EVar "Ok") (EVar "src")))))))
(DTypeSig true "readPreludeSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs")))))
(DFunDef false "readPreludeSources" ((PVar "stdlibDir")) (EApp (EApp (EVar "readPreludeSourcesAs") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")))
(DTypeSig false "readPreludeSourcesAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs"))))))
(DFunDef false "readPreludeSourcesAs" ((PVar "compiler") (PVar "stdlibDir")) (EBlock (DoLet false false (PVar "rtPath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "runtime.mdk")))) (DoLet false false (PVar "corePath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "core.mdk")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "rtPath"))) (ELam ((PVar "rsrc")) (EMatch (EApp (EVar "readPreludeText") (EVar "corePath")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "csrc")) () (EBlock (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) ((fa "pnCompiler" (EVar "compiler"))))) (DoExpr (EIf (EApp (EVar "takePreludeDecls") (EVar "inputs")) (EApp (EVar "Ok") (EVar "inputs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "corePath")) (EVar "csrc"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "inputs"))))))))))))))))
(DData Public "FileVerdict" () ((variant "FileLoaded" (ConPos)) (variant "FileMissing" (ConPos)) (variant "FileStale" (ConPos (TyCon "String"))) (variant "FileDisabled" (ConPos))) ())
(DData Public "SideFile" () ((variant "InterfaceFile" (ConPos)) (variant "TreesFile" (ConPos)) (variant "DeclsFile" (ConPos))) ())
(DData Public "PreludeInputs" () ((variant "PreludeInputs" (ConNamed (field "pnStdlibDir" (TyCon "String")) (field "pnRuntimeSrc" (TyCon "String")) (field "pnCoreSrc" (TyCon "String")) (field "pnCompiler" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "PreludeInputs")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$a0")) (rf "pnRuntimeSrc" (PVar "$der$a1")) (rf "pnCoreSrc" (PVar "$der$a2")) (rf "pnCompiler" (PVar "$der$a3"))) false) (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$b0")) (rf "pnRuntimeSrc" (PVar "$der$b1")) (rf "pnCoreSrc" (PVar "$der$b2")) (rf "pnCompiler" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DTypeSig false "preludeSourceHashesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "preludeSourceHashesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeSourceHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeSourceHash" ((PVar "src")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "src")) (EUnOp "!" (EVar "preludeSourceHashesRef"))) (arm (PCon "Some" (PVar "h")) () (EVar "h")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "h") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeSourceHashesRef")) (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "src") (EVar "h")) (EUnOp "!" (EVar "preludeSourceHashesRef")))))) (DoExpr (EVar "h"))))))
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
(DTypeSig false "verdictOfFile" (TyFun (TyCon "String") (TyFun (TyCon "FileVerdict") (TyFun (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")) (TyFun (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyVar "a")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "verdictOfFile" ((PVar "file") (PVar "absent") (PVar "keyOf") (PVar "read") (PVar "inputs")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "file"))) (arm (PCon "Err" PWild) () (ETuple (EVar "absent") (EVar "None"))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "read") (EApp (EApp (EVar "freshKey") (EApp (EVar "keyOf") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))) (EVar "inputs"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (ETuple (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))) (EVar "None"))) (arm (PCon "Ok" (PVar "value")) () (ETuple (EVar "FileLoaded") (EApp (EVar "Some") (EVar "value"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "freshKey" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeInputs") (TyCon "KeyGate"))))
(DFunDef false "freshKey" ((PVar "expected") (PVar "inputs") (PVar "key")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "readPreludeInterface" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EVar "interfaceSections") (EVar "inputs"))))
(DTypeSig false "interfaceSections" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "InterfaceSection")))))))
(DFunDef false "interfaceSections" ((PVar "inputs")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdki"))) (EVar "FileMissing")) (ELam ((PVar "key")) (EVar "key"))) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EVar "map") (ELam ((PVar "fr")) (EFieldAccess (EApp (EVar "fst") (EVar "fr")) "ifSections"))) (EApp (EApp (EVar "readInterfaceGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")))
(DTypeSig false "preludeVerdictRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeVerdictRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeInterface" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeVerdictRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "sections")) (EApp (EVar "interfaceSections") (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "sections") (arm (PCon "Some" (PVar "found")) () (EApp (EApp (EVar "seedPreludeInterface") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EApp (EVar "cacheOfSections") (EVar "found")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeVerdictRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "staleLine" (TyFun (TyCon "SideFile") (TyFun (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "staleLine" ((PCon "InterfaceFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude interface stale: checking stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "TreesFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude trees stale: elaborating stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "DeclsFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude decls stale: parsing stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" (PWild PWild) (EVar "None"))
(DTypeSig true "lastPreludeStaleLine" (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastPreludeStaleLine" (PWild) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "preludeVerdictRef"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "verdict")) () (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))))))
(DTypeSig false "readPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readPreludeDecls" ((PVar "inputs")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EVar "interfaceHeaderFresh") (EVar "inputs"))) (ETuple (EVar "FileMissing") (EVar "None")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdkd"))) (EApp (EVar "FileStale") (ELit (LString "missing")))) (EVar "declsKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "readDeclsFramedGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "interfaceHeaderFresh" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "interfaceHeaderFresh" ((PVar "inputs")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readInterfaceKey") (EVar "text")) (arm (PCon "Ok" (PVar "key")) () (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString ""))) (EApp (EVar "isNone") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))))) (arm (PCon "Err" PWild) () (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeDeclsRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "takePreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "takePreludeDecls" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PCon "FileLoaded"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "True")) (arm (PCon "Some" (PTuple (PVar "seen") PWild)) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "False")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "covered")) (EApp (EVar "readPreludeDecls") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EMatch (EVar "covered") (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EApp (EVar "holdPreludeDecls") (EVar "inputs")) (EVar "body"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EVar "False"))))))))
(DTypeSig false "holdPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "holdPreludeDecls" ((PVar "inputs") (PVar "covered")) (EBlock (DoLet false false (PVar "decoded") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "value") (ELam (PWild) (EMatch (EFieldAccess (EVar "decoded") "value") (arm (PCon "Some" (PVar "pd")) () (EVar "pd")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "pd") (EMatch (EApp (EVar "acceptedDeclsBody") (EVar "covered")) (arm (PCon "Ok" (PVar "v")) () (EApp (EVar "Some") (EVar "v"))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))))))) (DoExpr (EVar "None")))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "decoded")) (EApp (EVar "Some") (EVar "pd")))) (DoExpr (EVar "pd"))))))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdRuntime"))) (EVar "value"))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdCore"))) (EVar "value")))))
(DTypeSig false "registerPreludeTree" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PreludeDecls") (TyCon "PreludeTree")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "PreludeDecls"))) (TyCon "Unit")))))
(DFunDef false "registerPreludeTree" ((PVar "src") (PVar "pick") (PVar "value")) (EApp (EApp (EVar "registerPreludeDecls") (EVar "src")) (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PVar "pd")) (EApp (EVar "placed") (EApp (EVar "pick") (EVar "pd"))))) (EApp (EVar "value") (ELit LUnit))))))
(DTypeSig false "placed" (TyFun (TyCon "PreludeTree") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "placed" ((PVar "tree")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "reserveBinderOrdinals") (EFieldAccess (EVar "tree") "ptBinders"))) (DoExpr (EIf (EBinOp "==" (EVar "first") (EFieldAccess (EVar "tree") "ptBase")) (EFieldAccess (EVar "tree") "ptDecls") (EApp (EApp (EVar "relocDecls") (EBinOp "-" (EVar "first") (EFieldAccess (EVar "tree") "ptBase"))) (EFieldAccess (EVar "tree") "ptDecls"))))))
(DTypeSig true "preludeDeclsVerdict" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "preludeDeclsVerdict" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EApp (EVar "fst") (EApp (EVar "readPreludeDecls") (EVar "inputs"))))))
(DTypeSig true "reportStaleLine" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportStaleLine" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportStaleLine" ((PVar "stop") (PVar "staging") (PCon "Some" (PVar "msg"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "stop") (EVar "msg")) (EIf (EVar "otherwise") (EMatch (EVar "staging") (arm (PCon "Some" (PVar "stage")) () (EApp (EVar "stage") (EVar "msg"))) (arm (PCon "None") () (EApp (EVar "ePutStrLn") (EVar "msg")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "preludeCompilerEnv" (TyCon "String"))
(DFunDef false "preludeCompilerEnv" () (ELit (LString "MEDAKA_PRELUDE_COMPILER")))
(DTypeSig false "readPreludeTrees" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab")))))))
(DFunDef false "readPreludeTrees" ((PVar "decode") (PVar "inputs")) (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdke"))) (EVar "FileMissing")) (EVar "elabKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EIf (EVar "decode") (EApp (EApp (EVar "map") (ELam ((PVar "kv")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "kv"))))) (EApp (EApp (EVar "readElabFileGated") (EVar "gate")) (EVar "text"))) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EApp (EApp (EVar "readElabKeyGated") (EVar "gate")) (EVar "text")))))) (EVar "inputs"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EVar "None")) (EVar "value"))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "FileLoaded") () (EApp (EApp (EApp (EVar "withInterface") (EVar "decode")) (EVar "inputs")) (EVar "held"))) (arm PWild () (ETuple (EVar "verdict") (EVar "None")))))))
(DTypeSig false "withInterface" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "PreludeElab")) (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab"))))))))
(DFunDef false "withInterface" ((PVar "decode") (PVar "inputs") (PVar "value")) (EMatch (EIf (EVar "decode") (EApp (EVar "loadPreludeInterface") (EVar "inputs")) (EApp (EVar "readPreludeInterface") (EVar "inputs"))) (arm (PCon "FileLoaded") () (ETuple (EVar "FileLoaded") (EVar "value"))) (arm (PCon "FileMissing") () (ETuple (EApp (EVar "FileStale") (ELit (LString "interface"))) (EVar "None"))) (arm (PCon "FileStale" (PVar "component")) () (ETuple (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString "")))) (EVar "None"))) (arm (PCon "FileDisabled") () (ETuple (EVar "FileDisabled") (EVar "None")))))
(DTypeSig false "preludeTreesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeTreesRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeElab" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EVar "readPreludeTrees") (EVar "True")) (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "value") (arm (PCon "Some" (PVar "pe")) () (EApp (EApp (EVar "seedPreludeElab") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "pe"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeTreesRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "treesLoaded" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "treesLoaded" ((PLit LUnit)) (EApp (EVar "isSome") (EUnOp "!" (EVar "preludeTreesRef"))))
(DTypeSig true "withHeldPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "withHeldPrelude" ((PVar "coreDecls") (PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "held") PWild)) () (EIf (EBinOp "==" (EApp (EVar "length") (EVar "coreDecls")) (EApp (EVar "length") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "held") "pnCoreSrc")))) (EApp (EApp (EVar "keyedInputs") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "held") "pnRuntimeSrc")) (EFieldAccess (EVar "held") "pnCoreSrc"))) (EVar "inputs")) (EVar "inputs"))) (arm (PCon "None") () (EVar "inputs"))))
(DTypeSig false "keyedInputs" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "keyedInputs" ((PVar "key") (PVar "inputs")) (ERecordUpdate (EVar "inputs") ((fa "diPreludeKey" (EApp (EVar "Some") (EVar "key"))))))
(DTypeSig true "checkPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "checkPreludeElab" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EApp (EVar "readPreludeTrees") (EVar "False")) (EVar "inputs"))))
(DTypeSig false "stripTrailingUnit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripTrailingUnit" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")) (ELit (LString "()\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "makeTempDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeTempDir" (PWild) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "scratchCandidatesFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))) (DoExpr (EMatch (EApp (EVar "firstScratchDir") (EVar "candidates")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "e"))))))))
(DTypeSig false "firstScratchDir" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "firstScratchDir" ((PList)) (EApp (EVar "Err") (ELit (LString "no scratch directory candidate"))))
(DFunDef false "firstScratchDir" ((PList (PVar "root"))) (EApp (EVar "makeScratchIn") (EVar "root")))
(DFunDef false "firstScratchDir" ((PCons (PVar "root") (PVar "rest"))) (EMatch (EApp (EVar "makeScratchIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "firstScratchDir") (EVar "rest")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e2")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "e2"))) (ELit (LString "")))))))))
(DTypeSig false "makeScratchIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeScratchIn" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }")) (ELit (LString "sh")) (EVar "root"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka_build_XXXXXX")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "out") PWild) () (ELet false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "mktemp -d printed no path"))) (EApp (EVar "Ok") (EVar "dir"))))))))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err"))))))
(DTypeSig true "defaultScratchRoot" (TyCon "String"))
(DFunDef false "defaultScratchRoot" () (ELit (LString "/var/tmp/medaka-scratch")))
(DTypeSig false "isTmpRoot" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTmpRoot" ((PVar "dir")) (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString "/tmp"))) (EBinOp "==" (EVar "dir") (ELit (LString "/tmp/")))))
(DTypeSig false "isExplicitScratch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isExplicitScratch" ((PVar "tmpdir")) (EBinOp "&&" (EBinOp "/=" (EVar "tmpdir") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isTmpRoot") (EVar "tmpdir")))))
(DTypeSig false "scratchCandidatesFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scratchCandidatesFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir")) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig true "scratchProjectManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "scratchProjectManifest" ((PVar "projectName") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "canonicalOrSelf") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "dirOf") (EVar "target"))))) (DoExpr (EApp (EApp (EVar "scratchManifestText") (EVar "projectName")) (EApp (EVar "readDeps") (EVar "root"))))))
(DTypeSig true "scratchProbeManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ScratchManifestError")) (TyCon "String")))))))
(DFunDef false "scratchProbeManifest" ((PVar "projectName") (PVar "target") (PVar "runtimeDepName")) (EBlock (DoLet false false (PVar "targetRoot") (EApp (EVar "canonicalOrSelf") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "dirOf") (EVar "target"))))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EVar "targetRoot"))) (DoLet false false (PVar "medakaRoot") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))) (DoLet false false (PVar "stdlib") (EApp (EApp (EVar "joinPath") (EVar "medakaRoot")) (ELit (LString "stdlib")))) (DoExpr (EIf (EApp (EApp (EVar "scratchDepExists") (EVar "runtimeDepName")) (EVar "deps")) (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: target dependency name ")) (EVar "runtimeDepName")) (ELit (LString " is already declared"))))) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlib")) (EVar "target"))) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EApp (EVar "loadErrorMessage") (EVar "fault"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EVar "scratchManifestText") (EVar "projectName")) (EBinOp "++" (EVar "deps") (EListLit (ETuple (EVar "runtimeDepName") (EVar "stdlib"))))))))))))
(DData Public "ScratchManifestError" () ((variant "TargetPackages" (ConPos (TyCon "String"))) (variant "ScratchFailure" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ScratchManifestError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TargetPackages" (PVar "$der$a0")) (PCon "TargetPackages" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ScratchFailure" (PVar "$der$a0")) (PCon "ScratchFailure" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScratchManifestError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TargetPackages" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TargetPackages ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ScratchFailure" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ScratchFailure ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "scratchDepExists" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "scratchDepExists" (PWild (PList)) (EVar "False"))
(DFunDef false "scratchDepExists" ((PVar "wanted") (PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "scratchDepExists") (EVar "wanted")) (EVar "rest"))))
(DTypeSig false "scratchManifestText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "scratchManifestText" ((PVar "projectName") (PVar "deps")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[project]\nname = \"")) (EVar "projectName") (ELit (LString "\"\n")) (EApp (EVar "renderScratchDeps") (EVar "deps")))))
(DTypeSig false "renderScratchDeps" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "renderScratchDeps" ((PList)) (ELit (LString "")))
(DFunDef false "renderScratchDeps" ((PVar "deps")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\n[dependencies]\n")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "renderScratchDep")) (EVar "deps"))) (ELit (LString "\n")))))
(DTypeSig false "renderScratchDep" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderScratchDep" ((PTuple (PVar "name") (PVar "path"))) (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString " = \"")) (EVar "path") (ELit (LString "\"")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "unlinking staged scratch files at teardown; a leftover file is swept by the next build's startup sweep"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "n"))))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))
(DTypeSig true "cleanupTempDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "cleanupTempDir" ((PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "entries")) () (EBlock (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the emptied scratch dir at teardown; a leftover dir is swept by the next build's startup sweep"))) (EApp (EVar "removeDir") (EVar "dir"))))))))
(DTypeSig false "sweepStaleTempDirs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleTempDirs" (PWild) (EApp (EVar "sweepEachRoot") (EApp (EApp (EVar "sweepRootsFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))))
(DTypeSig false "sweepRootsFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sweepRootsFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir") (ELit (LString "/tmp"))) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig false "sweepEachRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachRoot" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachRoot" ((PCons (PVar "r") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "sweepRoot") (EVar "r"))) (DoExpr (EApp (EVar "sweepEachRoot") (EVar "rest")))))
(DTypeSig false "sweepRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepRoot" ((PVar "root")) (EBlock (DoLet false false (PVar "findArgs") (EListLit (ELit (LString "-H")) (EVar "root") (ELit (LString "-mindepth")) (ELit (LString "1")) (ELit (LString "-maxdepth")) (ELit (LString "1")) (ELit (LString "-type")) (ELit (LString "d")) (ELit (LString "-name")) (ELit (LString "medaka_build_*")) (ELit (LString "-mmin")) (ELit (LString "+360")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "sweepEachStale") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "out"))))) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig false "sweepEachStale" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachStale" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachStale" ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "cleanupTempDir") (EVar "d"))) (DoExpr (EApp (EVar "sweepEachStale") (EVar "rest")))))
(DTypeSig false "detectGC" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGC" ((PVar "cc") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "gcPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_PREFIX"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "/=" (EVar "gcPrefix") (ELit (LString ""))) (EApp (EVar "detectGCPrefix") (EVar "gcPrefix")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--exists")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "cflags") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--cflags")) (ELit (LString "bdw-gc"))))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--variable=libdir")) (ELit (LString "bdw-gc")))))) (DoLet false false (PVar "libs") (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--libs")) (ELit (LString "bdw-gc"))))) (EApp (EApp (EVar "gcStaticLibs") (EVar "archive")) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--static")) (ELit (LString "--libs")) (ELit (LString "bdw-gc")))))))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "words") (EVar "cflags")) (EVar "libs")))))) (arm PWild () (EApp (EApp (EVar "detectGCBrew") (EVar "cc")) (EVar "tmpDir"))))))))
(DTypeSig false "gcArchiveIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "gcArchiveIn" ((PVar "libDir")) (EBlock (DoLet false false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "libDir")) (ELit (LString "libgc.a")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "libDir") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "archive"))) (EVar "archive") (ELit (LString ""))))))
(DTypeSig false "gcStaticLibs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gcStaticLibs" ((PVar "archive") (PVar "libs")) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "-lgc"))) (EVar "archive") (EVar "t")))) (EVar "libs")))
(DTypeSig false "gcSharedLibs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gcSharedLibs" ((PVar "libs")) (EApp (EApp (EVar "flatMap") (EVar "gcSharedFlag")) (EVar "libs")))
(DTypeSig false "gcSharedFlag" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gcSharedFlag" ((PVar "t")) (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString "libgc.a"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/libgc.a"))) (EVar "t"))) (EListLit (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "dirOf") (EVar "t"))) (ELit (LString "-lgc"))) (EListLit (EVar "t"))))
(DTypeSig false "gcPrefixLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gcPrefixLibs" ((PVar "prefix")) (EBlock (DoLet false false (PVar "libDir") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "lib")))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EVar "libDir"))) (DoExpr (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EListLit (EBinOp "++" (ELit (LString "-L")) (EVar "libDir")) (ELit (LString "-lgc"))) (EListLit (EVar "archive"))))))
(DTypeSig false "detectGCPrefix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "detectGCPrefix" ((PVar "prefix")) (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include/gc.h")))) (EApp (EVar "Some") (ETuple (EListLit (EBinOp "++" (ELit (LString "-I")) (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include"))))) (EApp (EVar "gcPrefixLibs") (EVar "prefix")))) (EVar "None")))
(DTypeSig false "gcQuery" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "gcQuery" ((PVar "prog") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "prog")) (EVar "args")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm (PCon "Err" PWild) () (ELit (LString "")))))
(DTypeSig false "detectGCBrew" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGCBrew" ((PVar "cc") (PVar "tmpDir")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "brew"))) (EListLit (ELit (LString "--prefix")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "prefix") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "prefix") (ELit (LString ""))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include/gc.h"))))) (EApp (EVar "Some") (ETuple (EListLit (EBinOp "++" (ELit (LString "-I")) (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include"))))) (EApp (EVar "gcPrefixLibs") (EVar "prefix")))) (EApp (EApp (EVar "detectGCBare") (EVar "cc")) (EVar "tmpDir")))))) (arm PWild () (EApp (EApp (EVar "detectGCBare") (EVar "cc")) (EVar "tmpDir")))))
(DTypeSig false "detectGCBare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGCBare" ((PVar "cc") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "probe") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "gcprobe.c")))) (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "gcprobe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probe")) (ELit (LString "#include <gc.h>\nint main(void){return 0;}\n"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (EVar "probe") (ELit (LString "-lgc")) (ELit (LString "-o")) (EVar "probeOut"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ETuple (EListLit) (EListLit (ELit (LString "-lgc")))))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "onDarwin" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "onDarwin" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "uname"))) (EListLit (ELit (LString "-s")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString "Darwin")))) (arm PWild () (EVar "False"))))
(DTypeSig false "libgcMissingError" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "libgcMissingError" (PWild) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (ELit (LString "error: libgc not found; install it with `brew install bdw-gc` or set GC_PREFIX to its prefix")) (ELit (LString "error: libgc not found; install it with `apt install libgc-dev` or set GC_PREFIX to its prefix"))))
(DTypeSig false "gcSectionsCflags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gcSectionsCflags" () (EListLit (ELit (LString "-ffunction-sections")) (ELit (LString "-fdata-sections"))))
(DTypeSig false "gcSectionsLinkFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "gcSectionsLinkFlag" (PWild) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (ELit (LString "-Wl,-dead_strip")) (ELit (LString "-Wl,--gc-sections"))))
(DTypeSig false "detectLto" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "detectLto" ((PVar "cc")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LTO"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EVar "ltoLinker") (EVar "cc")) (EVar "None"))) (arm PWild () (EVar "None")))))
(DTypeSig false "ltoLinker" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ltoLinker" ((PVar "cc")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EApp (EVar "Some") (EListLit)) (EApp (EVar "lldFlags") (EVar "cc"))))
(DTypeSig false "lldFlags" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lldFlags" ((PVar "cc")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "-print-prog-name=ld.lld")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "Some") (EListLit (ELit (LString "-fuse-ld=lld")))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "ltoCflags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoCflags" ((PCon "None")) (EListLit))
(DFunDef false "ltoCflags" ((PCon "Some" PWild)) (EListLit (ELit (LString "-flto=thin"))))
(DTypeSig false "ltoLinkFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoLinkFlags" ((PCon "None")) (EListLit))
(DFunDef false "ltoLinkFlags" ((PCon "Some" (PVar "linker"))) (EBinOp "::" (ELit (LString "-flto=thin")) (EVar "linker")))
(DTypeSig false "programModuleName" (TyCon "String"))
(DFunDef false "programModuleName" () (ELit (LString "source_filename = \"program.ll\"\n")))
(DTypeSig false "nativeAbiDefine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nativeAbiDefine" ((PVar "line")) (EMatch (EApp (EVar "words") (EVar "line")) (arm (PCons (PLit (LString "#define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild)) () (EVar "True")) (arm (PCons (PLit (LString "#")) (PCons (PLit (LString "define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "nativeHeaderMatchesAbi" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "nativeHeaderMatchesAbi" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_abi.h")))) (arm (PCon "Ok" (PVar "header")) () (EMatch (EApp (EApp (EVar "filter") (EVar "nativeAbiDefine")) (EApp (EVar "lines") (EVar "header"))) (arm (PList (PVar "definition")) () (EBinOp "==" (EVar "definition") (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_ABI_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString ""))))) (arm PWild () (EVar "False")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "nativeIrMatchesAbi" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "nativeIrMatchesAbi" ((PVar "root") (PVar "ir")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "\n")))) (EVar "ir")) (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))))
(DTypeSig false "nativeAbiError" (TyCon "String"))
(DFunDef false "nativeAbiError" () (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter output or runtime header does not match native runtime ABI ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "; rebuild with `make medaka` and check MEDAKA_ROOT"))))
(DTypeSig false "effectiveKeepIr" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "effectiveKeepIr" ((PVar "cliFlag")) (EBinOp "||" (EVar "cliFlag") (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_KEEP_IR"))) (ELit (LString ""))) (ELit (LString "")))))
(DTypeSig true "keepIrFailedCode" (TyCon "DiagCode"))
(DFunDef false "keepIrFailedCode" () (EVar "WKeepIrFailed"))
(DTypeSig false "keepIrOutcome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "keepIrOutcome" ((PVar "path") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "contents")) (arm (PCon "Ok" PWild) () (ETuple (EApp (EVar "Some") (EVar "path")) (EListLit))) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "None") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "keepIrFailedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not keep IR at ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString "")))) (EVar "None")))))))
(DData Public "BuildPaths" () ((variant "BuildPaths" (ConNamed (field "bpRoot" (TyCon "String")) (field "bpMedaka" (TyCon "String")) (field "bpCc" (TyCon "String")) (field "bpInput" (TyCon "String")) (field "bpOut" (TyCon "String"))))) ())
(DData Public "BuildOptions" () ((variant "BuildOptions" (ConNamed (field "boKeepIr" (TyCon "Bool")) (field "boQuietEmit" (TyCon "Bool")) (field "boStamp" (TyCon "Bool")) (field "boExtraRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "boStrictEmit" (TyCon "Bool")) (field "boProfile" (TyCon "BuildProfile")) (field "boRealTarget" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "defaultBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "defaultBuildOptions" () (ERecordCreate "BuildOptions" ((fa "boKeepIr" (EVar "False")) (fa "boQuietEmit" (EVar "False")) (fa "boStamp" (EVar "False")) (fa "boExtraRoots" (EListLit)) (fa "boStrictEmit" (EVar "False")) (fa "boProfile" (EVar "BuildNormal")) (fa "boRealTarget" (EVar "None")))))
(DTypeSig true "probeBuildPaths" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildPaths")))))
(DFunDef false "probeBuildPaths" ((PVar "input") (PVar "out")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoExpr (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka"))))) (fa "bpCc" (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out")))))))
(DTypeSig true "probeBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "probeBuildOptions" () (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boStrictEmit" (EVar "True")) (fa "boProfile" (EVar "BuildProbe")))))
(DTypeSig true "runBuild" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuild" ((PCon "TNative") (PVar "paths") (PVar "options") (PVar "frontGate")) (EBlock (DoExpr (EApp (EVar "sweepStaleTempDirs") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "runBuildNative") (EVar "paths")) (EVar "options")) (EVar "frontGate")))))
(DFunDef false "runBuild" ((PCon "TWasm") (PVar "paths") (PVar "options") (PVar "frontGate")) (EBlock (DoExpr (EApp (EVar "sweepStaleTempDirs") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "runBuildWasm") (EVar "paths")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "runBuildNative" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNative" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EApp (EApp (EApp (EVar "runBuildNativeIn") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "withBuildScratch" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withBuildScratch" ((PVar "build")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the build: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EVar "build") (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
(DTypeSig false "runBuildNativeIn" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildNativeIn" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EVar "options") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EVar "options") "boQuietEmit")) (fa "boStamp" (EFieldAccess (EVar "options") "boStamp"))))) (EVar "frontGate")))
(DTypeSig false "probeClang" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeClang" ((PVar "cc")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ELit LUnit))) (arm PWild () (EVar "None"))))
(DTypeSig false "clangMissingError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangMissingError" ((PVar "cc")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install the Xcode Command Line Tools with `xcode-select --install`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install it with `apt install clang`")))))
(DTypeSig true "runBuildNativeRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNativeRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "selectedProfile"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "held"))) (DoExpr (EVar "res"))))
(DTypeSig false "runBuildNativeRootsGo" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildNativeRootsGo" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "cc") (EFieldAccess (EVar "paths") "bpCc")) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EVar "inputAbs"))) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.ll")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "emitter2") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EFieldAccess (EVar "paths") "bpMedaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg1") (PVar "emitArgs1")) (EIf (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString ""))) (ETuple (EVar "emitProg0") (EVar "emitArgs0")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "program"))) (EVar "emitProg0")) (EVar "emitArgs0")))) (DoLet false false (PTuple (PVar "emitProg2") (PVar "emitArgs2")) (EIf (EFieldAccess (EVar "options") "boStrictEmit") (EApp (EApp (EVar "withStrictEmit") (EVar "emitProg1")) (EVar "emitArgs1")) (ETuple (EVar "emitProg1") (EVar "emitArgs1")))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EIf (EVar "useNative") (EApp (EApp (EVar "withPreludeCompiler") (EVar "emitProg2")) (EVar "emitArgs2")) (ETuple (EVar "emitProg2") (EVar "emitArgs2")))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "tEmit0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitRes") (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (EVar "options")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs"))) (DoLet false false (PVar "tEmit1") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit-ir"))) (EBinOp "-" (EVar "tEmit1") (EVar "tEmit0"))) (EVar "inputAbs"))) (DoExpr (EMatch (EVar "emitRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EIf (EApp (EVar "isNone") (EApp (EVar "probeClang") (EVar "cc"))) (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc"))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EBinOp "++" (EVar "programModuleName") (EVar "ir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "ffiRoot") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "dirOf") (EVar "inputAbs")))) (DoLet false false (PVar "res") (EMatch (EApp (EVar "readForeignLibs") (EVar "ffiRoot")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "libs")) () (EApp (EApp (EApp (EApp (EVar "clangLink") (ERecordCreate "LinkJob" ((fa "ljCc" (EVar "cc")) (fa "ljRtC" (EVar "rtC")) (fa "ljLlPath" (EVar "llPath")) (fa "ljOut" (EVar "outPath")) (fa "ljInput" (EVar "inputAbs")) (fa "ljTmpDir" (EVar "tmpDir")) (fa "ljProfile" (EFieldAccess (EVar "options") "boProfile"))))) (EVar "ffiRoot")) (EVar "libs")) (EFieldAccess (EVar "options") "boStamp"))))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EBinOp "++" (EVar "outPath") (ELit (LString ".ll")))) (EVar "ir")) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))
(DTypeSig false "runBuildWasm" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasm" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EApp (EApp (EApp (EVar "runBuildWasmIn") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "runBuildWasmIn" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildWasmIn" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputRoots") (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EVar "inputAbs")))) (DoLet false false (PVar "watPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.wat")))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "wasmEmitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "edgeOutErr") (EApp (EVar "edgeOutPathError") (EVar "outPath"))) (DoExpr (EIf (EApp (EVar "isSome") (EVar "edgeOutErr")) (EApp (EVar "buildErr") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "edgeOutErr"))) (EIf (EBinOp "==" (EVar "wasmEmitter") (ELit (LString ""))) (EApp (EVar "buildErr") (ELit (LString "error: --target wasm needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"))) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "wasmEmitter"))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: MEDAKA_WASM_EMITTER points to a missing binary: ")) (EApp (EVar "$core.display") (EVar "wasmEmitter"))) (ELit (LString "; build it with `sh test/wasm/build_wasm_oracle.sh`")))) (EMatch (EApp (EVar "probeWasmTools") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "buildErr") (ELit (LString "error: wasm-tools not found on PATH; install it with `cargo install wasm-tools`")))) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (ERecordUpdate (EVar "options") ((fa "boRealTarget" (EVar "None"))))) (EVar "diagPath")) (EVar "wasmEmitter")) (EVar "emitArgsBase")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the wasm emitter `")) (EApp (EVar "$core.display") (EVar "wasmEmitter"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "watRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "wat") (EApp (EVar "stripTrailingUnit") (EVar "watRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "wat")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter produced empty WAT for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "watPath")) (EVar "wat")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "WAT"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EMatch (EApp (EApp (EVar "writeEdgeLoader") (EVar "root")) (EVar "outPath")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "r")))))) (EApp (EApp (EApp (EVar "wasmAssemble") (EVar "watPath")) (EVar "outPath")) (EVar "inputAbs")))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EBinOp "++" (EVar "outPath") (ELit (LString ".wat")))) (EVar "wat")) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res"))))))))))))))))))))))))
(DTypeSig false "dropTrailingNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingNewline" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "forwardEmitterStderr" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "forwardEmitterStderr" ((PVar "quiet") (PVar "err")) (EIf (EBinOp "||" (EVar "quiet") (EBinOp "==" (EApp (EVar "stringLength") (EVar "err")) (ELit (LInt 0)))) (ELit LUnit) (EApp (EVar "ePutStr") (EVar "err"))))
(DTypeSig false "probeWasmTools" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeWasmTools" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ELit LUnit))) (arm PWild () (EVar "None"))))
(DTypeSig false "wasmAssemble" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "wasmAssemble" ((PVar "watPath") (PVar "outPath") (PVar "inputAbs")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "parse")) (EVar "watPath") (ELit (LString "-o")) (EVar "outPath"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: assembling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "validate")) (ELit (LString "--features=all")) (EVar "outPath"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: validating ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "strip")) (ELit (LString "--all")) (EVar "outPath") (ELit (LString "-o")) (EVar "outPath"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: stripping ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "buildOk") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))
(DTypeSig false "edgeOutPathError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutPathError" ((PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (ELit (LString "")))) (EVar "None") (EApp (EApp (EVar "edgeOutNameError") (EVar "p")) (EVar "outPath"))))))
(DTypeSig false "edgeOutNameError" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutNameError" ((PVar "p") (PVar "outPath")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "outPath")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".wasm"))) (EVar "outPath"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader beside the wasm and needs `-o` to end in `.wasm`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "stem") (ELit (LString "medaka_host"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".bytes"))) (EVar "stem"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mjs` and `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".bytes.mjs` beside the wasm, which would collide with the host module copy or the other loader form; choose a `-o` name other than `medaka_host` or one ending in `.bytes`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EVar "None"))))))
(DTypeSig false "writeEdgeLoader" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writeEdgeLoader" ((PVar "root") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeTexts") (EVar "p")) (EApp (EVar "baseOf") (EVar "outPath")))) (ELam ((PVar "texts")) (EApp (EApp (EApp (EApp (EVar "writeEdgeFiles") (EVar "root")) (EVar "outPath")) (EVar "p")) (EVar "texts")))))))
(DTypeSig false "edgeTexts" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "edgeTexts" ((PVar "p") (PVar "wasmFile")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (EVar "wasmFile"))) (ELam ((PVar "sourceForm")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "sourceForm") (EVar "b")))) (EApp (EApp (EVar "edgeBytesLoader") (EVar "p")) (EVar "wasmFile"))))))
(DTypeSig false "writeEdgeFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "writeEdgeFiles" ((PVar "root") (PVar "outPath") (PVar "_p") (PTuple (PVar "sourceForm") (PVar "bytesForm"))) (EBlock (DoLet false false (PVar "hostSrc") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "playground/medaka_host.mjs")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "hostSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the wasm host module at `")) (EApp (EVar "$core.display") (EVar "hostSrc"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "host")) () (EBlock (DoLet false false (PVar "base") (EApp (EVar "chopExt") (EVar "outPath"))) (DoExpr (EApp (EVar "firstWriteError") (EListLit (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".mjs"))) (EVar "sourceForm")) (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".bytes.mjs"))) (EVar "bytesForm")) (ETuple (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "outPath"))) (ELit (LString "medaka_host.mjs"))) (EVar "host")))))))))))
(DTypeSig false "couldNotWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "couldNotWrite" ((PVar "what") (PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "firstWriteError" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstWriteError" ((PList)) (EVar "None"))
(DFunDef false "firstWriteError" ((PCons (PTuple (PVar "path") (PVar "text")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "firstWriteError") (EVar "rest")))))
(DTypeSig false "clangOptFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangOptFlag" ((PLit LUnit)) (EBlock (DoLet false false (PVar "optFlagRaw") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_CLANG_OPT"))) (ELit (LString "-O2")))) (DoExpr (EIf (EBinOp "==" (EVar "optFlagRaw") (ELit (LString ""))) (ELit (LString "-O2")) (EVar "optFlagRaw")))))
(DData Public "BuildProfile" () ((variant "BuildNormal" (ConPos)) (variant "BuildProbe" (ConPos))) ())
(DTypeSig false "profileClang" (TyFun (TyCon "BuildProfile") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "profileClang" ((PCon "BuildNormal") (PVar "normalOpt") PWild) (ETuple (EVar "normalOpt") (EVar "True")))
(DFunDef false "profileClang" ((PCon "BuildProbe") PWild (PVar "probeOpt")) (EIf (EBinOp "||" (EBinOp "==" (EVar "probeOpt") (ELit (LString ""))) (EBinOp "==" (EVar "probeOpt") (ELit (LString "-O0")))) (ETuple (ELit (LString "-O0")) (EVar "False")) (ETuple (EVar "probeOpt") (EVar "True"))))
(DTypeSig false "resolveProfile" (TyFun (TyCon "BuildProfile") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool")))))
(DFunDef false "resolveProfile" ((PVar "profile")) (EApp (EApp (EApp (EVar "profileClang") (EVar "profile")) (EApp (EVar "clangOptFlag") (ELit LUnit))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_CLANG_OPT"))) (ELit (LString "")))))
(DData Private "LinkJob" () ((variant "LinkJob" (ConNamed (field "ljCc" (TyCon "String")) (field "ljRtC" (TyCon "String")) (field "ljLlPath" (TyCon "String")) (field "ljOut" (TyCon "String")) (field "ljInput" (TyCon "String")) (field "ljTmpDir" (TyCon "String")) (field "ljProfile" (TyCon "BuildProfile"))))) ())
(DTypeSig false "clangLink" (TyFun (TyCon "LinkJob") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "clangLink" ((PVar "job") (PVar "projRoot") (PVar "libs") (PVar "stampBuild")) (EBlock (DoLet false false (PVar "libErr") (EApp (EApp (EApp (EApp (EVar "foreignLibErr") (EFieldAccess (EVar "job") "ljCc")) (EFieldAccess (EVar "job") "ljTmpDir")) (EVar "projRoot")) (EVar "libs"))) (DoExpr (EIf (EBinOp "/=" (EVar "libErr") (ELit (LString ""))) (EApp (EVar "buildErr") (EVar "libErr")) (EMatch (EApp (EApp (EApp (EApp (EVar "provenanceObject") (EVar "stampBuild")) (EFieldAccess (EVar "job") "ljCc")) (EFieldAccess (EVar "job") "ljTmpDir")) (EVar "projRoot")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "Ok" (PVar "provObj")) () (EApp (EApp (EApp (EVar "clangLinkGo") (EVar "job")) (EApp (EVar "libLinkFlags") (EVar "libs"))) (EVar "provObj"))))))))
(DTypeSig false "libLinkFlags" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "libLinkFlags" ((PList)) (EListLit))
(DFunDef false "libLinkFlags" ((PCons (PTuple (PVar "name") (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "libLinkFlags") (EVar "rest"))))))
(DTypeSig false "foreignLibErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "foreignLibErr" (PWild PWild PWild (PList)) (ELit (LString "")))
(DFunDef false "foreignLibErr" ((PVar "cc") (PVar "tmpDir") (PVar "projRoot") (PVar "libs")) (EBlock (DoLet false false (PVar "probeC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ffi_lib_probe.c")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probeC")) (ELit (LString "int main(void) { return 0; }\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the foreign-library probe source"))) (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "foreignLibErrGo") (EVar "cc")) (EVar "tmpDir")) (EVar "projRoot")) (EVar "probeC")) (EVar "libs")))))))
(DTypeSig false "foreignLibErrGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "foreignLibErrGo" ((PVar "cc") (PVar "tmpDir") (PVar "projRoot") (PVar "probeC") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LString ""))) (clause ((PCons (PTuple (PVar "name") (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ffi_lib_probe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EBinOp "++" (EListLit (EVar "probeC") (ELit (LString "-o")) (EVar "probeOut")) (EApp (EVar "libLinkFlags") (EListLit (ETuple (EVar "name") (EVar "dir")))))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " to check the foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EApp (EApp (EApp (EVar "missingLibMsg") (EVar "projRoot")) (EVar "name")) (EVar "dir"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "missingLibMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "missingLibMsg" ((PVar "projRoot") (PVar "name") (PVar "dir")) (EBlock (DoLet false false (PVar "searched") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "the linker's default search path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString " or on the linker's default search path"))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "error [B-FFI-LIB-NOT-FOUND]: foreign library `")) (EVar "name") (ELit (LString "` not found in ")) (EVar "searched") (ELit (LString "; point the key `")) (EVar "name") (ELit (LString "` under [foreign-libraries] in ")) (EVar "projRoot") (ELit (LString "/medaka.toml")) (ELit (LString " at the directory holding it, such as `")) (EVar "name") (ELit (LString " = \"vendor/lib\"`")))))))
(DTypeSig false "provenanceObject" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "provenanceObject" ((PCon "False") PWild PWild PWild) (EApp (EVar "Ok") (ELit (LString ""))))
(DFunDef false "provenanceObject" ((PCon "True") (PVar "cc") (PVar "tmpDir") (PVar "projRoot")) (EBlock (DoLet false false (PVar "provC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.c")))) (DoLet false false (PVar "provO") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.o")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "provC")) (EApp (EVar "provenanceSource") (EVar "projRoot"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the build-provenance source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "clangOptFlag") (ELit LUnit)) (ELit (LString "-c"))) (EVar "gcSectionsCflags")) (EListLit (EVar "provC") (ELit (LString "-o")) (EVar "provO")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling the build-provenance stamp failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "provO")))))))))))
(DTypeSig false "provenanceSource" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "provenanceSource" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "fingerprint") (EApp (EVar "stampSafe") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (DoLet false false (PVar "commit") (EApp (EVar "stampSafe") (EApp (EVar "stampCommit") (EVar "projRoot")))) (DoLet false false (PVar "date") (EApp (EVar "stampSafe") (EApp (EVar "stampDate") (ELit LUnit)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "const char mdk_build_fingerprint_str[] = \"")) (EVar "fingerprint") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_commit_str[] = \"")) (EVar "commit") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_date_str[] = \"")) (EVar "date") (ELit (LString "\";\n")))))))
(DTypeSig false "stampSafe" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stampSafe" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "s")) (EApp (EApp (EVar "contains") (ELit (LString "\\"))) (EVar "s"))) (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "s"))) (ELit (LString "")) (EVar "s")))
(DTypeSig false "stampCommit" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampCommit" ((PVar "projRoot")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "rev-parse")) (ELit (LString "--short")) (ELit (LString "HEAD")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "short") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "short") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "short") (EApp (EVar "stampDirtySuffix") (EVar "projRoot"))))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "stampDirtySuffix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDirtySuffix" ((PVar "projRoot")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "status")) (ELit (LString "--porcelain")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString ""))) (ELit (LString "")) (ELit (LString "-dirty")))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "stampDate" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDate" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "date"))) (EListLit (ELit (LString "-u")) (ELit (LString "+%Y-%m-%d")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm PWild () (ELit (LString "")))))
(DTypeSig true "objCacheDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "objCacheDir" (PWild) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))))
(DTypeSig false "rtObjCacheKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "rtObjCacheKey" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "flagsPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "rtobj_flags")))) (DoLet false false (PVar "flagsText") (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "rtCflags"))) (ELit (LString "\n")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "flagsPath")) (EVar "flagsText")) (arm (PCon "Err" PWild) () (ELit (LString ""))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "header") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "medaka_abi.h")))) (DoLet false false (PVar "runtimeHeader") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "medaka_runtime.h")))) (DoLet false false (PVar "inputPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "rtobj_inputs")))) (DoLet false false (PVar "script") (EApp (EVar "stringConcat") (EListLit (ELit (LString "{ printf '%s\\n' \"$1\"; \"$1\" --version 2>/dev/null; ")) (ELit (LString "cat \"$2\" \"$3\" \"$4\" \"$5\"; } > \"$6\" || exit 1; ")) (ELit (LString "if command -v sha256sum >/dev/null 2>&1; then sha256sum \"$6\"; ")) (ELit (LString "elif command -v shasum >/dev/null 2>&1; then shasum -a 256 \"$6\"; ")) (ELit (LString "else exit 1; fi"))))) (DoLet false false (PVar "hashResult") (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "cc") (EVar "flagsPath") (EVar "rtC") (EVar "header") (EVar "runtimeHeader") (EVar "inputPath")))) (DoExpr (EMatch (EVar "hashResult") (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EMatch (EApp (EVar "words") (EVar "out")) (arm (PCons (PVar "key") PWild) () (EVar "key")) (arm (PList) () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))))))))
(DTypeSig false "cachedRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "cachedRtObj" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EApp (EVar "rtObjCacheKey") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "rtCflags")) (EVar "tmpDir"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "objPath") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "rt-")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".o"))))) (DoLet false false (PVar "hit") (EIf (EApp (EVar "fileExists") (EVar "objPath")) (EApp (EApp (EVar "rtObjUsable") (EVar "cc")) (EVar "objPath")) (EVar "False"))) (DoExpr (EIf (EVar "hit") (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"))) (EApp (EApp (EVar "runCommand") (ELit (LString "touch"))) (EListLit (EVar "objPath"))))) (DoExpr (EVar "objPath"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "populateRtObj") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "rtCflags")) (EVar "dir")) (EVar "objPath"))))))))))))
(DTypeSig false "rtObjUsable" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "rtObjUsable" ((PVar "cc") (PVar "objPath")) (EBlock (DoLet false false (PVar "script") (EApp (EVar "stringConcat") (EListLit (ELit (LString "n=$(\"$1\" -print-prog-name=llvm-nm 2>/dev/null)\n")) (ELit (LString "case \"$n\" in /*) [ -x \"$n\" ] || n=nm ;; *) n=nm ;; esac\n")) (ELit (LString "command -v \"$n\" >/dev/null 2>&1 || exit 0\n")) (ELit (LString "syms=$(\"$n\" \"$2\" 2>/dev/null) || exit 1\n")) (ELit (LString "printf '%s\\n' \"$syms\" | grep -qE ' T _?main$'\n"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "cc") (EVar "objPath"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DTypeSig false "populateRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))))
(DFunDef false "populateRtObj" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags") (PVar "dir") (PVar "objPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rtobj_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "tOut") PWild)) () (EBlock (DoLet false false (PVar "tmpObj") (EApp (EVar "trimAscii") (EVar "tOut"))) (DoExpr (EIf (EBinOp "==" (EVar "tmpObj") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "rtCflags")) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "tmpObj")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "tmpObj") (EVar "objPath"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoExpr (EApp (EVar "sweepStaleObjCacheEntries") (EVar "dir"))) (DoExpr (EVar "objPath")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed mv; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString ""))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed compile; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString "")))))))))))) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "sweepStaleObjCacheEntries" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleObjCacheEntries" ((PVar "dir")) (EBlock (DoLet false false (PVar "findArgs") (EListLit (EVar "dir") (ELit (LString "-maxdepth")) (ELit (LString "1")) (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "-name")) (ELit (LString "rt-*.o")) (ELit (LString "-mtime")) (ELit (LString "+30")) (ELit (LString "-delete")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig false "rtObjNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rtObjNote" ((PVar "rtObjEnv") (PVar "rtCached")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EBinOp "==" (EVar "rtCached") (EVar "rtObjEnv"))) (ELit (LString "MEDAKA_RT_OBJ (explicit)")) (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (ELit (LString "inline (no cache)")) (EBinOp "++" (EBinOp "++" (ELit (LString "cache ")) (EApp (EVar "$core.display") (EVar "rtCached"))) (ELit (LString ""))))))
(DTypeSig false "clangLinkGo" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "clangLinkGo" ((PVar "job") (PVar "libFlags") (PVar "provObj")) (EApp (EApp (EApp (EApp (EApp (EVar "clangLinkTimed") (EVar "job")) (EVar "libFlags")) (EVar "provObj")) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "clangLinkTimed" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "clangLinkTimed" ((PVar "job") (PVar "libFlags") (PVar "provObj") (PVar "perfOn") (PVar "tLink0")) (EBlock (DoLet false false (PVar "cc") (EFieldAccess (EVar "job") "ljCc")) (DoLet false false (PVar "rtC") (EFieldAccess (EVar "job") "ljRtC")) (DoLet false false (PVar "llPath") (EFieldAccess (EVar "job") "ljLlPath")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "job") "ljOut")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "job") "ljInput")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "job") "ljTmpDir")) (DoExpr (EMatch (EApp (EApp (EVar "detectGC") (EVar "cc")) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "gcLibs"))) () (EBlock (DoLet false false (PVar "tGcProbe") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "gc-probe"))) (EBinOp "-" (EVar "tGcProbe") (EVar "tLink0"))) (EVar "cc"))) (DoLet false false (PTuple (PVar "optFlag") (PVar "ltoAllowed")) (EApp (EVar "resolveProfile") (EFieldAccess (EVar "job") "ljProfile"))) (DoLet false false (PVar "lto") (EIf (EVar "ltoAllowed") (EApp (EVar "detectLto") (EVar "cc")) (EVar "None"))) (DoLet false false (PVar "rtObjEnv") (EIf (EVar "ltoAllowed") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_RT_OBJ"))) (ELit (LString ""))) (ELit (LString "")))) (DoLet false false (PVar "rtCached") (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "rtObjEnv"))) (EVar "rtObjEnv") (EApp (EApp (EApp (EApp (EApp (EVar "cachedRtObj") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EBinOp "++" (EVar "gcCflags") (EApp (EVar "ltoCflags") (EVar "lto")))) (EVar "tmpDir")))) (DoLet false false (PVar "rtInput") (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (EVar "rtC") (EVar "rtCached"))) (DoLet false false (PVar "tRtObj") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "rt-obj"))) (EBinOp "-" (EVar "tRtObj") (EVar "tGcProbe"))) (EApp (EApp (EVar "rtObjNote") (EVar "rtObjEnv")) (EVar "rtCached")))) (DoLet false false (PVar "preludeObj") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoLet false false (PVar "runtimeInputs") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "archiveRuntimeUnit") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "gcCflags")) (EVar "tmpDir")) (ELit (LString "process")))) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "archiveRuntimeUnit") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "gcCflags")) (EVar "tmpDir")) (ELit (LString "stdio")))) (ELam ((PVar "stdio")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "linkVmRuntime") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags"))) (EApp (EVar "objCacheDir") (ELit LUnit))) (EVar "tmpDir"))) (ELam ((PVar "vm")) (EApp (EVar "Ok") (EBinOp "::" (EVar "process") (EBinOp "::" (EVar "stdio") (EVar "vm"))))))))))) (DoLet false true (PVar "objInputs") (ELam ((PVar "runtimes")) (EIf (EBinOp "==" (EVar "preludeObj") (ELit (LString ""))) (EBinOp "++" (EListLit (EVar "llPath") (EVar "rtInput")) (EVar "runtimes")) (EBinOp "++" (EListLit (EVar "llPath") (EVar "preludeObj") (EVar "rtInput")) (EVar "runtimes"))))) (DoLet false true (PVar "linkInputs") (ELam ((PVar "process")) (EIf (EBinOp "==" (EVar "provObj") (ELit (LString ""))) (EApp (EVar "objInputs") (EVar "process")) (EBinOp "++" (EApp (EVar "objInputs") (EVar "process")) (EListLit (EVar "provObj")))))) (DoLet false false (PVar "sectionsLink") (EApp (EVar "gcSectionsLinkFlag") (ELit LUnit))) (DoLet false false (PVar "argsWith") (ELam ((PVar "process") (PVar "libs")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EApp (EVar "ltoLinkFlags") (EVar "lto"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "linkInputs") (EVar "process"))) (EVar "libFlags")) (EVar "libs")) (EListLit (EVar "sectionsLink") (ELit (LString "-lm")) (ELit (LString "-o")) (EVar "outPath"))))) (DoLet false false (PVar "ccRes") (EApp (EApp (EVar "$core.andThen") (EVar "runtimeInputs")) (ELam ((PVar "process")) (EApp (EApp (EApp (EVar "linkWithGcFallback") (EVar "cc")) (EApp (EVar "argsWith") (EVar "process"))) (EVar "gcLibs"))))) (DoLet false false (PVar "tClang") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "clang"))) (EBinOp "-" (EVar "tClang") (EVar "tRtObj"))) (EVar "inputAbs"))) (DoExpr (EMatch (EVar "ccRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: linking ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "buildOk") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))
(DTypeSig false "archiveRuntimeUnit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "archiveRuntimeUnit" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "gcCflags") (PVar "tmpDir") (PVar "unit")) (EBlock (DoLet false false (PVar "unitC") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "rtC"))) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".c"))))) (DoLet false false (PVar "unitObj") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".o"))))) (DoLet false false (PVar "unitLib") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".a"))))) (DoLet false false (PVar "args") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EListLit (ELit (LString "-c")) (EVar "unitC") (ELit (LString "-o")) (EVar "unitObj")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "args"))) (ELam (PWild) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EListLit (ELit (LString "rcs")) (EVar "unitLib") (EVar "unitObj"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "unitLib"))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "unitObj")))))))))
(DTypeSig false "linkWithGcFallback" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "linkWithGcFallback" ((PVar "cc") (PVar "argsWith") (PVar "gcLibs")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "gcLibs"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "shared") (EApp (EVar "gcSharedLibs") (EVar "gcLibs"))) (DoExpr (EIf (EBinOp "==" (EVar "shared") (EVar "gcLibs")) (EApp (EVar "Err") (EVar "e")) (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "shared")))))))))
(DTypeSig false "preludeObjOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "preludeObjOf" (PWild) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_PRELUDE_OBJ"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "p") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "p"))) (EVar "p") (ELit (LString ""))))))
(DTypeSig false "withEmitHalf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withEmitHalf" ((PVar "half") (PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMIT_HALF=")) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))
(DTypeSig false "withStrictEmit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withStrictEmit" ((PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_STRICT=1")) (EVar "prog")) (EVar "args"))))
(DTypeSig false "withPreludeCompiler" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withPreludeCompiler" ((PVar "prog") (PVar "args")) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (ETuple (EVar "prog") (EVar "args"))) (arm (PVar "id") () (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "preludeCompilerEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig false "runEmitterFor" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "BuildOptions") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "runEmitterFor" ((PVar "frontGate") (PVar "options") (PVar "diagPath") (PVar "prog") (PVar "args")) (EBlock (DoLet false false (PVar "profileSet") (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "p")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "targetProfileEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "siblingSet") (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "Some" (PVar "real")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingTargetEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit (ELit (LString "-u")) (EVar "siblingTargetEnv"))))) (DoLet false false (PVar "ackPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELit (LString "gate.ack")))) (DoLet false false (PVar "gateSet") (EMatch (EVar "frontGate") (arm (PCon "Some" (PVar "ask")) () (EApp (EApp (EApp (EVar "gateAssignments") (EVar "ask")) (EVar "diagPath")) (EVar "ackPath"))) (arm (PCon "None") () (EVar "noGateAssignments")))) (DoLet false false (PVar "res") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "siblingSet") (EVar "profileSet")) (EVar "gateSet")) (EListLit (EVar "prog"))) (EVar "args")))) (DoExpr (EMatch (ETuple (EVar "frontGate") (EVar "res")) (arm (PTuple (PCon "Some" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EIf (EApp (EVar "fileExists") (EVar "ackPath")) (EVar "res") (EApp (EVar "Err") (ELit (LString "emitter did not run the front-end gate; rebuild it with `make medaka`"))))) (arm PWild () (EVar "res"))))))
(DTypeSig true "emitPreludeObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "emitPreludeObj" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath")) (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the prelude compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "emitPreludeObjIn") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "outObjPath")) (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))))
(DTypeSig false "emitPreludeObjIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "emitPreludeObjIn" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath") (PVar "tmpDir")) (EMatch (EApp (EApp (EVar "detectGC") (EVar "cc")) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "stubPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude_entry.mdk")))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude.ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "stubPath")) (ELit (LString "main = ()\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the prelude-object entry stub"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "emitArgsBase") (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk"))) (EVar "stubPath") (EVar "tmpDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (DoLet false false (PVar "emitter2") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EVar "medaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "prelude"))) (EVar "emitProg0")) (EVar "emitArgs0"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoExpr (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed emitting the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EVar "ir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "prelude IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EListLit (ELit (LString "-c")) (EVar "llPath") (ELit (LString "-o")) (EVar "outObjPath")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: clang failed compiling the prelude object\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "None")) (EVar "emitErr")) (EListLit)) (EApp (EVar "buildOk") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled prelude object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString "")))))))))))))))))))))))))))))
(DTypeSig true "emitRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObj" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EIf (EApp (EVar "not") (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "emitRtObjGo") (EVar "cc")) (EVar "root")) (EVar "outObjPath"))))))
(DTypeSig false "emitRtObjGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObjGo" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the runtime compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EMatch (EApp (EApp (EVar "detectGC") (EVar "cc")) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "ltoCflags") (EApp (EVar "detectLto") (EVar "cc")))) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "outObjPath")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling runtime object failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "buildOk") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled runtime object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "joinNl" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("string") ((mem "words" false) (mem "contains" false) (mem "startsWith" false) (mem "endsWith" false) (mem "split" false) (mem "trimAscii" false) (mem "lines" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false) (mem "registerPreludeDecls" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "reserveBinderOrdinals" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "KeyGate" false) (mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "InterfaceSection" false) (mem "readInterfaceGated" false) (mem "readInterfaceKey" false) (mem "cacheOfSections" false) (mem "interfaceFormatVersion" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" false) (mem "interfaceKeyOf" false) (mem "keysMatch" false) (mem "seedPreludeInterface" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "elabKeyOf" false) (mem "readElabFileGated" false) (mem "readElabKeyGated" false) (mem "relocDecls" false) (mem "seedPreludeElab" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "PreludeDecls" true) (mem "PreludeTree" true) (mem "acceptedDeclsBody" false) (mem "declsKeyOf" false) (mem "readDeclsFramedGated" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "linkVmRuntime" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "entrySearchRoots" false) (mem "findProjectRootOrSelf" false) (mem "loadErrorMessage" false) (mem "packageFaultsOf" false) (mem "readDeps" false) (mem "readForeignLibs" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "cacheRootOf" false) (mem "chopExt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "parse_cache") ((mem "notePreludeParse" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectedProfile" false) (mem "profileName" false) (mem "targetProfileEnv" false))))
(DUse false (UseGroup ("backend" "wasm_loader") ((mem "edgeLoader" false) (mem "edgeBytesLoader" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false) (mem "gateAssignments" false) (mem "noGateAssignments" false) (mem "readDiagJson" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "emitDiagExitCode" false) (mem "siblingTargetEnv" false) (mem "mkDiag" false) (mem "parseErrDiag" false) (mem "ppDiag" false) (mem "ppDiagCliSrc" false))))
(DData Public "BuildReport" () ((variant "BuildReport" (ConNamed (field "status" (TyCon "String")) (field "keptIr" (TyApp (TyCon "Option") (TyCon "String"))) (field "emitterStderr" (TyCon "String")) (field "notes" (TyApp (TyCon "List") (TyCon "Diag"))) (field "diagEnvelope" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "buildOk" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildOk" ((PVar "status")) (EApp (EVar "Ok") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DTypeSig true "buildErr" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildErr" ((PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DData Public "BuildTarget" () ((variant "TNative" (ConPos)) (variant "TWasm" (ConPos))) ())
(DTypeSig false "withBuildNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DTypeSig false "withEnvelopeOk" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withEnvelopeOk" ((PVar "env") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "diagEnvelope" (EVar "env"))))))
(DFunDef false "withEnvelopeOk" (PWild (PVar "err")) (EVar "err"))
(DTypeSig false "refusedWith" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "refusedWith" ((PVar "env") (PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "env"))))))
(DTypeSig false "askedEnvelope" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "askedEnvelope" ((PCon "Some" (PVar "ask")) (PVar "path")) (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "readDiagJson") (EVar "path")) (EVar "None")))
(DFunDef false "askedEnvelope" ((PCon "None") PWild) (EVar "None"))
(DTypeSig true "ppBuildReport" (TyFun (TyCon "BuildReport") (TyCon "String")))
(DFunDef false "ppBuildReport" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "r") "status") (EMatch (EFieldAccess (EVar "r") "keptIr") (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (ELit (LString "\nkept IR: ")) (EVar "p"))) (arm (PCon "None") () (ELit (LString ""))))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "ppDiag") (EVar "d"))))) (EFieldAccess (EVar "r") "notes")))) (EIf (EBinOp "==" (EApp (EVar "stringLength") (EFieldAccess (EVar "r") "emitterStderr")) (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (ELit (LString "\n")) (EFieldAccess (EVar "r") "emitterStderr")))))
(DTypeSig true "envOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "envOr" ((PVar "name") (PVar "dflt")) (EMatch (EApp (EVar "getEnv") (EVar "name")) (arm (PCon "Some" (PVar "v")) () (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (EVar "dflt") (EVar "v"))) (arm (PCon "None") () (EVar "dflt"))))
(DTypeSig true "exeDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "exeDir" ((PLit LUnit)) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "defaultMedakaRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaRoot" ((PLit LUnit)) (EApp (EVar "exeDir") (ELit LUnit)))
(DTypeSig true "defaultMedakaEmitter" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaEmitter" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "exeDir") (ELit LUnit))) (ELit (LString "medaka_emitter"))))
(DTypeSig true "readPreludeFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeFile" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EVar "validatedPrelude") (EVar "path")) (EVar "src")))))
(DTypeSig false "readPreludeText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeText" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the stdlib prelude at `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src")))))
(DTypeSig false "validatedPrelude" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "validatedPrelude" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "pe")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path")) (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "pe"))))) (ELit (LString "\n  (while loading the implicit prelude)"))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoExpr (EApp (EApp (EVar "notePreludeParse") (EVar "src")) (EVar "decls"))) (DoExpr (EApp (EVar "Ok") (EVar "src")))))))
(DTypeSig true "readPreludeSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs")))))
(DFunDef false "readPreludeSources" ((PVar "stdlibDir")) (EApp (EApp (EVar "readPreludeSourcesAs") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")))
(DTypeSig false "readPreludeSourcesAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs"))))))
(DFunDef false "readPreludeSourcesAs" ((PVar "compiler") (PVar "stdlibDir")) (EBlock (DoLet false false (PVar "rtPath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "runtime.mdk")))) (DoLet false false (PVar "corePath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "core.mdk")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "rtPath"))) (ELam ((PVar "rsrc")) (EMatch (EApp (EVar "readPreludeText") (EVar "corePath")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "csrc")) () (EBlock (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) ((fa "pnCompiler" (EVar "compiler"))))) (DoExpr (EIf (EApp (EVar "takePreludeDecls") (EVar "inputs")) (EApp (EVar "Ok") (EVar "inputs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "corePath")) (EVar "csrc"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "inputs"))))))))))))))))
(DData Public "FileVerdict" () ((variant "FileLoaded" (ConPos)) (variant "FileMissing" (ConPos)) (variant "FileStale" (ConPos (TyCon "String"))) (variant "FileDisabled" (ConPos))) ())
(DData Public "SideFile" () ((variant "InterfaceFile" (ConPos)) (variant "TreesFile" (ConPos)) (variant "DeclsFile" (ConPos))) ())
(DData Public "PreludeInputs" () ((variant "PreludeInputs" (ConNamed (field "pnStdlibDir" (TyCon "String")) (field "pnRuntimeSrc" (TyCon "String")) (field "pnCoreSrc" (TyCon "String")) (field "pnCompiler" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "PreludeInputs")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$a0")) (rf "pnRuntimeSrc" (PVar "$der$a1")) (rf "pnCoreSrc" (PVar "$der$a2")) (rf "pnCompiler" (PVar "$der$a3"))) false) (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "$der$b0")) (rf "pnRuntimeSrc" (PVar "$der$b1")) (rf "pnCoreSrc" (PVar "$der$b2")) (rf "pnCompiler" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DTypeSig false "preludeSourceHashesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "preludeSourceHashesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeSourceHash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeSourceHash" ((PVar "src")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "src")) (EUnOp "!" (EVar "preludeSourceHashesRef"))) (arm (PCon "Some" (PVar "h")) () (EVar "h")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "h") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeSourceHashesRef")) (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "src") (EVar "h")) (EUnOp "!" (EVar "preludeSourceHashesRef")))))) (DoExpr (EVar "h"))))))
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
(DTypeSig false "verdictOfFile" (TyFun (TyCon "String") (TyFun (TyCon "FileVerdict") (TyFun (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")) (TyFun (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyVar "a")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "verdictOfFile" ((PVar "file") (PVar "absent") (PVar "keyOf") (PVar "read") (PVar "inputs")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EVar "file"))) (arm (PCon "Err" PWild) () (ETuple (EVar "absent") (EVar "None"))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "read") (EApp (EApp (EVar "freshKey") (EApp (EVar "keyOf") (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))) (EVar "inputs"))) (EVar "text")) (arm (PCon "Err" (PVar "fault")) () (ETuple (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))) (EVar "None"))) (arm (PCon "Ok" (PVar "value")) () (ETuple (EVar "FileLoaded") (EApp (EVar "Some") (EVar "value"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "freshKey" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeInputs") (TyCon "KeyGate"))))
(DFunDef false "freshKey" ((PVar "expected") (PVar "inputs") (PVar "key")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "compiler"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EVar "expected")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "readPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "readPreludeInterface" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EVar "interfaceSections") (EVar "inputs"))))
(DTypeSig false "interfaceSections" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "InterfaceSection")))))))
(DFunDef false "interfaceSections" ((PVar "inputs")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdki"))) (EVar "FileMissing")) (ELam ((PVar "key")) (EVar "key"))) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fr")) (EFieldAccess (EApp (EVar "fst") (EVar "fr")) "ifSections"))) (EApp (EApp (EVar "readInterfaceGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")))
(DTypeSig false "preludeVerdictRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeVerdictRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeInterface" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeInterface" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeVerdictRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "sections")) (EApp (EVar "interfaceSections") (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "sections") (arm (PCon "Some" (PVar "found")) () (EApp (EApp (EVar "seedPreludeInterface") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EApp (EVar "cacheOfSections") (EVar "found")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeVerdictRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "staleLine" (TyFun (TyCon "SideFile") (TyFun (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "staleLine" ((PCon "InterfaceFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude interface stale: checking stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "TreesFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude trees stale: elaborating stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" ((PCon "DeclsFile") (PCon "FileStale" (PVar "component"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "prelude decls stale: parsing stdlib/core.mdk (")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString ")")))))
(DFunDef false "staleLine" (PWild PWild) (EVar "None"))
(DTypeSig true "lastPreludeStaleLine" (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastPreludeStaleLine" (PWild) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "preludeVerdictRef"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "verdict")) () (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))))))
(DTypeSig false "readPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readPreludeDecls" ((PVar "inputs")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_INTERFACE"))) (ELit (LString ""))) (ELit (LString ""))) (ETuple (EVar "FileDisabled") (EVar "None")) (EIf (EApp (EVar "not") (EApp (EVar "interfaceHeaderFresh") (EVar "inputs"))) (ETuple (EVar "FileMissing") (EVar "None")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdkd"))) (EApp (EVar "FileStale") (ELit (LString "missing")))) (EVar "declsKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "readDeclsFramedGated") (EVar "gate")) (EVar "text"))))) (EVar "inputs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "interfaceHeaderFresh" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "interfaceHeaderFresh" ((PVar "inputs")) (EIf (EBinOp "==" (EFieldAccess (EVar "inputs") "pnCompiler") (ELit (LString ""))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "inputs") "pnStdlibDir")) (ELit (LString "core.mdki")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "readInterfaceKey") (EVar "text")) (arm (PCon "Ok" (PVar "key")) () (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "key") "ikCompiler") (ELit (LString ""))) (EApp (EVar "isNone") (EApp (EApp (EVar "keysMatch") (EVar "key")) (EApp (EApp (EVar "preludeInterfaceKey") (ELit (LString "core.mdk"))) (EVar "inputs")))))) (arm (PCon "Err" PWild) () (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeDeclsRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "takePreludeDecls" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "takePreludeDecls" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PCon "FileLoaded"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "True")) (arm (PCon "Some" (PTuple (PVar "seen") PWild)) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "False")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "covered")) (EApp (EVar "readPreludeDecls") (EVar "inputs"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EMatch (EVar "covered") (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EApp (EVar "holdPreludeDecls") (EVar "inputs")) (EVar "body"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EVar "False"))))))))
(DTypeSig false "holdPreludeDecls" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "holdPreludeDecls" ((PVar "inputs") (PVar "covered")) (EBlock (DoLet false false (PVar "decoded") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "value") (ELam (PWild) (EMatch (EFieldAccess (EVar "decoded") "value") (arm (PCon "Some" (PVar "pd")) () (EVar "pd")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "pd") (EMatch (EApp (EVar "acceptedDeclsBody") (EVar "covered")) (arm (PCon "Ok" (PVar "v")) () (EApp (EVar "Some") (EVar "v"))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EApp (EVar "FileStale") (EApp (EVar "faultComponent") (EVar "fault"))))))) (DoExpr (EVar "None")))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "decoded")) (EApp (EVar "Some") (EVar "pd")))) (DoExpr (EVar "pd"))))))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdRuntime"))) (EVar "value"))) (DoExpr (EApp (EApp (EApp (EVar "registerPreludeTree") (EFieldAccess (EVar "inputs") "pnCoreSrc")) (ELam ((PVar "pd")) (EFieldAccess (EVar "pd") "pdCore"))) (EVar "value")))))
(DTypeSig false "registerPreludeTree" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PreludeDecls") (TyCon "PreludeTree")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "PreludeDecls"))) (TyCon "Unit")))))
(DFunDef false "registerPreludeTree" ((PVar "src") (PVar "pick") (PVar "value")) (EApp (EApp (EVar "registerPreludeDecls") (EVar "src")) (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pd")) (EApp (EVar "placed") (EApp (EVar "pick") (EVar "pd"))))) (EApp (EVar "value") (ELit LUnit))))))
(DTypeSig false "placed" (TyFun (TyCon "PreludeTree") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "placed" ((PVar "tree")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "reserveBinderOrdinals") (EFieldAccess (EVar "tree") "ptBinders"))) (DoExpr (EIf (EBinOp "==" (EVar "first") (EFieldAccess (EVar "tree") "ptBase")) (EFieldAccess (EVar "tree") "ptDecls") (EApp (EApp (EVar "relocDecls") (EBinOp "-" (EVar "first") (EFieldAccess (EVar "tree") "ptBase"))) (EFieldAccess (EVar "tree") "ptDecls"))))))
(DTypeSig true "preludeDeclsVerdict" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "preludeDeclsVerdict" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeDeclsRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EApp (EVar "fst") (EApp (EVar "readPreludeDecls") (EVar "inputs"))))))
(DTypeSig true "reportStaleLine" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportStaleLine" (PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "reportStaleLine" ((PVar "stop") (PVar "staging") (PCon "Some" (PVar "msg"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "stop") (EVar "msg")) (EIf (EVar "otherwise") (EMatch (EVar "staging") (arm (PCon "Some" (PVar "stage")) () (EApp (EVar "stage") (EVar "msg"))) (arm (PCon "None") () (EApp (EVar "ePutStrLn") (EVar "msg")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "preludeCompilerEnv" (TyCon "String"))
(DFunDef false "preludeCompilerEnv" () (ELit (LString "MEDAKA_PRELUDE_COMPILER")))
(DTypeSig false "readPreludeTrees" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab")))))))
(DFunDef false "readPreludeTrees" ((PVar "decode") (PVar "inputs")) (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOfFile") (ELit (LString "core.mdke"))) (EVar "FileMissing")) (EVar "elabKeyOf")) (ELam ((PVar "gate") (PVar "text")) (EIf (EVar "decode") (EApp (EApp (EMethodRef "map") (ELam ((PVar "kv")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "kv"))))) (EApp (EApp (EVar "readElabFileGated") (EVar "gate")) (EVar "text"))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EApp (EApp (EVar "readElabKeyGated") (EVar "gate")) (EVar "text")))))) (EVar "inputs"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EVar "None")) (EVar "value"))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "FileLoaded") () (EApp (EApp (EApp (EVar "withInterface") (EVar "decode")) (EVar "inputs")) (EVar "held"))) (arm PWild () (ETuple (EVar "verdict") (EVar "None")))))))
(DTypeSig false "withInterface" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "PreludeElab")) (TyEffect ("IO") None (TyTuple (TyCon "FileVerdict") (TyApp (TyCon "Option") (TyCon "PreludeElab"))))))))
(DFunDef false "withInterface" ((PVar "decode") (PVar "inputs") (PVar "value")) (EMatch (EIf (EVar "decode") (EApp (EVar "loadPreludeInterface") (EVar "inputs")) (EApp (EVar "readPreludeInterface") (EVar "inputs"))) (arm (PCon "FileLoaded") () (ETuple (EVar "FileLoaded") (EVar "value"))) (arm (PCon "FileMissing") () (ETuple (EApp (EVar "FileStale") (ELit (LString "interface"))) (EVar "None"))) (arm (PCon "FileStale" (PVar "component")) () (ETuple (EApp (EVar "FileStale") (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "component"))) (ELit (LString "")))) (EVar "None"))) (arm (PCon "FileDisabled") () (ETuple (EVar "FileDisabled") (EVar "None")))))
(DTypeSig false "preludeTreesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PreludeInputs") (TyCon "FileVerdict")))))
(DFunDef false "preludeTreesRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "loadPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "loadPreludeElab" ((PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "seen") (PVar "verdict"))) ((GBool (EBinOp "==" (EVar "seen") (EVar "inputs")))) (EVar "verdict")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "verdict") (PVar "value")) (EApp (EApp (EVar "readPreludeTrees") (EVar "True")) (EVar "inputs"))) (DoLet false false PWild (EMatch (EVar "value") (arm (PCon "Some" (PVar "pe")) () (EApp (EApp (EVar "seedPreludeElab") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (EVar "pe"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeTreesRef")) (EApp (EVar "Some") (ETuple (EVar "inputs") (EVar "verdict"))))) (DoExpr (EVar "verdict"))))))
(DTypeSig true "treesLoaded" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "treesLoaded" ((PLit LUnit)) (EApp (EVar "isSome") (EUnOp "!" (EVar "preludeTreesRef"))))
(DTypeSig true "withHeldPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "withHeldPrelude" ((PVar "coreDecls") (PVar "inputs")) (EMatch (EUnOp "!" (EVar "preludeTreesRef")) (arm (PCon "Some" (PTuple (PVar "held") PWild)) () (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "coreDecls")) (EApp (EMethodRef "length") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "held") "pnCoreSrc")))) (EApp (EApp (EVar "keyedInputs") (EApp (EApp (EVar "preludeGeneration") (EFieldAccess (EVar "held") "pnRuntimeSrc")) (EFieldAccess (EVar "held") "pnCoreSrc"))) (EVar "inputs")) (EVar "inputs"))) (arm (PCon "None") () (EVar "inputs"))))
(DTypeSig false "keyedInputs" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs"))))
(DFunDef false "keyedInputs" ((PVar "key") (PVar "inputs")) (ERecordUpdate (EVar "inputs") ((fa "diPreludeKey" (EApp (EVar "Some") (EVar "key"))))))
(DTypeSig true "checkPreludeElab" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "FileVerdict"))))
(DFunDef false "checkPreludeElab" ((PVar "inputs")) (EApp (EVar "fst") (EApp (EApp (EVar "readPreludeTrees") (EVar "False")) (EVar "inputs"))))
(DTypeSig false "stripTrailingUnit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripTrailingUnit" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")) (ELit (LString "()\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "makeTempDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeTempDir" (PWild) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "scratchCandidatesFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))) (DoExpr (EMatch (EApp (EVar "firstScratchDir") (EVar "candidates")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "e"))))))))
(DTypeSig false "firstScratchDir" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "firstScratchDir" ((PList)) (EApp (EVar "Err") (ELit (LString "no scratch directory candidate"))))
(DFunDef false "firstScratchDir" ((PList (PVar "root"))) (EApp (EVar "makeScratchIn") (EVar "root")))
(DFunDef false "firstScratchDir" ((PCons (PVar "root") (PVar "rest"))) (EMatch (EApp (EVar "makeScratchIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "firstScratchDir") (EVar "rest")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e2")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "e2"))) (ELit (LString "")))))))))
(DTypeSig false "makeScratchIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeScratchIn" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }")) (ELit (LString "sh")) (EVar "root"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka_build_XXXXXX")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "out") PWild) () (ELet false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "mktemp -d printed no path"))) (EApp (EVar "Ok") (EVar "dir"))))))))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err"))))))
(DTypeSig true "defaultScratchRoot" (TyCon "String"))
(DFunDef false "defaultScratchRoot" () (ELit (LString "/var/tmp/medaka-scratch")))
(DTypeSig false "isTmpRoot" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTmpRoot" ((PVar "dir")) (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString "/tmp"))) (EBinOp "==" (EVar "dir") (ELit (LString "/tmp/")))))
(DTypeSig false "isExplicitScratch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isExplicitScratch" ((PVar "tmpdir")) (EBinOp "&&" (EBinOp "/=" (EVar "tmpdir") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isTmpRoot") (EVar "tmpdir")))))
(DTypeSig false "scratchCandidatesFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scratchCandidatesFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir")) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig true "scratchProjectManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "scratchProjectManifest" ((PVar "projectName") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "canonicalOrSelf") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "dirOf") (EVar "target"))))) (DoExpr (EApp (EApp (EVar "scratchManifestText") (EVar "projectName")) (EApp (EVar "readDeps") (EVar "root"))))))
(DTypeSig true "scratchProbeManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ScratchManifestError")) (TyCon "String")))))))
(DFunDef false "scratchProbeManifest" ((PVar "projectName") (PVar "target") (PVar "runtimeDepName")) (EBlock (DoLet false false (PVar "targetRoot") (EApp (EVar "canonicalOrSelf") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "dirOf") (EVar "target"))))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EVar "targetRoot"))) (DoLet false false (PVar "medakaRoot") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))) (DoLet false false (PVar "stdlib") (EApp (EApp (EVar "joinPath") (EVar "medakaRoot")) (ELit (LString "stdlib")))) (DoExpr (EIf (EApp (EApp (EVar "scratchDepExists") (EVar "runtimeDepName")) (EVar "deps")) (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: target dependency name ")) (EVar "runtimeDepName")) (ELit (LString " is already declared"))))) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlib")) (EVar "target"))) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EApp (EVar "loadErrorMessage") (EVar "fault"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EVar "scratchManifestText") (EVar "projectName")) (EBinOp "++" (EVar "deps") (EListLit (ETuple (EVar "runtimeDepName") (EVar "stdlib"))))))))))))
(DData Public "ScratchManifestError" () ((variant "TargetPackages" (ConPos (TyCon "String"))) (variant "ScratchFailure" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ScratchManifestError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TargetPackages" (PVar "$der$a0")) (PCon "TargetPackages" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ScratchFailure" (PVar "$der$a0")) (PCon "ScratchFailure" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScratchManifestError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TargetPackages" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TargetPackages ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ScratchFailure" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ScratchFailure ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "scratchDepExists" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "scratchDepExists" (PWild (PList)) (EVar "False"))
(DFunDef false "scratchDepExists" ((PVar "wanted") (PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "scratchDepExists") (EVar "wanted")) (EVar "rest"))))
(DTypeSig false "scratchManifestText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "scratchManifestText" ((PVar "projectName") (PVar "deps")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[project]\nname = \"")) (EVar "projectName") (ELit (LString "\"\n")) (EApp (EVar "renderScratchDeps") (EVar "deps")))))
(DTypeSig false "renderScratchDeps" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "renderScratchDeps" ((PList)) (ELit (LString "")))
(DFunDef false "renderScratchDeps" ((PVar "deps")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\n[dependencies]\n")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "renderScratchDep")) (EVar "deps"))) (ELit (LString "\n")))))
(DTypeSig false "renderScratchDep" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderScratchDep" ((PTuple (PVar "name") (PVar "path"))) (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString " = \"")) (EVar "path") (ELit (LString "\"")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "unlinking staged scratch files at teardown; a leftover file is swept by the next build's startup sweep"))) (EApp (EVar "removeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "n"))))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))
(DTypeSig true "cleanupTempDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "cleanupTempDir" ((PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "entries")) () (EBlock (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the emptied scratch dir at teardown; a leftover dir is swept by the next build's startup sweep"))) (EApp (EVar "removeDir") (EVar "dir"))))))))
(DTypeSig false "sweepStaleTempDirs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleTempDirs" (PWild) (EApp (EVar "sweepEachRoot") (EApp (EApp (EVar "sweepRootsFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))))
(DTypeSig false "sweepRootsFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sweepRootsFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir") (ELit (LString "/tmp"))) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig false "sweepEachRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachRoot" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachRoot" ((PCons (PVar "r") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "sweepRoot") (EVar "r"))) (DoExpr (EApp (EVar "sweepEachRoot") (EVar "rest")))))
(DTypeSig false "sweepRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepRoot" ((PVar "root")) (EBlock (DoLet false false (PVar "findArgs") (EListLit (ELit (LString "-H")) (EVar "root") (ELit (LString "-mindepth")) (ELit (LString "1")) (ELit (LString "-maxdepth")) (ELit (LString "1")) (ELit (LString "-type")) (ELit (LString "d")) (ELit (LString "-name")) (ELit (LString "medaka_build_*")) (ELit (LString "-mmin")) (ELit (LString "+360")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "sweepEachStale") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "out"))))) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig false "sweepEachStale" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachStale" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachStale" ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "cleanupTempDir") (EVar "d"))) (DoExpr (EApp (EVar "sweepEachStale") (EVar "rest")))))
(DTypeSig false "detectGC" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGC" ((PVar "cc") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "gcPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_PREFIX"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "/=" (EVar "gcPrefix") (ELit (LString ""))) (EApp (EVar "detectGCPrefix") (EVar "gcPrefix")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--exists")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "cflags") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--cflags")) (ELit (LString "bdw-gc"))))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--variable=libdir")) (ELit (LString "bdw-gc")))))) (DoLet false false (PVar "libs") (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--libs")) (ELit (LString "bdw-gc"))))) (EApp (EApp (EVar "gcStaticLibs") (EVar "archive")) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--static")) (ELit (LString "--libs")) (ELit (LString "bdw-gc")))))))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "words") (EVar "cflags")) (EVar "libs")))))) (arm PWild () (EApp (EApp (EVar "detectGCBrew") (EVar "cc")) (EVar "tmpDir"))))))))
(DTypeSig false "gcArchiveIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "gcArchiveIn" ((PVar "libDir")) (EBlock (DoLet false false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "libDir")) (ELit (LString "libgc.a")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "libDir") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "archive"))) (EVar "archive") (ELit (LString ""))))))
(DTypeSig false "gcStaticLibs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gcStaticLibs" ((PVar "archive") (PVar "libs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "-lgc"))) (EVar "archive") (EVar "t")))) (EVar "libs")))
(DTypeSig false "gcSharedLibs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gcSharedLibs" ((PVar "libs")) (EApp (EApp (EDictApp "flatMap") (EVar "gcSharedFlag")) (EVar "libs")))
(DTypeSig false "gcSharedFlag" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gcSharedFlag" ((PVar "t")) (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString "libgc.a"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/libgc.a"))) (EVar "t"))) (EListLit (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "dirOf") (EVar "t"))) (ELit (LString "-lgc"))) (EListLit (EVar "t"))))
(DTypeSig false "gcPrefixLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gcPrefixLibs" ((PVar "prefix")) (EBlock (DoLet false false (PVar "libDir") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "lib")))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EVar "libDir"))) (DoExpr (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EListLit (EBinOp "++" (ELit (LString "-L")) (EVar "libDir")) (ELit (LString "-lgc"))) (EListLit (EVar "archive"))))))
(DTypeSig false "detectGCPrefix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "detectGCPrefix" ((PVar "prefix")) (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include/gc.h")))) (EApp (EVar "Some") (ETuple (EListLit (EBinOp "++" (ELit (LString "-I")) (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include"))))) (EApp (EVar "gcPrefixLibs") (EVar "prefix")))) (EVar "None")))
(DTypeSig false "gcQuery" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "gcQuery" ((PVar "prog") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "prog")) (EVar "args")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm (PCon "Err" PWild) () (ELit (LString "")))))
(DTypeSig false "detectGCBrew" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGCBrew" ((PVar "cc") (PVar "tmpDir")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "brew"))) (EListLit (ELit (LString "--prefix")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "prefix") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "prefix") (ELit (LString ""))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include/gc.h"))))) (EApp (EVar "Some") (ETuple (EListLit (EBinOp "++" (ELit (LString "-I")) (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include"))))) (EApp (EVar "gcPrefixLibs") (EVar "prefix")))) (EApp (EApp (EVar "detectGCBare") (EVar "cc")) (EVar "tmpDir")))))) (arm PWild () (EApp (EApp (EVar "detectGCBare") (EVar "cc")) (EVar "tmpDir")))))
(DTypeSig false "detectGCBare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGCBare" ((PVar "cc") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "probe") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "gcprobe.c")))) (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "gcprobe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probe")) (ELit (LString "#include <gc.h>\nint main(void){return 0;}\n"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (EVar "probe") (ELit (LString "-lgc")) (ELit (LString "-o")) (EVar "probeOut"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ETuple (EListLit) (EListLit (ELit (LString "-lgc")))))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "onDarwin" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "onDarwin" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "uname"))) (EListLit (ELit (LString "-s")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString "Darwin")))) (arm PWild () (EVar "False"))))
(DTypeSig false "libgcMissingError" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "libgcMissingError" (PWild) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (ELit (LString "error: libgc not found; install it with `brew install bdw-gc` or set GC_PREFIX to its prefix")) (ELit (LString "error: libgc not found; install it with `apt install libgc-dev` or set GC_PREFIX to its prefix"))))
(DTypeSig false "gcSectionsCflags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gcSectionsCflags" () (EListLit (ELit (LString "-ffunction-sections")) (ELit (LString "-fdata-sections"))))
(DTypeSig false "gcSectionsLinkFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "gcSectionsLinkFlag" (PWild) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (ELit (LString "-Wl,-dead_strip")) (ELit (LString "-Wl,--gc-sections"))))
(DTypeSig false "detectLto" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "detectLto" ((PVar "cc")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LTO"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EVar "ltoLinker") (EVar "cc")) (EVar "None"))) (arm PWild () (EVar "None")))))
(DTypeSig false "ltoLinker" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ltoLinker" ((PVar "cc")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EApp (EVar "Some") (EListLit)) (EApp (EVar "lldFlags") (EVar "cc"))))
(DTypeSig false "lldFlags" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lldFlags" ((PVar "cc")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "-print-prog-name=ld.lld")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "Some") (EListLit (ELit (LString "-fuse-ld=lld")))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "ltoCflags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoCflags" ((PCon "None")) (EListLit))
(DFunDef false "ltoCflags" ((PCon "Some" PWild)) (EListLit (ELit (LString "-flto=thin"))))
(DTypeSig false "ltoLinkFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoLinkFlags" ((PCon "None")) (EListLit))
(DFunDef false "ltoLinkFlags" ((PCon "Some" (PVar "linker"))) (EBinOp "::" (ELit (LString "-flto=thin")) (EVar "linker")))
(DTypeSig false "programModuleName" (TyCon "String"))
(DFunDef false "programModuleName" () (ELit (LString "source_filename = \"program.ll\"\n")))
(DTypeSig false "nativeAbiDefine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nativeAbiDefine" ((PVar "line")) (EMatch (EApp (EVar "words") (EVar "line")) (arm (PCons (PLit (LString "#define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild)) () (EVar "True")) (arm (PCons (PLit (LString "#")) (PCons (PLit (LString "define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "nativeHeaderMatchesAbi" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "nativeHeaderMatchesAbi" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_abi.h")))) (arm (PCon "Ok" (PVar "header")) () (EMatch (EApp (EApp (EMethodRef "filter") (EVar "nativeAbiDefine")) (EApp (EVar "lines") (EVar "header"))) (arm (PList (PVar "definition")) () (EBinOp "==" (EVar "definition") (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_ABI_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString ""))))) (arm PWild () (EVar "False")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "nativeIrMatchesAbi" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "nativeIrMatchesAbi" ((PVar "root") (PVar "ir")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "\n")))) (EVar "ir")) (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))))
(DTypeSig false "nativeAbiError" (TyCon "String"))
(DFunDef false "nativeAbiError" () (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter output or runtime header does not match native runtime ABI ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "; rebuild with `make medaka` and check MEDAKA_ROOT"))))
(DTypeSig false "effectiveKeepIr" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "effectiveKeepIr" ((PVar "cliFlag")) (EBinOp "||" (EVar "cliFlag") (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_KEEP_IR"))) (ELit (LString ""))) (ELit (LString "")))))
(DTypeSig true "keepIrFailedCode" (TyCon "DiagCode"))
(DFunDef false "keepIrFailedCode" () (EVar "WKeepIrFailed"))
(DTypeSig false "keepIrOutcome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "keepIrOutcome" ((PVar "path") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "contents")) (arm (PCon "Ok" PWild) () (ETuple (EApp (EVar "Some") (EVar "path")) (EListLit))) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "None") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "keepIrFailedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not keep IR at ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString "")))) (EVar "None")))))))
(DData Public "BuildPaths" () ((variant "BuildPaths" (ConNamed (field "bpRoot" (TyCon "String")) (field "bpMedaka" (TyCon "String")) (field "bpCc" (TyCon "String")) (field "bpInput" (TyCon "String")) (field "bpOut" (TyCon "String"))))) ())
(DData Public "BuildOptions" () ((variant "BuildOptions" (ConNamed (field "boKeepIr" (TyCon "Bool")) (field "boQuietEmit" (TyCon "Bool")) (field "boStamp" (TyCon "Bool")) (field "boExtraRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "boStrictEmit" (TyCon "Bool")) (field "boProfile" (TyCon "BuildProfile")) (field "boRealTarget" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "defaultBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "defaultBuildOptions" () (ERecordCreate "BuildOptions" ((fa "boKeepIr" (EVar "False")) (fa "boQuietEmit" (EVar "False")) (fa "boStamp" (EVar "False")) (fa "boExtraRoots" (EListLit)) (fa "boStrictEmit" (EVar "False")) (fa "boProfile" (EVar "BuildNormal")) (fa "boRealTarget" (EVar "None")))))
(DTypeSig true "probeBuildPaths" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildPaths")))))
(DFunDef false "probeBuildPaths" ((PVar "input") (PVar "out")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoExpr (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka"))))) (fa "bpCc" (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out")))))))
(DTypeSig true "probeBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "probeBuildOptions" () (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boStrictEmit" (EVar "True")) (fa "boProfile" (EVar "BuildProbe")))))
(DTypeSig true "runBuild" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuild" ((PCon "TNative") (PVar "paths") (PVar "options") (PVar "frontGate")) (EBlock (DoExpr (EApp (EVar "sweepStaleTempDirs") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "runBuildNative") (EVar "paths")) (EVar "options")) (EVar "frontGate")))))
(DFunDef false "runBuild" ((PCon "TWasm") (PVar "paths") (PVar "options") (PVar "frontGate")) (EBlock (DoExpr (EApp (EVar "sweepStaleTempDirs") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "runBuildWasm") (EVar "paths")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "runBuildNative" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNative" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EApp (EApp (EApp (EVar "runBuildNativeIn") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "withBuildScratch" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withBuildScratch" ((PVar "build")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the build: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EVar "build") (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
(DTypeSig false "runBuildNativeIn" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildNativeIn" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EVar "options") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EVar "options") "boQuietEmit")) (fa "boStamp" (EFieldAccess (EVar "options") "boStamp"))))) (EVar "frontGate")))
(DTypeSig false "probeClang" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeClang" ((PVar "cc")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ELit LUnit))) (arm PWild () (EVar "None"))))
(DTypeSig false "clangMissingError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangMissingError" ((PVar "cc")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install the Xcode Command Line Tools with `xcode-select --install`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install it with `apt install clang`")))))
(DTypeSig true "runBuildNativeRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNativeRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "selectedProfile"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "selectedProfile")) (EVar "held"))) (DoExpr (EVar "res"))))
(DTypeSig false "runBuildNativeRootsGo" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildNativeRootsGo" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "cc") (EFieldAccess (EVar "paths") "bpCc")) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EVar "inputAbs"))) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.ll")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "emitter2") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EFieldAccess (EVar "paths") "bpMedaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg1") (PVar "emitArgs1")) (EIf (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString ""))) (ETuple (EVar "emitProg0") (EVar "emitArgs0")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "program"))) (EVar "emitProg0")) (EVar "emitArgs0")))) (DoLet false false (PTuple (PVar "emitProg2") (PVar "emitArgs2")) (EIf (EFieldAccess (EVar "options") "boStrictEmit") (EApp (EApp (EVar "withStrictEmit") (EVar "emitProg1")) (EVar "emitArgs1")) (ETuple (EVar "emitProg1") (EVar "emitArgs1")))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EIf (EVar "useNative") (EApp (EApp (EVar "withPreludeCompiler") (EVar "emitProg2")) (EVar "emitArgs2")) (ETuple (EVar "emitProg2") (EVar "emitArgs2")))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "tEmit0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitRes") (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (EVar "options")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs"))) (DoLet false false (PVar "tEmit1") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit-ir"))) (EBinOp "-" (EVar "tEmit1") (EVar "tEmit0"))) (EVar "inputAbs"))) (DoExpr (EMatch (EVar "emitRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EIf (EApp (EVar "isNone") (EApp (EVar "probeClang") (EVar "cc"))) (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc"))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EBinOp "++" (EVar "programModuleName") (EVar "ir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "ffiRoot") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "dirOf") (EVar "inputAbs")))) (DoLet false false (PVar "res") (EMatch (EApp (EVar "readForeignLibs") (EVar "ffiRoot")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "libs")) () (EApp (EApp (EApp (EApp (EVar "clangLink") (ERecordCreate "LinkJob" ((fa "ljCc" (EVar "cc")) (fa "ljRtC" (EVar "rtC")) (fa "ljLlPath" (EVar "llPath")) (fa "ljOut" (EVar "outPath")) (fa "ljInput" (EVar "inputAbs")) (fa "ljTmpDir" (EVar "tmpDir")) (fa "ljProfile" (EFieldAccess (EVar "options") "boProfile"))))) (EVar "ffiRoot")) (EVar "libs")) (EFieldAccess (EVar "options") "boStamp"))))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EBinOp "++" (EVar "outPath") (ELit (LString ".ll")))) (EVar "ir")) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))
(DTypeSig false "runBuildWasm" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasm" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EApp (EApp (EApp (EVar "runBuildWasmIn") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "runBuildWasmIn" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildWasmIn" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputRoots") (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EVar "inputAbs")))) (DoLet false false (PVar "watPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.wat")))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "wasmEmitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "edgeOutErr") (EApp (EVar "edgeOutPathError") (EVar "outPath"))) (DoExpr (EIf (EApp (EVar "isSome") (EVar "edgeOutErr")) (EApp (EVar "buildErr") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "edgeOutErr"))) (EIf (EBinOp "==" (EVar "wasmEmitter") (ELit (LString ""))) (EApp (EVar "buildErr") (ELit (LString "error: --target wasm needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"))) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "wasmEmitter"))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: MEDAKA_WASM_EMITTER points to a missing binary: ")) (EApp (EVar "$core.display") (EVar "wasmEmitter"))) (ELit (LString "; build it with `sh test/wasm/build_wasm_oracle.sh`")))) (EMatch (EApp (EVar "probeWasmTools") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "buildErr") (ELit (LString "error: wasm-tools not found on PATH; install it with `cargo install wasm-tools`")))) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (ERecordUpdate (EVar "options") ((fa "boRealTarget" (EVar "None"))))) (EVar "diagPath")) (EVar "wasmEmitter")) (EVar "emitArgsBase")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the wasm emitter `")) (EApp (EVar "$core.display") (EVar "wasmEmitter"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "watRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "wat") (EApp (EVar "stripTrailingUnit") (EVar "watRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "wat")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter produced empty WAT for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "watPath")) (EVar "wat")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "WAT"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EMatch (EApp (EApp (EVar "writeEdgeLoader") (EVar "root")) (EVar "outPath")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "r")))))) (EApp (EApp (EApp (EVar "wasmAssemble") (EVar "watPath")) (EVar "outPath")) (EVar "inputAbs")))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EBinOp "++" (EVar "outPath") (ELit (LString ".wat")))) (EVar "wat")) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res"))))))))))))))))))))))))
(DTypeSig false "dropTrailingNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingNewline" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "forwardEmitterStderr" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "forwardEmitterStderr" ((PVar "quiet") (PVar "err")) (EIf (EBinOp "||" (EVar "quiet") (EBinOp "==" (EApp (EVar "stringLength") (EVar "err")) (ELit (LInt 0)))) (ELit LUnit) (EApp (EVar "ePutStr") (EVar "err"))))
(DTypeSig false "probeWasmTools" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeWasmTools" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ELit LUnit))) (arm PWild () (EVar "None"))))
(DTypeSig false "wasmAssemble" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "wasmAssemble" ((PVar "watPath") (PVar "outPath") (PVar "inputAbs")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "parse")) (EVar "watPath") (ELit (LString "-o")) (EVar "outPath"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: assembling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "validate")) (ELit (LString "--features=all")) (EVar "outPath"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: validating ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "strip")) (ELit (LString "--all")) (EVar "outPath") (ELit (LString "-o")) (EVar "outPath"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: stripping ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "buildOk") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))
(DTypeSig false "edgeOutPathError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutPathError" ((PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (ELit (LString "")))) (EVar "None") (EApp (EApp (EVar "edgeOutNameError") (EVar "p")) (EVar "outPath"))))))
(DTypeSig false "edgeOutNameError" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutNameError" ((PVar "p") (PVar "outPath")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "outPath")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".wasm"))) (EVar "outPath"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader beside the wasm and needs `-o` to end in `.wasm`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "stem") (ELit (LString "medaka_host"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".bytes"))) (EVar "stem"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mjs` and `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".bytes.mjs` beside the wasm, which would collide with the host module copy or the other loader form; choose a `-o` name other than `medaka_host` or one ending in `.bytes`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EVar "None"))))))
(DTypeSig false "writeEdgeLoader" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writeEdgeLoader" ((PVar "root") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeTexts") (EVar "p")) (EApp (EVar "baseOf") (EVar "outPath")))) (ELam ((PVar "texts")) (EApp (EApp (EApp (EApp (EVar "writeEdgeFiles") (EVar "root")) (EVar "outPath")) (EVar "p")) (EVar "texts")))))))
(DTypeSig false "edgeTexts" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "edgeTexts" ((PVar "p") (PVar "wasmFile")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (EVar "wasmFile"))) (ELam ((PVar "sourceForm")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "sourceForm") (EVar "b")))) (EApp (EApp (EVar "edgeBytesLoader") (EVar "p")) (EVar "wasmFile"))))))
(DTypeSig false "writeEdgeFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "writeEdgeFiles" ((PVar "root") (PVar "outPath") (PVar "_p") (PTuple (PVar "sourceForm") (PVar "bytesForm"))) (EBlock (DoLet false false (PVar "hostSrc") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "playground/medaka_host.mjs")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "hostSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the wasm host module at `")) (EApp (EVar "$core.display") (EVar "hostSrc"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "host")) () (EBlock (DoLet false false (PVar "base") (EApp (EVar "chopExt") (EVar "outPath"))) (DoExpr (EApp (EVar "firstWriteError") (EListLit (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".mjs"))) (EVar "sourceForm")) (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".bytes.mjs"))) (EVar "bytesForm")) (ETuple (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "outPath"))) (ELit (LString "medaka_host.mjs"))) (EVar "host")))))))))))
(DTypeSig false "couldNotWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "couldNotWrite" ((PVar "what") (PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "firstWriteError" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstWriteError" ((PList)) (EVar "None"))
(DFunDef false "firstWriteError" ((PCons (PTuple (PVar "path") (PVar "text")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "firstWriteError") (EVar "rest")))))
(DTypeSig false "clangOptFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangOptFlag" ((PLit LUnit)) (EBlock (DoLet false false (PVar "optFlagRaw") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_CLANG_OPT"))) (ELit (LString "-O2")))) (DoExpr (EIf (EBinOp "==" (EVar "optFlagRaw") (ELit (LString ""))) (ELit (LString "-O2")) (EVar "optFlagRaw")))))
(DData Public "BuildProfile" () ((variant "BuildNormal" (ConPos)) (variant "BuildProbe" (ConPos))) ())
(DTypeSig false "profileClang" (TyFun (TyCon "BuildProfile") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "profileClang" ((PCon "BuildNormal") (PVar "normalOpt") PWild) (ETuple (EVar "normalOpt") (EVar "True")))
(DFunDef false "profileClang" ((PCon "BuildProbe") PWild (PVar "probeOpt")) (EIf (EBinOp "||" (EBinOp "==" (EVar "probeOpt") (ELit (LString ""))) (EBinOp "==" (EVar "probeOpt") (ELit (LString "-O0")))) (ETuple (ELit (LString "-O0")) (EVar "False")) (ETuple (EVar "probeOpt") (EVar "True"))))
(DTypeSig false "resolveProfile" (TyFun (TyCon "BuildProfile") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool")))))
(DFunDef false "resolveProfile" ((PVar "profile")) (EApp (EApp (EApp (EVar "profileClang") (EVar "profile")) (EApp (EVar "clangOptFlag") (ELit LUnit))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_CLANG_OPT"))) (ELit (LString "")))))
(DData Private "LinkJob" () ((variant "LinkJob" (ConNamed (field "ljCc" (TyCon "String")) (field "ljRtC" (TyCon "String")) (field "ljLlPath" (TyCon "String")) (field "ljOut" (TyCon "String")) (field "ljInput" (TyCon "String")) (field "ljTmpDir" (TyCon "String")) (field "ljProfile" (TyCon "BuildProfile"))))) ())
(DTypeSig false "clangLink" (TyFun (TyCon "LinkJob") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "clangLink" ((PVar "job") (PVar "projRoot") (PVar "libs") (PVar "stampBuild")) (EBlock (DoLet false false (PVar "libErr") (EApp (EApp (EApp (EApp (EVar "foreignLibErr") (EFieldAccess (EVar "job") "ljCc")) (EFieldAccess (EVar "job") "ljTmpDir")) (EVar "projRoot")) (EVar "libs"))) (DoExpr (EIf (EBinOp "/=" (EVar "libErr") (ELit (LString ""))) (EApp (EVar "buildErr") (EVar "libErr")) (EMatch (EApp (EApp (EApp (EApp (EVar "provenanceObject") (EVar "stampBuild")) (EFieldAccess (EVar "job") "ljCc")) (EFieldAccess (EVar "job") "ljTmpDir")) (EVar "projRoot")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "Ok" (PVar "provObj")) () (EApp (EApp (EApp (EVar "clangLinkGo") (EVar "job")) (EApp (EVar "libLinkFlags") (EVar "libs"))) (EVar "provObj"))))))))
(DTypeSig false "libLinkFlags" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "libLinkFlags" ((PList)) (EListLit))
(DFunDef false "libLinkFlags" ((PCons (PTuple (PVar "name") (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "libLinkFlags") (EVar "rest"))))))
(DTypeSig false "foreignLibErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "foreignLibErr" (PWild PWild PWild (PList)) (ELit (LString "")))
(DFunDef false "foreignLibErr" ((PVar "cc") (PVar "tmpDir") (PVar "projRoot") (PVar "libs")) (EBlock (DoLet false false (PVar "probeC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ffi_lib_probe.c")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probeC")) (ELit (LString "int main(void) { return 0; }\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the foreign-library probe source"))) (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "foreignLibErrGo") (EVar "cc")) (EVar "tmpDir")) (EVar "projRoot")) (EVar "probeC")) (EVar "libs")))))))
(DTypeSig false "foreignLibErrGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "foreignLibErrGo" ((PVar "cc") (PVar "tmpDir") (PVar "projRoot") (PVar "probeC") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LString ""))) (clause ((PCons (PTuple (PVar "name") (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ffi_lib_probe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EBinOp "++" (EListLit (EVar "probeC") (ELit (LString "-o")) (EVar "probeOut")) (EApp (EVar "libLinkFlags") (EListLit (ETuple (EVar "name") (EVar "dir")))))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " to check the foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EApp (EApp (EApp (EVar "missingLibMsg") (EVar "projRoot")) (EVar "name")) (EVar "dir"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "missingLibMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "missingLibMsg" ((PVar "projRoot") (PVar "name") (PVar "dir")) (EBlock (DoLet false false (PVar "searched") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "the linker's default search path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString " or on the linker's default search path"))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "error [B-FFI-LIB-NOT-FOUND]: foreign library `")) (EVar "name") (ELit (LString "` not found in ")) (EVar "searched") (ELit (LString "; point the key `")) (EVar "name") (ELit (LString "` under [foreign-libraries] in ")) (EVar "projRoot") (ELit (LString "/medaka.toml")) (ELit (LString " at the directory holding it, such as `")) (EVar "name") (ELit (LString " = \"vendor/lib\"`")))))))
(DTypeSig false "provenanceObject" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "provenanceObject" ((PCon "False") PWild PWild PWild) (EApp (EVar "Ok") (ELit (LString ""))))
(DFunDef false "provenanceObject" ((PCon "True") (PVar "cc") (PVar "tmpDir") (PVar "projRoot")) (EBlock (DoLet false false (PVar "provC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.c")))) (DoLet false false (PVar "provO") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.o")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "provC")) (EApp (EVar "provenanceSource") (EVar "projRoot"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the build-provenance source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "clangOptFlag") (ELit LUnit)) (ELit (LString "-c"))) (EVar "gcSectionsCflags")) (EListLit (EVar "provC") (ELit (LString "-o")) (EVar "provO")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling the build-provenance stamp failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "provO")))))))))))
(DTypeSig false "provenanceSource" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "provenanceSource" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "fingerprint") (EApp (EVar "stampSafe") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (DoLet false false (PVar "commit") (EApp (EVar "stampSafe") (EApp (EVar "stampCommit") (EVar "projRoot")))) (DoLet false false (PVar "date") (EApp (EVar "stampSafe") (EApp (EVar "stampDate") (ELit LUnit)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "const char mdk_build_fingerprint_str[] = \"")) (EVar "fingerprint") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_commit_str[] = \"")) (EVar "commit") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_date_str[] = \"")) (EVar "date") (ELit (LString "\";\n")))))))
(DTypeSig false "stampSafe" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stampSafe" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "s")) (EApp (EApp (EVar "contains") (ELit (LString "\\"))) (EVar "s"))) (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "s"))) (ELit (LString "")) (EVar "s")))
(DTypeSig false "stampCommit" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampCommit" ((PVar "projRoot")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "rev-parse")) (ELit (LString "--short")) (ELit (LString "HEAD")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "short") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "short") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "short") (EApp (EVar "stampDirtySuffix") (EVar "projRoot"))))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "stampDirtySuffix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDirtySuffix" ((PVar "projRoot")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "status")) (ELit (LString "--porcelain")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString ""))) (ELit (LString "")) (ELit (LString "-dirty")))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "stampDate" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDate" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "date"))) (EListLit (ELit (LString "-u")) (ELit (LString "+%Y-%m-%d")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm PWild () (ELit (LString "")))))
(DTypeSig true "objCacheDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "objCacheDir" (PWild) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))))
(DTypeSig false "rtObjCacheKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "rtObjCacheKey" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "flagsPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "rtobj_flags")))) (DoLet false false (PVar "flagsText") (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "rtCflags"))) (ELit (LString "\n")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "flagsPath")) (EVar "flagsText")) (arm (PCon "Err" PWild) () (ELit (LString ""))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "header") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "medaka_abi.h")))) (DoLet false false (PVar "runtimeHeader") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "medaka_runtime.h")))) (DoLet false false (PVar "inputPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "rtobj_inputs")))) (DoLet false false (PVar "script") (EApp (EVar "stringConcat") (EListLit (ELit (LString "{ printf '%s\\n' \"$1\"; \"$1\" --version 2>/dev/null; ")) (ELit (LString "cat \"$2\" \"$3\" \"$4\" \"$5\"; } > \"$6\" || exit 1; ")) (ELit (LString "if command -v sha256sum >/dev/null 2>&1; then sha256sum \"$6\"; ")) (ELit (LString "elif command -v shasum >/dev/null 2>&1; then shasum -a 256 \"$6\"; ")) (ELit (LString "else exit 1; fi"))))) (DoLet false false (PVar "hashResult") (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "cc") (EVar "flagsPath") (EVar "rtC") (EVar "header") (EVar "runtimeHeader") (EVar "inputPath")))) (DoExpr (EMatch (EVar "hashResult") (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EMatch (EApp (EVar "words") (EVar "out")) (arm (PCons (PVar "key") PWild) () (EVar "key")) (arm (PList) () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))))))))
(DTypeSig false "cachedRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "cachedRtObj" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EApp (EVar "rtObjCacheKey") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "rtCflags")) (EVar "tmpDir"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "objPath") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "rt-")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".o"))))) (DoLet false false (PVar "hit") (EIf (EApp (EVar "fileExists") (EVar "objPath")) (EApp (EApp (EVar "rtObjUsable") (EVar "cc")) (EVar "objPath")) (EVar "False"))) (DoExpr (EIf (EVar "hit") (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"))) (EApp (EApp (EVar "runCommand") (ELit (LString "touch"))) (EListLit (EVar "objPath"))))) (DoExpr (EVar "objPath"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "populateRtObj") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "rtCflags")) (EVar "dir")) (EVar "objPath"))))))))))))
(DTypeSig false "rtObjUsable" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "rtObjUsable" ((PVar "cc") (PVar "objPath")) (EBlock (DoLet false false (PVar "script") (EApp (EVar "stringConcat") (EListLit (ELit (LString "n=$(\"$1\" -print-prog-name=llvm-nm 2>/dev/null)\n")) (ELit (LString "case \"$n\" in /*) [ -x \"$n\" ] || n=nm ;; *) n=nm ;; esac\n")) (ELit (LString "command -v \"$n\" >/dev/null 2>&1 || exit 0\n")) (ELit (LString "syms=$(\"$n\" \"$2\" 2>/dev/null) || exit 1\n")) (ELit (LString "printf '%s\\n' \"$syms\" | grep -qE ' T _?main$'\n"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "cc") (EVar "objPath"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DTypeSig false "populateRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))))
(DFunDef false "populateRtObj" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags") (PVar "dir") (PVar "objPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rtobj_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "tOut") PWild)) () (EBlock (DoLet false false (PVar "tmpObj") (EApp (EVar "trimAscii") (EVar "tOut"))) (DoExpr (EIf (EBinOp "==" (EVar "tmpObj") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "rtCflags")) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "tmpObj")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "tmpObj") (EVar "objPath"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoExpr (EApp (EVar "sweepStaleObjCacheEntries") (EVar "dir"))) (DoExpr (EVar "objPath")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed mv; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString ""))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed compile; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString "")))))))))))) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "sweepStaleObjCacheEntries" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleObjCacheEntries" ((PVar "dir")) (EBlock (DoLet false false (PVar "findArgs") (EListLit (EVar "dir") (ELit (LString "-maxdepth")) (ELit (LString "1")) (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "-name")) (ELit (LString "rt-*.o")) (ELit (LString "-mtime")) (ELit (LString "+30")) (ELit (LString "-delete")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig false "rtObjNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rtObjNote" ((PVar "rtObjEnv") (PVar "rtCached")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EBinOp "==" (EVar "rtCached") (EVar "rtObjEnv"))) (ELit (LString "MEDAKA_RT_OBJ (explicit)")) (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (ELit (LString "inline (no cache)")) (EBinOp "++" (EBinOp "++" (ELit (LString "cache ")) (EApp (EVar "$core.display") (EVar "rtCached"))) (ELit (LString ""))))))
(DTypeSig false "clangLinkGo" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "clangLinkGo" ((PVar "job") (PVar "libFlags") (PVar "provObj")) (EApp (EApp (EApp (EApp (EApp (EVar "clangLinkTimed") (EVar "job")) (EVar "libFlags")) (EVar "provObj")) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "clangLinkTimed" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "clangLinkTimed" ((PVar "job") (PVar "libFlags") (PVar "provObj") (PVar "perfOn") (PVar "tLink0")) (EBlock (DoLet false false (PVar "cc") (EFieldAccess (EVar "job") "ljCc")) (DoLet false false (PVar "rtC") (EFieldAccess (EVar "job") "ljRtC")) (DoLet false false (PVar "llPath") (EFieldAccess (EVar "job") "ljLlPath")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "job") "ljOut")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "job") "ljInput")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "job") "ljTmpDir")) (DoExpr (EMatch (EApp (EApp (EVar "detectGC") (EVar "cc")) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "gcLibs"))) () (EBlock (DoLet false false (PVar "tGcProbe") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "gc-probe"))) (EBinOp "-" (EVar "tGcProbe") (EVar "tLink0"))) (EVar "cc"))) (DoLet false false (PTuple (PVar "optFlag") (PVar "ltoAllowed")) (EApp (EVar "resolveProfile") (EFieldAccess (EVar "job") "ljProfile"))) (DoLet false false (PVar "lto") (EIf (EVar "ltoAllowed") (EApp (EVar "detectLto") (EVar "cc")) (EVar "None"))) (DoLet false false (PVar "rtObjEnv") (EIf (EVar "ltoAllowed") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_RT_OBJ"))) (ELit (LString ""))) (ELit (LString "")))) (DoLet false false (PVar "rtCached") (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "rtObjEnv"))) (EVar "rtObjEnv") (EApp (EApp (EApp (EApp (EApp (EVar "cachedRtObj") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EBinOp "++" (EVar "gcCflags") (EApp (EVar "ltoCflags") (EVar "lto")))) (EVar "tmpDir")))) (DoLet false false (PVar "rtInput") (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (EVar "rtC") (EVar "rtCached"))) (DoLet false false (PVar "tRtObj") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "rt-obj"))) (EBinOp "-" (EVar "tRtObj") (EVar "tGcProbe"))) (EApp (EApp (EVar "rtObjNote") (EVar "rtObjEnv")) (EVar "rtCached")))) (DoLet false false (PVar "preludeObj") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoLet false false (PVar "runtimeInputs") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "archiveRuntimeUnit") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "gcCflags")) (EVar "tmpDir")) (ELit (LString "process")))) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "archiveRuntimeUnit") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "gcCflags")) (EVar "tmpDir")) (ELit (LString "stdio")))) (ELam ((PVar "stdio")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "linkVmRuntime") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags"))) (EApp (EVar "objCacheDir") (ELit LUnit))) (EVar "tmpDir"))) (ELam ((PVar "vm")) (EApp (EVar "Ok") (EBinOp "::" (EVar "process") (EBinOp "::" (EVar "stdio") (EVar "vm"))))))))))) (DoLet false true (PVar "objInputs") (ELam ((PVar "runtimes")) (EIf (EBinOp "==" (EVar "preludeObj") (ELit (LString ""))) (EBinOp "++" (EListLit (EVar "llPath") (EVar "rtInput")) (EVar "runtimes")) (EBinOp "++" (EListLit (EVar "llPath") (EVar "preludeObj") (EVar "rtInput")) (EVar "runtimes"))))) (DoLet false true (PVar "linkInputs") (ELam ((PVar "process")) (EIf (EBinOp "==" (EVar "provObj") (ELit (LString ""))) (EApp (EVar "objInputs") (EVar "process")) (EBinOp "++" (EApp (EVar "objInputs") (EVar "process")) (EListLit (EVar "provObj")))))) (DoLet false false (PVar "sectionsLink") (EApp (EVar "gcSectionsLinkFlag") (ELit LUnit))) (DoLet false false (PVar "argsWith") (ELam ((PVar "process") (PVar "libs")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EApp (EVar "ltoLinkFlags") (EVar "lto"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "linkInputs") (EVar "process"))) (EVar "libFlags")) (EVar "libs")) (EListLit (EVar "sectionsLink") (ELit (LString "-lm")) (ELit (LString "-o")) (EVar "outPath"))))) (DoLet false false (PVar "ccRes") (EApp (EApp (EVar "$core.andThen") (EVar "runtimeInputs")) (ELam ((PVar "process")) (EApp (EApp (EApp (EVar "linkWithGcFallback") (EVar "cc")) (EApp (EVar "argsWith") (EVar "process"))) (EVar "gcLibs"))))) (DoLet false false (PVar "tClang") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "clang"))) (EBinOp "-" (EVar "tClang") (EVar "tRtObj"))) (EVar "inputAbs"))) (DoExpr (EMatch (EVar "ccRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: linking ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "buildOk") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))
(DTypeSig false "archiveRuntimeUnit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "archiveRuntimeUnit" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "gcCflags") (PVar "tmpDir") (PVar "unit")) (EBlock (DoLet false false (PVar "unitC") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "rtC"))) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".c"))))) (DoLet false false (PVar "unitObj") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".o"))))) (DoLet false false (PVar "unitLib") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "unit"))) (ELit (LString ".a"))))) (DoLet false false (PVar "args") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EListLit (ELit (LString "-c")) (EVar "unitC") (ELit (LString "-o")) (EVar "unitObj")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "args"))) (ELam (PWild) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "ar"))) (EListLit (ELit (LString "rcs")) (EVar "unitLib") (EVar "unitObj"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "unitLib"))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "unitObj")))))))))
(DTypeSig false "linkWithGcFallback" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "linkWithGcFallback" ((PVar "cc") (PVar "argsWith") (PVar "gcLibs")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "gcLibs"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "shared") (EApp (EVar "gcSharedLibs") (EVar "gcLibs"))) (DoExpr (EIf (EBinOp "==" (EVar "shared") (EVar "gcLibs")) (EApp (EVar "Err") (EVar "e")) (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "shared")))))))))
(DTypeSig false "preludeObjOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "preludeObjOf" (PWild) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_PRELUDE_OBJ"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "p") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "p"))) (EVar "p") (ELit (LString ""))))))
(DTypeSig false "withEmitHalf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withEmitHalf" ((PVar "half") (PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMIT_HALF=")) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))
(DTypeSig false "withStrictEmit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withStrictEmit" ((PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_STRICT=1")) (EVar "prog")) (EVar "args"))))
(DTypeSig false "withPreludeCompiler" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withPreludeCompiler" ((PVar "prog") (PVar "args")) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (ETuple (EVar "prog") (EVar "args"))) (arm (PVar "id") () (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "preludeCompilerEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig false "runEmitterFor" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "BuildOptions") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "runEmitterFor" ((PVar "frontGate") (PVar "options") (PVar "diagPath") (PVar "prog") (PVar "args")) (EBlock (DoLet false false (PVar "profileSet") (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "p")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "targetProfileEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "siblingSet") (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "Some" (PVar "real")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingTargetEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit (ELit (LString "-u")) (EVar "siblingTargetEnv"))))) (DoLet false false (PVar "ackPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELit (LString "gate.ack")))) (DoLet false false (PVar "gateSet") (EMatch (EVar "frontGate") (arm (PCon "Some" (PVar "ask")) () (EApp (EApp (EApp (EVar "gateAssignments") (EVar "ask")) (EVar "diagPath")) (EVar "ackPath"))) (arm (PCon "None") () (EVar "noGateAssignments")))) (DoLet false false (PVar "res") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "siblingSet") (EVar "profileSet")) (EVar "gateSet")) (EListLit (EVar "prog"))) (EVar "args")))) (DoExpr (EMatch (ETuple (EVar "frontGate") (EVar "res")) (arm (PTuple (PCon "Some" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EIf (EApp (EVar "fileExists") (EVar "ackPath")) (EVar "res") (EApp (EVar "Err") (ELit (LString "emitter did not run the front-end gate; rebuild it with `make medaka`"))))) (arm PWild () (EVar "res"))))))
(DTypeSig true "emitPreludeObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "emitPreludeObj" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath")) (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the prelude compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "emitPreludeObjIn") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "outObjPath")) (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))))
(DTypeSig false "emitPreludeObjIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "emitPreludeObjIn" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath") (PVar "tmpDir")) (EMatch (EApp (EApp (EVar "detectGC") (EVar "cc")) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "stubPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude_entry.mdk")))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude.ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "stubPath")) (ELit (LString "main = ()\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the prelude-object entry stub"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "emitArgsBase") (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk"))) (EVar "stubPath") (EVar "tmpDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (DoLet false false (PVar "emitter2") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EVar "medaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "prelude"))) (EVar "emitProg0")) (EVar "emitArgs0"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoExpr (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed emitting the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EVar "ir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "prelude IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EListLit (ELit (LString "-c")) (EVar "llPath") (ELit (LString "-o")) (EVar "outObjPath")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: clang failed compiling the prelude object\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "None")) (EVar "emitErr")) (EListLit)) (EApp (EVar "buildOk") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled prelude object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString "")))))))))))))))))))))))))))))
(DTypeSig true "emitRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObj" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EIf (EApp (EVar "not") (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "emitRtObjGo") (EVar "cc")) (EVar "root")) (EVar "outObjPath"))))))
(DTypeSig false "emitRtObjGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObjGo" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the runtime compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EMatch (EApp (EApp (EVar "detectGC") (EVar "cc")) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "ltoCflags") (EApp (EVar "detectLto") (EVar "cc")))) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "outObjPath")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling runtime object failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "buildOk") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled runtime object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
