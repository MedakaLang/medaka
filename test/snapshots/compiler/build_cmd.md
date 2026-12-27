# META
source_lines=3231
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

import support.path.{hostTextAt}
import fs.{findProgram, isDir, makeDirAll}
import path.{dirname}
import file.{read, withReader}
import bytes.{toArray}
import temp.{createDirIn}
import support.replace_file.{placeFile, placeTexts}
import support.diag_codes.{DiagCode(..)}
import support.util.{joinWith, joinNl, envOr, splitOnChar, gitAsksOnly}
import list.{findMap, head, zip}
import string.{
  chars, contains, endsWith, lines, replaceFirst, split, splitOnce, startsWith,
  trimAscii, words
}
import support.ordmap.{omKeys, omLookup}
import support.stage_count.{forwardStageLines}
import io.{runCommandOk}
import driver.build_vm_runtime.{
  cachedDigestPath, cachedWhole, linkVmRuntime, recordCached, runtimeDigest,
  runtimeUnitArchive, touchEach
}
import driver.cc_version.{ccVersion, ccVersionText, installedDir}
import driver.unit_objects.{UnitObjects(..), unitObjects}
import driver.interface_files.{
  PreludeInputs(..),
  preludeCompilerEnv,
  shippedInputs,
  takePreludeDecls,
}
import support.timer.{perfEnabled, now, emitPhase}
import driver.loader.{
  findProjectRoot,
  findProjectRootOrSelf,
  loadErrorMessage,
  manifestSiteRoot,
  packageGraphOfTyped,
  readDeps,
  targetEntryRoots,
  targetSearchRoots,
}
import driver.package_graph.{PackageGraph, entryDirOf, graphPackages}
import driver.link_libraries.{
  ForeignLib(..), LinkPlan(..), OtherLine(..), Remedy(..), emptyLinkPlan,
  linkPlanOf
}
import support.manifest.{keyValueLine}
import support.path.{
  dirOf, baseOf, cacheRootOf, chopExt, joinPath, canonicalOrSelf
}
import frontend.parser.{parseResult}
import frontend.parse_cache.{notePreludeParse}
import types.target_profile.{
  TargetProfile, selectedProfile, profileName, targetProfileEnv
}
import backend.wasm_loader.{edgeLoader, edgeBytesLoader, isEdgeLoader}
import backend.runtime_layout.{abiVersion}
import driver.emitter_stamp.{hearingEmitter}
import driver.confine_profile.{confineEmitEnv}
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
  siblingStandInsEnv,
  standInRows,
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
--   keptIrScope   = what that file leaves out, when it is not the whole program
--   emitterStderr = the emitter subprocess's own stderr, verbatim ("" = none)
--   notes         = build-STAGE diagnostics (a failed keep-IR copy today)
--   diagEnvelope  = the `--json` route's (entry key, `check --json` envelope)
--                   the emitter child wrote, when it is the build's answer: a
--                   front-end refusal, or a build that went on to succeed
public export data BuildReport = BuildReport {
  status : String,
  keptIr : Option String,
  keptIrScope : Option String,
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
  keptIrScope = None,
  emitterStderr = "",
  notes = [],
  diagEnvelope = None,
}

export
buildErr : String -> Result BuildReport BuildReport
buildErr status = Err BuildReport {
  status = status,
  keptIr = None,
  keptIrScope = None,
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

withIrScope : Option String ->
  Result BuildReport BuildReport ->
  Result BuildReport BuildReport
withIrScope scope (Ok r) = Ok ({ r | keptIrScope = scope })
withIrScope scope (Err r) = Err ({ r | keptIrScope = scope })

-- Put [ns], the notes the link plan drew, before the notes of the report,
-- whichever arm it is: a build that fails later still reports them on the
-- `--json` route, which the plain route has printed already.
withPlanNotes : List Diag ->
  Result BuildReport BuildReport ->
  Result BuildReport BuildReport
withPlanNotes ns (Ok r) = Ok ({ r | notes = ns ++ r.notes })
withPlanNotes ns (Err r) = Err ({ r | notes = ns ++ r.notes })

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
  keptIrScope = None,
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
      Some p =>
        "\nkept IR: \{p}\{optionOr "" (map (s => " (\{s})") r.keptIrScope)}"
      None => "")
    ++ joinWith "" (map (d => "\n" ++ ppDiag d) r.notes)
    ++ (if stringLength r.emitterStderr == 0 then
      ""
    else
      "\n" ++ r.emitterStderr)

-- ---- environment / asset resolution ----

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
      "error: cannot read the stdlib prelude at `\{path}`: \{hostTextAt path e}; set MEDAKA_ROOT to your medaka checkout"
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
export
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

-- [dir] as an absolute path, whatever `TMPDIR` spelled.  A diagnostic names a
-- file of the scratch directory without a leading `./` (`displayPath`), and a
-- probe's caller looks for the spelling it wrote.
rootedDir : String -> <IO> String
rootedDir dir = if startsWith "/" dir then dir else canonicalOrSelf dir

-- A root that exists and can be written to takes the directory at once; any
-- other is made first, or refused by name.
makeScratchIn : String -> <IO> Result String String
makeScratchIn root = match scratchDirIn root
  Ok dir => Ok dir
  Err _ => makeRootedScratch root

-- `mkdir -p` alone succeeds on a directory the user cannot write to, so the
-- write test is part of the same probe.
makeRootedScratch : String -> <IO> Result String String
makeRootedScratch root = match runCommand "sh" [
  "-c",
  "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }",
  "sh",
  root,
]
  Err e => Err e
  Ok (0, _, _) => scratchDirIn root
  Ok (_, _, err) => Err (trimAscii err)

scratchDirIn : String -> <IO> Result String String
scratchDirIn root = do
  (out, _) <- runCommandOk "mktemp" [
    "-d",
    joinPath root "medaka_build_XXXXXX",
  ]
  let dir = trimAscii out
  if dir == "" then Err "mktemp -d printed no path" else Ok (rootedDir dir)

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

-- The manifest of the scratch project a native probe for `target` is compiled
-- in, written to [tmpDir]'s `medaka.toml` by its caller.  It carries the
-- target project's own `[dependencies]`, because dependency names are resolved
-- from the ENTRY's manifest, never from the module search roots (`loader.mdk`'s
-- `readDeps` -> path resolution): a scratch manifest with no `[dependencies]`
-- makes every cross-project import of the target unresolvable in the probe,
-- however many roots the emitter is handed.  Every dep path is absolutized by
-- canonicalizing the project root FIRST: `readDeps` joins each declared path
-- onto the root literally, so a relatively named target would otherwise yield
-- a relatively named dep that the scratch dir re-resolves wrongly, silently.
--
-- It also carries one private dependency, a package of the generated name
-- `spRuntimeDep` written beside the manifest (`writeProbeShim`): two modules
-- that re-export the installed stdlib's `runtime` and `io`.  The name is
-- nonce-qualified by its caller, so it cannot redirect an ordinary target
-- import.  A target that already claims that exact name is an error: replacing
-- it would make a valid project silently compile against another package.
--
-- The probe's load has the scratch directory as its root package, so the
-- target's own packages and libraries are judged here first, from the target
-- (`judgedPlanOf`, probing in `spTmpDir`): a fault in either then reads as
-- `build` reports it, naming the project's manifests, and its callers print it
-- as it is.  When the probe links (`spLinks`), the libraries of the target's link
-- are written as root lines, each name with its directory made absolute, so the
-- probe's own link carries them and has nothing left to judge or note.  The
-- plan's notes go to stderr once per process.  A probe that does not link has
-- its packages judged and no plan read.  A git dependency is written as the path of its cache entry, which
-- the probe's load holds to that entry as it would the git line.
export
scratchProbeManifest : ScratchProbe -> <IO> Result ScratchManifestError String
scratchProbeManifest probe =
  let stdlib = installedStdlib ()
  let home = entryDirOf stdlib probe.spTarget
  let targetRoot = canonicalOrSelf (findProjectRootOrSelf home)
  let deps = readDeps targetRoot
  if scratchDepExists probe.spRuntimeDep deps then
    Err
      (ScratchFailure
        ("native probe scratch manifest: target dependency name "
          ++ probe.spRuntimeDep
          ++ " is already declared"))
  else match targetGraph stdlib probe.spTarget
    Err fault => Err (TargetPackages fault)
    Ok g => match scratchLibs probe home g
      Err why => Err (TargetPackages why)
      Ok libs => match writeProbeShim probe
        Err why => Err (ScratchFailure why)
        Ok shimDir =>
          Ok
            (scratchManifestText
              probe.spName
              (deps ++ [(probe.spRuntimeDep, shimDir)])
              libs)

-- The package a probe reaches the stdlib's `runtime` and `env` through, written
-- as the directory `spRuntimeDep` of the scratch directory and returned as that
-- directory's absolute path.  Its modules are named `rt` and `sys`
-- (`runtimeShimModule`, `envShimModule`) and never `runtime` or `env`: the
-- package's own root is searched before the stdlib, so a module of either name
-- would re-export itself.  The package re-exports rather than copies, so a type
-- of `runtime` has the one identity it has everywhere.
writeProbeShim : ScratchProbe -> <IO> Result String String
writeProbeShim probe =
  let dir = joinPath probe.spTmpDir probe.spRuntimeDep
  match makeDirAll dir
    Err e => Err "native probe scratch manifest: could not create \{display e}"
    Ok _ => match firstWriteError [
      (
        joinPath dir "medaka.toml",
        "[package]\nname = \"\{probe.spRuntimeDep}\"\n",
      ),
      (joinPath dir "rt.mdk", "export import runtime.*\n"),
      (joinPath dir "sys.mdk", "export import env.*\n"),
    ]
      Some e => Err e
      None => Ok (canonicalOrSelf dir)

-- The libraries a probe's scratch manifest carries as root lines.  A probe that
-- is linked ([spLinks]) reads the target's plan and prints its notes; any other
-- probe carries none, and its graph has been judged for faults by the load.
scratchLibs : ScratchProbe ->
  String ->
  PackageGraph ->
  <IO> Result String (List (String, String))
scratchLibs probe home g
  | probe.spLinks = do
    (_, plan) <- judgedPlanOf (PlanSite (buildCc ()) probe.spTmpDir home) g
    let _ = noteOnce plan.lpNotes
    Ok (map scratchLibRoot plan.lpLibs)
  | otherwise = Ok []

-- The notes a native test build already printed: the engines build one probe
-- per file and kind, each reading the same target plan, and a note says its
-- one thing once.
printedNotes : Ref (List String)
printedNotes = Ref []

noteOnce : List String -> <IO> Unit
noteOnce notes = each noteOne notes

noteOne : String -> <IO> Unit
noteOne note =
  if elem note !printedNotes then
    ()
  else
    printedNotes := note :: !printedNotes
    ePutStrLn note

-- The C compiler a native build and its library probes run: `CC`, or clang.
buildCc : Unit -> <IO> String
buildCc () = envOr "CC" "clang"

-- The medaka install's root: `MEDAKA_ROOT`, or when that is unset or empty the
-- running binary's own directory.
installedRoot : Unit -> <IO> String
installedRoot () = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())

-- The canonical stdlib directory of the medaka install.  `lintStdlibDir` and
-- the language server's stdlib directory spell it as given, and the lint and
-- LSP import graphs may not reach `build_cmd` for this.
installedStdlib : Unit -> <IO> String
installedStdlib () = joinPath (canonicalOrSelf (installedRoot ())) "stdlib"

-- Why a native probe has no scratch manifest: the target project's packages
-- are invalid (the fault as `check` words it) or its libraries cannot be
-- linked (the fault as `build` words it), or the manifest cannot be made
-- (why).  Both are failures, printed differently, not failure and success.
-- lint-disable-next-line rule-clone-type
public export data ScratchManifestError =
  | TargetPackages String
  | ScratchFailure String
  deriving (Eq, Debug)

-- The probe a scratch manifest is written for: the project name it carries,
-- the target the user gave, the generated name of the runtime dependency, the
-- scratch directory, and whether the probe is linked with the target's
-- libraries.
public export data ScratchProbe = ScratchProbe {
  spName : String,
  spTarget : String,
  spRuntimeDep : String,
  spTmpDir : String,
  spLinks : Bool,
}

scratchDepExists : String -> List (String, String) -> Bool
scratchDepExists _ [] = False
scratchDepExists wanted ((name, _) :: rest) =
  name == wanted || scratchDepExists wanted rest

-- The scratch project's manifest: its [project] name, its `[dependencies]`
-- as (name, path) and its `[foreign-libraries]` as (name, directory).
export
scratchManifestText : String ->
  List (String, String) ->
  List (String, String) ->
  String
scratchManifestText projectName deps libs = stringConcat [
  "[project]\nname = \"",
  projectName,
  "\"\n",
  renderScratchSection "dependencies" (map scratchLine deps),
  renderScratchSection "foreign-libraries" (map scratchLine libs),
]

renderScratchSection : String -> List String -> String
renderScratchSection _ [] = ""
renderScratchSection title lines =
  stringConcat ["\n[", title, "]\n", joinNl lines, "\n"]

scratchLine : (String, String) -> String
scratchLine (name, value) = keyValueLine name value

-- A library of the plan as a root line's name and directory: the directory made
-- absolute (`""` for none), so no reader of the scratch manifest resolves it
-- against the scratch project.
scratchLibRoot : ForeignLib -> <IO> (String, String)
scratchLibRoot lib =
  (lib.flName, if lib.flDir == "" then "" else canonicalOrSelf lib.flDir)

-- Best-effort removal of every entry the build staged in the scratch dir: the
-- flat files, and the directories a native probe stages (its shim package).
removeEntries : String -> List String -> <IO> Unit
removeEntries _ [] = ()
removeEntries dir (n :: rest) =
  removeEntry dir n
  removeEntries dir rest

-- One staged entry.  `removeFile` unlinks a file or a symbolic link itself and
-- refuses a directory, so only a refused entry can be one, and it is entered
-- (`cleanupTempDir`, the recursion) only when its real path is directly under
-- `dir`'s own: a link whose unlink failed resolves elsewhere and is left, so the
-- teardown never leaves the scratch dir.
removeEntry : String -> String -> <IO> Unit
removeEntry dir n =
  let path = joinPath dir n
  match removeFile path
    Ok _ => ()
    Err _ =>
      if canonicalOrSelf path == joinPath (canonicalOrSelf dir) n then
        cleanupTempDir path

-- Tear the scratch dir down, its subdirectories with it, so a build leaks nothing into the
-- scratch root.  Every Result is discarded on purpose: a cleanup failure must never fail an
-- otherwise-good build.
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
-- stays self-contained.  The root is listed in-process and `find` is handed
-- only the `medaka_build_*` entries, and is not run when there are none: a
-- scratch root other tools share can hold tens of thousands of entries, and
-- `find` stats every one of them (~155 ms of CPU per build at 58,000).
--
-- BEST-EFFORT: the sweep must never fail or slow a build.  Every failure mode —
-- `find` absent, a foreign user's dir we cannot remove, a dir another process
-- removed mid-sweep — is swallowed (the Err arm is (), and cleanupTempDir already
-- discards every Result).  A leaked dir holds the files a build stages (program.ll,
-- the gc probe, a stub .mdk / obj) and a native probe's shim package directory, so
-- cleanupTempDir tears it down exactly as for a live build.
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

-- `find` without `-H`: a `medaka_build_*` symlink is not a directory to it,
-- so the sweep never follows one out of the root.
sweepRoot : String -> <IO> Unit
sweepRoot root = match listDir root
  Err _ => ()
  Ok names => match filter (startsWith "medaka_build_") names
    [] => ()
    built =>
      let findArgs =
        map (joinPath root) built
          ++ ["-maxdepth", "0", "-type", "d", "-mmin", "+360"]
      match runCommand "find" findArgs
        Ok (_, out, _) => sweepEachStale (filter (/= "") (split "\n" out))
        Err _ => ()

sweepEachStale : List String -> <IO> Unit
sweepEachStale [] = ()
sweepEachStale (d :: rest) =
  cleanupTempDir d
  sweepEachStale rest

-- ---- Boehm GC flag detection (GC_PREFIX → vendored → pkg-config → brew → bare -lgc) ----
-- Returns Some (cflags, libs) or None.  GC_PREFIX, when set, names a Boehm GC
-- install prefix directly and skips every other probe.  Otherwise the vendored
-- libgc comes first: `bdwgc/prefix` under runtimeDir, the runtime this build
-- compiles, as runtime/bdwgc/build.sh installs it.  tmpDir is the caller's
-- per-invocation scratch dir (the bare-lgc probe is staged inside it).
detectGC : String -> String -> String -> <IO> Option (List String, List String)
detectGC cc runtimeDir tmpDir =
  let gcPrefix = envOr "GC_PREFIX" ""
  let vendored = joinPath runtimeDir "bdwgc/prefix"
  if gcPrefix /= "" then
    detectGCPrefix gcPrefix
  else if fileExists (joinPath vendored "include/gc.h") then
    detectGCPrefix vendored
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
  else match ccVersion cc
    Ok (0, out, _) => if contains "clang" out then ltoLinker cc out else None
    -- fail-open-by-design: a compiler that cannot report its version gets the
    -- plain link, which is what it got before ThinLTO existed.
    _ => None

ltoLinker : String -> String -> <IO> Option (List String)
ltoLinker cc version =
  if onDarwin () then
    Some []
  else if lldBeside version then
    Some lldLinkFlags
  else
    lldFlags cc

lldLinkFlags : List String
lldLinkFlags = ["-fuse-ld=lld"]

-- Whether an `ld.lld` stands in the directory the clang of [version] is
-- installed in.  Clang always searches that directory, so it then resolves some
-- `ld.lld`, and `-print-prog-name`, a clang start of about 20 ms, need not ask.
lldBeside : String -> <IO> Bool
lldBeside version = match installedDir version
  Some dir if startsWith "/" dir => isSome (findProgram (joinPath dir "ld.lld"))
  _ => False

lldFlags : String -> <IO> Option (List String)
lldFlags cc = match runCommand cc ["-print-prog-name=ld.lld"]
  Ok (0, out, _) =>
    let path = trimAscii out
    if startsWith "/" path && fileExists path then Some lldLinkFlags else None
  -- fail-open-by-design: no lld is the plain link, not an error.
  _ => None

-- The linker of a link that is not ThinLTO's: the lld beside the clang when
-- there is one, as the ThinLTO link takes it, and else the system's.  The
-- probe of a compiler test is some 190 objects, and lld links it in a quarter
-- of the CPU time GNU ld takes.  Darwin's linker is its own.  MEDAKA_NO_LLD
-- (any non-empty value) keeps the system's.
plainLinker : Option (List String) -> String -> <IO> List String
plainLinker (Some _) _ = []
plainLinker None cc = match ccVersion cc
  Ok (0, out, _) =>
    plainLinkFlags
      (envOr "MEDAKA_NO_LLD" "" /= "")
      (contains "clang" out && lldBeside out)
      onDarwin
  -- fail-open-by-design: a compiler that cannot report its version links as
  -- it did before lld was asked for.
  _ => []

-- `plainLinker`, given whether the system's linker is asked for, whether an
-- lld stands beside the clang, and the host's answer on being Darwin, asked
-- only when the first two leave lld.
plainLinkFlags : Bool -> Bool -> (Unit -> <e> Bool) -> <e> List String
plainLinkFlags kept beside darwin =
  if kept || not beside || darwin () then [] else lldLinkFlags

-- The compile flag every ThinLTO input takes.
ltoCflags : Option (List String) -> List String
ltoCflags None = []
ltoCflags (Some _) = ["-flto=thin"]

ltoLinkFlags : Option (List String) -> List String
ltoLinkFlags None = []
ltoLinkFlags (Some linker) = "-flto=thin" :: linker

-- The flags that have an lld ThinLTO link keep what it compiled under
-- [cacheDir], the object cache ("" for none), and read it back.  lld keys an
-- entry on a module's bitcode, on the symbols the link keeps of it and on its
-- own revision, and a link served from entries writes the binary it would
-- have written without them.  Without them every link compiles the runtime's
-- module again beside the program's, so a program built a second time, by
-- this tree or another, costs about a tenth of its first link.  lld prunes
-- the directory itself, by the policy.  A link that is not lld's takes none,
-- and so does a directory with a comma in its path, where `-Wl,` splits.
ltoCacheFlags : Option (List String) -> String -> List String
ltoCacheFlags (Some (_ :: _)) cacheDir =
  if cacheDir == "" || contains "," cacheDir then
    []
  else
    [
      "-Wl,--thinlto-cache-dir=\{joinPath cacheDir "thinlto"}",
      "-Wl,--thinlto-cache-policy=prune_after=48h:cache_size_bytes=1g",
    ]
ltoCacheFlags _ _ = []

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
keepIrOutcome path contents = match writeOutput path contents
  Ok _ => (Some path, [])
  Err e => (
    None,
    [
      mkDiag
        SevWarning
        keepIrFailedCode
        "could not keep IR at \{path}: \{hostTextAt path e}"
        None,
    ],
  )

-- What the emitter's stdout leaves out of the program a native build links,
-- when the program is split over several objects.  The order is the split's: a
-- prebuilt prelude object wins over units (`preludeObjOf`, `withUnitEmit`).
nativeIrScope : Unit -> <IO> Option String
nativeIrScope () =
  let object = preludeObjOf ()
  if object /= "" then
    Some "the program half only: the prelude's code is in \{object}"
  else if envOr "MEDAKA_BUILD_UNITS" "" == "1" then
    Some
      "the entry's unit only: every other unit was compiled apart (MEDAKA_BUILD_UNITS=1)"
  else
    None

-- [ir] with [scope] as a comment under its first line, which is the ABI version.
labelledIr : Option String -> String -> String
labelledIr None ir = ir
labelledIr (Some scope) ir = replaceFirst "\n" "\n; \{scope}\n" ir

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
--              set; the engine entries only (`runBuildNativeRoots`,
--              `runBuildWasmRoots`).
--   boStrictEmit = arms `MEDAKA_STRICT=1` for the emit subprocess only; the
--              engine entries only.
--   boProfile = which clang flags the link takes; native only.
--   boRealTarget = the sibling target a synthesized test entry drives, handed to
--              the emitter child; the engine entries only, the build verb
--              always unsets it.
--   boStandIns = the file of stand-in rows of a group build
--              (`driver/diagnostics.standInText`), handed to the emitter child
--              the same way; every other build hands it none.
--   boConfine = the binary holds itself to the manifest of its `main` before
--              `main` runs (`driver.confine_profile`); the build verb alone
--              sets it, and `--no-confine` unsets it.  Native only.
--   boHostProfile = the profile the emitter child checks the program against,
--              when it is not the selected one: a test probe's own host.
public export data BuildOptions = BuildOptions {
  boKeepIr : Bool,
  boQuietEmit : Bool,
  boStamp : Bool,
  boExtraRoots : List String,
  boStrictEmit : Bool,
  boProfile : BuildProfile,
  boRealTarget : Option String,
  boStandIns : Option String,
  boConfine : Bool,
  boHostProfile : Option TargetProfile,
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
  boStandIns = None,
  boConfine = False,
  boHostProfile = None,
}

-- The `BuildPaths` of a compiled engine's probe build: root, `medaka` and `cc`
-- come from the environment, the entry and output vary per caller.
export
probeBuildPaths : String -> String -> <IO> BuildPaths
probeBuildPaths input out =
  let root = installedRoot ()
  BuildPaths {
    bpRoot = root,
    bpMedaka = envOr "MEDAKA" (joinPath root "medaka"),
    bpCc = buildCc (),
    bpInput = input,
    bpOut = out,
  }

-- What `medaka test`'s compiled engines ask for: a probe link, with the child's
-- staleness check strict.
export
probeBuildOptions : BuildOptions
probeBuildOptions = { defaultBuildOptions |
  boStrictEmit = True,
  boProfile = BuildProbe,
}

-- target = TNative (LLVM/clang) | TWasm (WasmGC + wasm-tools)
-- options = this verb path honours only `boKeepIr`, `boQuietEmit`, `boStamp`
--           and `boConfine` (wasm: `boKeepIr` and `boQuietEmit`); every other field is ignored
--           and exists for the engine entries `runBuildNativeRoots` and
--           `runBuildWasmRoots`.  Both verb paths pass `boRealTarget = None` to
--           `runEmitterFor`: the sibling target stays unset there.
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
runBuild target paths options frontGate =
  let fault = orElseWith (outputPathFault paths.bpInput paths.bpOut) (_ =>
    keptIrFault target paths options.boKeepIr)
  match fault
    Some why => buildErr why
    None =>
      sweepStaleTempDirs ()
      match target
        TNative => runBuildNative paths options frontGate
        TWasm => runBuildWasm paths options frontGate

-- Why a program built from [input] cannot be written to [out], or `None`.  An
-- entry with no `.mdk` suffix, a script, is its own default output, and a link
-- step replaces whatever file it is given.  A source named `.mdk` alone has no
-- default output, and the loader refuses it by its name.
export
outputPathFault : String -> String -> <IO> Option String
outputPathFault input out
  | baseOf input == ".mdk" = None
  | canonicalOrSelf out == canonicalOrSelf input =
    Some
      "error: the program would replace its own source `\{input}`; name another file with `-o`"
  | otherwise = outputFault "-o" out

-- Why nothing can be built at [out], the value of [flag], or `None`.
export
outputFault : String -> String -> <IO> Option String
outputFault flag out
  | out == "" = Some "error: `\{flag}` is empty; give it the name of a file"
  | isDir out == Ok True =
    Some
      "error: cannot write `\{out}`: it is a directory; name a file in it with `\{flag}`"
  | isDir (dirname out) /= Ok True =
    Some
      "error: cannot write `\{out}`: there is no directory `\{dirname out}`; create it, or give `\{flag}` another path"
  | endsWith ".mdk" out && fileExists out =
    Some
      "error: `\{out}` is a source file, which the program would replace; name another file with `\{flag}`"
  | holdsOtherThanBuilt out =
    Some
      "error: `\{out}` exists and is not something `medaka build` made; remove it, or name another file with `\{flag}`"
  | otherwise = match linkFault out
    Err why => Some (couldNotWrite out why)
    Ok _ => None

-- Is there a file at [out] that is neither empty nor a program, an object or a
-- Wasm module, by its first four bytes?  One that cannot be read is left to the
-- write itself to judge, and a link gives way to the program while the file it
-- names stays.
holdsOtherThanBuilt : String -> <IO> Bool
holdsOtherThanBuilt out = match statFile out
  Ok (size, _, True, _) if size > 0
    && isSymlink out /= Ok True => match withReader out (r => read r 4)
    Ok head => not (elem (toList (toArray head)) builtHeads)
    Err _ => False
  _ => False

-- ELF; Mach-O, thin and universal; a Wasm module; LLVM bitcode, bare and wrapped.
builtHeads : List (List Int)
builtHeads = [
  [0x7f, 0x45, 0x4c, 0x46],
  [0xcf, 0xfa, 0xed, 0xfe],
  [0xca, 0xfe, 0xba, 0xbe],
  [0x00, 0x61, 0x73, 0x6d],
  [0x42, 0x43, 0xc0, 0xde],
  [0xde, 0xc0, 0x17, 0x0b],
]

-- The refusal of a build whose kept IR would take the place of its own source,
-- an entry that has no `.mdk` suffix.
keptIrFault : BuildTarget -> BuildPaths -> Bool -> <IO> Option String
keptIrFault target paths keepIr =
  let kept = keptIrPath target paths.bpOut
  if effectiveKeepIr keepIr
    && canonicalOrSelf kept == canonicalOrSelf paths.bpInput then
    Some
      "error: the kept IR would replace the source `\{paths.bpInput}`; name another file with `-o`"
  else
    None

-- Where `--keep-ir` leaves the IR of the program built at [out].
keptIrPath : BuildTarget -> String -> String
keptIrPath TNative out = out ++ ".ll"
keptIrPath TWasm out = out ++ ".wat"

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
-- Under `MEDAKA_BUILD_BUILDER=1` a program of a development tree's own project
-- is emitted by the tree's builder, as a test's probe is (`builderOf`), and
-- whole by this compiler's own emitter when the builder does not build it.
runBuildNativeIn : BuildPaths ->
  String ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildNativeIn paths tmpDir options frontGate =
  let asked = { defaultBuildOptions |
    boKeepIr = options.boKeepIr,
    boQuietEmit = options.boQuietEmit,
    boStamp = options.boStamp,
    boConfine = options.boConfine,
  }
  let builder =
    if envOr builderBuildEnv "" == "1" then
      builderOf paths asked (Some paths.bpInput)
    else
      None
  match builder
    None => runBuildNativeRootsGo paths tmpDir asked frontGate None
    Some probe =>
      match runBuildNativeRootsGo paths tmpDir asked frontGate (Some probe)
        Ok report => Ok report
        Err report =>
          let why = optionOr "" (head (lines report.status))
          ePutStrLn
            "medaka build: the builder did not build \{paths.bpInput} (\{why}); this compiler's own emitter builds it"
          runBuildNativeRootsGo paths tmpDir asked frontGate None

-- Probe the C compiler before the link, so a missing/misconfigured `cc`
-- (respects CC — never hardcodes "clang") is diagnosed as such instead of
-- surfacing as an opaque "clang failed linking" from deep inside the link step
-- (issue #2514).  It runs after a successful emit, not before it: the emitter
-- child may be the build's front end, and a diagnostic about the program comes
-- before a complaint about a tool.  A build that declares a library runs it
-- before the library probes (`linkInputsOf`), which run the same compiler: a
-- missing tool is not the library's fault.
probeClang : String -> <IO> Option Unit
probeClang cc = match ccVersion cc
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
runBuildNativeRoots paths tmpDir options = underNoProfile
  (_ => match builderProbe paths options
    None => runBuildNativeRootsGo paths tmpDir options None None
    Some probe =>
      match runBuildNativeRootsGo paths tmpDir options None (Some probe)
        Ok report => Ok report
        Err report =>
          let target = optionOr paths.bpInput (probeTarget options)
          let why = optionOr "" (head (lines report.status))
          ePutStrLn
            "medaka test: the builder did not build the probe of \{target} (\{why}); this compiler's own emitter builds it"
          runBuildNativeRootsGo paths tmpDir options None None)

-- ── a probe the builder emits ───────────────────────────────

-- A development tree's `medaka` is linked from units its builder emitted
-- (`test/build_native_medaka.sh`), and a store holds them.  The probe of a
-- test of a module of that tree is the same modules and a few more, so the
-- builder emits it too, under the environment the build gave it: every unit
-- the build made is found, with the object the last probe compiled of it, and
-- only the test's own modules are lowered.  The verdict on the test's source
-- is the one the test verb's own gate gave.  The probe's machine code is the
-- builder's, as the tree's `medaka` is.
data BuilderProbe = BuilderProbe {
  bbEmitter : String,
  -- the arguments of the `env` that runs it: what it unsets, then what it sets
  bbEnv : List String,
}

-- The file the build leaves beside its builder: the environment it emitted the
-- compiler's units under, a `NAME=value` a line.
builderEnvFile : String
builderEnvFile = "probe.env"

-- `MEDAKA_TEST_BUILDER=0` has every probe built whole by this compiler's own
-- emitter.
builderProbeEnv : String
builderProbeEnv = "MEDAKA_TEST_BUILDER"

-- `MEDAKA_BUILD_BUILDER=1` has `medaka build` hand a program to the builder
-- where a probe would be handed to it.  A build says so itself: its program
-- may be the thing under test, and then the tree's own emitter is what the
-- test is of.  `test/build_oracles.sh` sets it for the oracles, which are
-- programs over the compiler's own modules that a gate runs and does not
-- compare the machine code of.
builderBuildEnv : String
builderBuildEnv = "MEDAKA_BUILD_BUILDER"

-- The builder a probe built under [options] is emitted by, when there is one.
builderProbe : BuildPaths -> BuildOptions -> <IO> Option BuilderProbe
builderProbe paths options = builderOf paths options (probeTarget options)

-- The builder the program that stands for the file [target] is emitted by,
-- when there is one: nothing in the environment chose an emitter or a way to
-- split the program, the tree holds a builder and the environment of its last
-- emission, and the file's project names its trap sites from the tree's
-- root, as the build names the compiler's.  Under any other root a module's
-- unit would be another than the build's, kept under a name only this path
-- gives.  A program built to hold itself reads the same units: the profile is
-- in the entry's unit alone (`tools.emit_units.KeyConfig`).
builderOf : BuildPaths ->
  BuildOptions ->
  Option String ->
  <IO> Option BuilderProbe
builderOf paths options target =
  let root = paths.bpRoot
  let dir = joinPath (joinPath root ".medaka") "builder"
  let emitter = joinPath dir "medaka_emitter"
  let chosen =
    envOr "MEDAKA_EMITTER" "" /= ""
      || envOr "MEDAKA_BUILD_UNITS" "" /= ""
      || envOr builderProbeEnv "" == "0"
      || envOr "MEDAKA_NO_OBJ_CACHE" "" /= ""
      || preludeObjOf () /= ""
      || options.boKeepIr
  if chosen || not (fileExists emitter) then
    None
  else do
    real <- target
    project <- findProjectRoot (entryDirOf (joinPath root "stdlib") real)
    base <- match manifestSiteRoot project
      Ok (Some rel) => Some (canonicalOrSelf (joinPath project rel))
      _ => None
    text <- toOption (readFile (joinPath dir builderEnvFile))
    let set = filter isBuilderSetting (splitOnChar '\n' text)
    if base == canonicalOrSelf root && not (isEmpty set) then
      Some
        BuilderProbe {
          bbEmitter = emitter,
          -- A probe lowers its own few modules: a second lowering process
          -- costs more than it saves.
          bbEnv =
            ["-u", targetProfileEnv, "-u", preludeCompilerEnv, "MEDAKA_STRICT="]
              ++ set
              ++ ["MEDAKA_UNIT_JOBS=1"],
        }
    else
      None

-- A file the probe built under [options] stands for: the target of a test's
-- own probe, or the first of a group's.
probeTarget : BuildOptions -> <IO> Option String
probeTarget options = match (options.boRealTarget, options.boStandIns)
  (Some real, _) => Some real
  (None, Some rowsFile) => do
    text <- toOption (readFile rowsFile)
    rows <- toOption (standInRows text)
    match omKeys rows
      copy :: _ => omLookup copy rows
      [] => None
  (None, None) => None

-- Whether [line] sets a variable of the compiler's own: `env` runs anything
-- else as a command.
isBuilderSetting : String -> Bool
isBuilderSetting line = match splitOnce "=" line
  Some (name, _) =>
    startsWith "MEDAKA_" name
      && all
        (c => c == '_' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9')
        (chars name)
  None => False

-- Run [build] with no target profile selected, then restore the selection.  The
-- callers are `medaka test`'s compiled engines: the project profile gates the
-- test verb's own typecheck, and the synthesized probe entries they build are
-- an engine detail that runs under no profile, so the child is handed none.
underNoProfile : (Unit -> <IO> a) -> <IO> a
underNoProfile build =
  let held = !selectedProfile
  selectedProfile := None
  let res = build ()
  selectedProfile := held
  res

-- `runBuildNativeRoots` with the emitter child's front-end gate selectable
-- (`runBuild`'s `frontGate`); the exported entry never selects it.  With a
-- [builder] it emits the program, as units.
runBuildNativeRootsGo : BuildPaths ->
  String ->
  BuildOptions ->
  Option GateAsk ->
  Option BuilderProbe ->
  <IO> Result BuildReport BuildReport
runBuildNativeRootsGo paths tmpDir options frontGate builder =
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
  let inputHome = entryDirOf stdlibDir inputAbs
  let inputRoots = targetEntryRoots stdlibDir inputAbs ++ options.boExtraRoots
  -- Stage the IR inside THIS invocation's private scratch dir (makeTempDir).  It
  -- must not be /tmp/medaka_build_<output basename>.ll, which is only
  -- basename-unique in a GLOBAL directory — concurrent builds writing the same
  -- output basename (very common: `-o <tmpdir>/out`) overwrite each other's IR.
  let llPath = joinPath tmpDir "program.ll"
  let emitArgsBase =
    [runtimeP, preludeP, inputAbs] ++ inputRoots ++ [compilerDir, stdlibDir]
  let emitter2 = match builder
    Some probe => probe.bbEmitter
    None => envOr "MEDAKA_EMITTER" (defaultMedakaEmitter ())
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
  let (emitProg3, emitArgs3) =
    if useNative && isNone builder then
      withPreludeCompiler emitProg2 emitArgs2
    else
      (emitProg2, emitArgs2)
  -- A prebuilt prelude object and units are two ways to split the program, and
  -- the object wins: its link line names no unit.
  let (emitProg4, emitArgs4) =
    if (isSome builder || envOr "MEDAKA_BUILD_UNITS" "" == "1")
      && preludeObjOf () == "" then
      withUnitEmit (joinPath tmpDir "units") emitProg3 emitArgs3
    else
      (emitProg3, emitArgs3)
  -- Innermost, so what the builder is given stands over what the steps above
  -- set for this compiler's own emitter.
  let (emitProg, emitArgs) = match builder
    Some probe => ("env", probe.bbEnv ++ [emitProg4] ++ emitArgs4)
    None => (emitProg4, emitArgs4)
  -- The build's packages and the libraries they declare are judged before the
  -- emitter runs, so a fault in them prints alone.
  let place = EntryPlace {
    epStdlibDir = stdlibDir,
    epInput = inputAbs,
    epHome = inputHome,
  }
  match linkInputsOf frontGate paths tmpDir place
    Err status => buildErr status
    Ok (projRoot, plan) =>
      -- A note goes to stderr before the emitter's own lines on the plain
      -- route; the `--json` route keeps stderr empty and carries it on the
      -- report.
      each ePutStrLn (if options.boQuietEmit then [] else plan.lpNotes)
      let planNotes =
        if options.boQuietEmit then
          map (n => mkDiag SevWarning WFfiLibDirUnused n None) plan.lpNotes
        else
          []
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
      withPlanNotes
        planNotes
        (match emitRes
          Err e =>
            buildErr "error: could not run the emitter `\{emitProg}`: \{e}"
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
                  let res =
                    clangLink
                      LinkJob {
                        ljCc = cc,
                        ljRtC = rtC,
                        ljLlPath = llPath,
                        ljOut = outPath,
                        ljInput = inputAbs,
                        ljTmpDir = tmpDir,
                        ljProfile = options.boProfile,
                        ljEmitAgain =
                          _ =>
                            match (runEmitterFor
                              frontGate
                              options
                              diagPath
                              emitProg
                              emitArgs)
                              Ok (0, _, _) => True
                              _ => False,
                      }
                      projRoot
                      plan.lpLibs
                      options.boStamp
                  let (keptIr, keepNotes) =
                    if effectiveKeepIr options.boKeepIr then
                      keepIrOutcome
                        (keptIrPath TNative outPath)
                        (labelledIr (nativeIrScope ()) ir)
                    else
                      (None, [])
                  withEnvelopeOk
                    envelope
                    (withIrScope
                      (nativeIrScope ())
                      (withBuildNotes keptIr "" keepNotes res)))

-- Where a build's entry lies: the stdlib directory, the entry's absolute path,
-- and the directory its package is found from.
data EntryPlace = EntryPlace {
  epStdlibDir : String,
  epInput : String,
  epHome : String,
}

-- What `build` judges before any target-specific step, on either target: the
-- graph of the packages, with every key of their manifests (`site-root` and
-- `[foreign-libraries]` among them), for a `build` whose emitter child runs the
-- front gate ([frontGate] `Some`).  A fault is the status `check` prints for
-- it, and ends the build.  The `--json` route leaves it to the child, whose
-- envelope carries it (`R-PACKAGE-MANIFEST`): printing it here would turn it
-- into `R-BUILD-FAILED`.  `Ok None` = no graph to plan from.
judgedFirst : Option GateAsk ->
  EntryPlace ->
  <IO> Result String (Option PackageGraph)
judgedFirst None _ = Ok None
judgedFirst (Some ask) place = match targetGraph place.epStdlibDir place.epInput
  Err fault => if ask.askDiagJson then Ok None else Err fault
  Ok g => Ok (Some g)

-- The package graph of the entry [input] over the roots a build of it searches,
-- or the fault's text.
targetGraph : String -> String -> <IO> Result String PackageGraph
targetGraph stdlibDir input =
  match packageGraphOfTyped (targetSearchRoots stdlibDir input) input
    Err fault => Err (loadErrorMessage fault)
    Ok (_, g) => Ok g

-- The libraries a native build of the entry [input] links, in link order, or
-- the fault of its packages.
export
linkedLibraries : String -> String -> <IO> Result String (List ForeignLib)
linkedLibraries stdlibDir input = do
  g <- targetGraph stdlibDir input
  (_, plan) <- planOfGraph "" g
  Ok plan.lpLibs

-- The directory of the build's root package, which the provenance stamp reads,
-- and the plan of the link.  A library the linker does not find is its own
-- error; a line that cannot name a library or a directory is the graph's fault,
-- and the plan's own reading of it is a refusal the graph has already made.
--
-- A build with no front gate is a native test engine's probe, built in a
-- scratch project whose manifest `scratchProbeManifest` wrote the target's
-- libraries into: its plan is read here and judged nothing more.  It is the
-- front gate that selects this route, not the absence of a graph: the `--json`
-- route's `Ok None` leaves a fault of the packages to its child.
linkInputsOf : Option GateAsk ->
  BuildPaths ->
  String ->
  EntryPlace ->
  <IO> Result String (String, LinkPlan)
linkInputsOf None _ _ place = do
  g <- targetGraph place.epStdlibDir place.epInput
  planOfGraph place.epHome g
linkInputsOf frontGate paths tmpDir place = match judgedFirst frontGate place
  Err status => Err status
  -- The `--json` route leaves a fault of the packages to its child.
  Ok None => Ok (place.epHome, emptyLinkPlan)
  Ok (Some g) => judgedPlanOf (PlanSite paths.bpCc tmpDir place.epHome) g

-- The root package's directory and the libraries of the link of the packages
-- [g]; [home] stands for a graph with no root.
planOfGraph : String -> PackageGraph -> <IO> Result String (String, LinkPlan)
planOfGraph home g =
  let root = match graphPackages g
    r :: _ => r
    [] => home
  match linkPlanOf g
    Err why => Err "error: \{why}"
    Ok plan => Ok (root, plan)

-- Where a plan's libraries are probed: the C compiler, the scratch directory it
-- probes in, and the directory standing for a graph with no root.
data PlanSite = PlanSite { psCc : String, psTmpDir : String, psHome : String }

-- `planOfGraph`, with each library probed at [site].
judgedPlanOf : PlanSite -> PackageGraph -> <IO> Result String (String, LinkPlan)
judgedPlanOf site g = do
  (root, plan) <- planOfGraph site.psHome g
  let manifest = "\{root}/medaka.toml"
  if not (isEmpty plan.lpLibs) && isNone (probeClang site.psCc) then
    Err (clangMissingError site.psCc)
  else match foreignLibErr site.psCc site.psTmpDir manifest plan.lpLibs
    Some why => Err why
    None => Ok (root, plan)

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
-- An unset MEDAKA_WASM_EMITTER is an error naming the variable and the fix.
-- There is no fallback to `medaka run <entry>`: `medaka` is whatever `envOr
-- "MEDAKA" "medaka"` resolves to, a PATH-relative name by default and not this
-- process's own directory, so a failed fallback names neither.
-- Args mirror the LLVM root set: the COMPILED binary takes positional
-- <runtime> <core> <entry> <inputDir> <compiler> <stdlib> (the wasm entry takes
-- any number of roots after the entry).
runBuildWasm : BuildPaths ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildWasm paths options frontGate =
  withBuildScratch (tmpDir => runBuildWasmIn paths tmpDir options frontGate)

-- The build verb's root set and options, as `runBuildNativeIn` gives the native
-- verb: no extra roots and no sibling target.
runBuildWasmIn : BuildPaths ->
  String ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildWasmIn paths tmpDir options frontGate =
  runBuildWasmRootsGo
    paths
    tmpDir
    { defaultBuildOptions |
      boKeepIr = options.boKeepIr,
      boQuietEmit = options.boQuietEmit,
    }
    frontGate

-- The wasm twin of `runBuildNativeRoots`, for `medaka test`'s wasm engine: its
-- synthesized entry sits in a scratch dir, so `boExtraRoots` carries the real
-- project's roots, `boRealTarget` the file the entry stands for, and
-- `boStrictEmit` arms `MEDAKA_STRICT=1` for the emitter child.  Like the native
-- entry it runs under no target profile.
export
runBuildWasmRoots : BuildPaths ->
  String ->
  BuildOptions ->
  <IO> Result BuildReport BuildReport
runBuildWasmRoots paths tmpDir options =
  underNoProfile (_ => runBuildWasmRootsGo paths tmpDir options None)

-- The front-end gate runs in the wasm emitter child, so an unset or missing
-- `MEDAKA_WASM_EMITTER`, or a missing `wasm-tools`, is reported before any
-- diagnostic about the program: without the emitter there is no gate.
runBuildWasmRootsGo : BuildPaths ->
  String ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildWasmRootsGo paths tmpDir options frontGate =
  let root = paths.bpRoot
  let inputAbs = paths.bpInput
  let outPath = paths.bpOut
  let runtimeP = joinPath root "stdlib/runtime.mdk"
  let preludeP = joinPath root "stdlib/core.mdk"
  let compilerDir = joinPath root "compiler"
  let stdlibDir = joinPath root "stdlib"
  -- P0-13: see the comment on runBuildNative's inputRoots — same fix.
  let inputRoots = targetEntryRoots stdlibDir inputAbs ++ options.boExtraRoots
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
  let place = EntryPlace {
    epStdlibDir = stdlibDir,
    epInput = inputAbs,
    epHome = entryDirOf stdlibDir inputAbs,
  }
  let early = match judgedFirst frontGate place
    Err status => Some status
    Ok _ => edgeOutErr
  match early
    Some status => buildErr status
    None =>
      if wasmEmitter == "" then
        buildErr ("error: " ++ wasmEmitterUnset "--target wasm")
      else if not (fileExists wasmEmitter) then
        buildErr ("error: " ++ wasmEmitterMissing wasmEmitter)
      else match probeWasmTools ()
        None =>
          buildErr "error: wasm-tools not found on PATH; \{wasmToolsRemedy}"
        Some _ =>
          let (emitProg, emitArgs) =
            if options.boStrictEmit then
              withStrictEmit wasmEmitter emitArgsBase
            else
              (wasmEmitter, emitArgsBase)
          match runEmitterFor frontGate options diagPath emitProg emitArgs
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
                        keepIrOutcome (keptIrPath TWasm outPath) wat
                      else
                        (None, [])
                    withEnvelopeOk
                      envelope
                      (withBuildNotes keptIr "" keepNotes res)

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
probeWasmTools _ = if toolReachable "wasm-tools" then Some () else None

-- Whether `<tool> --version` exits 0.
-- fail-open-by-design: any non-clean version check reports the tool absent, the
-- same as a spawn failure.
export
toolReachable : String -> <IO> Bool
toolReachable tool = match runCommand tool ["--version"]
  Ok (0, _, _) => True
  _ => False

-- The sentences a missing wasm emitter or `wasm-tools` earns.  `medaka build`
-- and `medaka test --engines wasm` name the verb differently and share the
-- rest, so each caller supplies its own stem.
export
wasmEmitterUnset : String -> String
wasmEmitterUnset verb =
  "\{verb} needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"

export
wasmEmitterMissing : String -> String
wasmEmitterMissing path =
  "MEDAKA_WASM_EMITTER points to a missing binary: \{path}; build it with `sh test/wasm/build_wasm_oracle.sh`"

export
wasmToolsRemedy : String
wasmToolsRemedy = "install it with `cargo install wasm-tools`"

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
wasmAssemble watPath outPath inputAbs = finishedAt (dirOf
  watPath) outPath (made => do
  _ <- mapErr
    (e => "error: assembling \{inputAbs} failed\n\{e}")
    (runCommandOk "wasm-tools" ["parse", watPath, "-o", made])
  _ <- mapErr
    (e => "error: validating \{outPath} failed\n\{e}")
    (runCommandOk "wasm-tools" ["validate", "--features=all", made])
  _ <- mapErr
    (e => "error: stripping \{outPath} failed\n\{e}")
    (runCommandOk "wasm-tools" ["strip", "--all", made, "-o", made])
  Ok "built \{inputAbs} -> \{outPath}")

-- Have [make] build a file in the scratch directory [tmpDir], and put it at
-- [outPath] once it is whole: a step that fails or is killed leaves what was at
-- [outPath] as it was.  The file is made under [outPath]'s own base name, which a
-- linker may record in it.  A pipe or a device is no file to replace, so [make]
-- is given it to write to.
finishedAt : String ->
  String ->
  (String -> <IO> Result String String) ->
  <IO> Result BuildReport BuildReport
finishedAt tmpDir outPath make =
  let made = if isSpecial outPath then Ok outPath else stagedName tmpDir outPath
  let result = do
    path <- mapErr (couldNotWrite outPath) made
    status <- make path
    () <- if path == outPath then
      Ok ()
    else
      mapErr (couldNotWrite outPath) (placeFile path outPath)
    Ok status
  match result
    Err why => buildErr why
    Ok status => buildOk status

-- A new name in [tmpDir] for the file that will be at [outPath].
stagedName : String -> String -> <IO> Result String String
stagedName tmpDir outPath = do
  dir <- mapErr display (createDirIn tmpDir)
  Ok (joinPath dir (baseOf outPath))

-- Whether something other than a file or a directory has the name [path].
isSpecial : String -> <IO> Bool
isSpecial path = match statFile path
  Ok (_, isDirectory, isFile, _) => not (isDirectory || isFile)
  Err _ => False

-- An edge build's `-o` is judged before anything is emitted: the loader files are
-- named from it, so a name that is not `.wasm`, or whose loaders would overwrite
-- the host module copy (`medaka_host.mjs`) or the other loader form (`<x>.bytes.mjs`),
-- must leave nothing behind.  So must one where a file no build wrote has a loader's
-- name.  `None` is also what every other profile gets.
edgeOutPathError : String -> <IO> Option String
edgeOutPathError outPath = do
  p <- !selectedProfile
  if isNone (edgeLoader p "") then
    None
  else
    orElseWith (edgeOutNameError p outPath) (_ =>
      findMap (edgeTaken p) (edgeFiles outPath))

-- The files an edge build writes beside [outPath], each with what tells a file
-- of that name an earlier build wrote.
edgeFiles : String -> List (String, String -> Bool)
edgeFiles outPath =
  let base = chopExt outPath
  [
    (base ++ ".mjs", isEdgeLoader),
    (base ++ ".bytes.mjs", isEdgeLoader),
    (
      joinPath (dirOf outPath) "medaka_host.mjs",
      startsWith "// medaka_host.mjs ",
    ),
  ]

-- The refusal of a build whose loader would take the place of the file [path]
-- that no build wrote.  A link of that name is `linkFault`'s to judge.
edgeTaken : TargetProfile -> (String, String -> Bool) -> <IO> Option String
edgeTaken p (path, written) =
  let own = match readFile path
    Ok text => written text
    Err _ => not (fileExists path)
  if own || isSymlink path == Ok True then
    None
  else
    Some
      "error: --target \{profileName p} writes a loader to `\{path}`, which is a file no build wrote; move it, or choose another `-o` name"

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
        "error: cannot read the wasm host module at `\{hostSrc}`: \{hostTextAt hostSrc e}; set MEDAKA_ROOT to your medaka checkout"
    Ok host =>
      firstWriteError
        (zip (map fst (edgeFiles outPath)) [sourceForm, bytesForm, host])

-- Why a build does not take the place of the symbolic link [path].  An output
-- file is the build's own and takes a link's place.  Written through, a link that
-- came with a checkout would choose a file outside the output directory for the
-- build to overwrite.  A link the system keeps stays, and so does a link to a
-- device, a pipe or a directory: `-o /dev/stdout` names one, whatever the
-- standard output is, and replacing it would take the name from every other
-- program.
linkFault : String -> <IO> Result String Unit
linkFault path = match isSymlink path
  Ok True =>
    if keptBySystem (canonicalOrSelf (dirOf path)) then
      Err
        "it is a symbolic link the system keeps, which a build neither writes through nor removes; name a file"
    else match statFile path
      Ok (_, _, False, _) =>
        Err
          "it is a symbolic link to something other than a file, and a build writes through no link"
      _ => Ok ()
  _ => Ok ()

-- Whether the canonical directory [holder] is one whose entries the system
-- makes: `/dev/stdout` and `/dev/fd/1` are links there.
keptBySystem : String -> Bool
keptBySystem holder =
  any
    (root => holder == root || startsWith (root ++ "/") holder)
    ["/dev", "/proc"]

-- [text] at an output path of the build, whole or not at all, and never through a
-- link.
writeOutput : String -> String -> <IO> Result String Unit
writeOutput path text = do
  linkFault path
  if isSpecial path then
    writeFile path text
  else
    mapErr snd (placeTexts [(path, text)])

-- The build error for an artifact that could not be written; [what] names it.
couldNotWrite : String -> String -> String
couldNotWrite what e = "error: could not write \{what}: \{hostTextAt what e}"

firstWriteError : List (String, String) -> <IO> Option String
firstWriteError [] = None
firstWriteError ((path, text) :: rest) = match writeOutput path text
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
  -- runs the emitter once more, for the units a damaged store no longer holds;
  -- whether it wrote them
  ljEmitAgain : Unit -> <IO> Bool,
}

-- STEP 2: clang the IR + C runtime + Boehm GC into a native binary.
--
-- FOREIGN LIBRARIES (the link plan, `driver/link_libraries.mdk`).  The
-- libraries were probed before the emitter ran (`foreignLibErr`); here they are
-- threaded onto the link as `-L<dir>`/`-l<name>` immediately after the object
-- inputs (so they can resolve the objects' undefined symbols) and before the GC
-- libs.  With NO libraries the flag list is `[]`, so the clang argv is
-- byte-identical to the pre-FFI one.
clangLink : LinkJob ->
  String ->
  List ForeignLib ->
  Bool ->
  <IO> Result BuildReport BuildReport
clangLink job projRoot libs stampBuild =
  match provenanceObject stampBuild job.ljCc job.ljTmpDir projRoot
    Err e => buildErr e
    Ok provObj => clangLinkGo job (libLinkFlags libs) provObj

-- `-L<dir>`/`-l<name>` for each library, in link order.  A library with no
-- search directory contributes `-l<name>` alone.
libLinkFlags : List ForeignLib -> List String
libLinkFlags [] = []
libLinkFlags (lib :: rest) =
  let here =
    if lib.flDir == "" then
      ["-l\{lib.flName}"]
    else
      ["-L\{lib.flDir}", "-l\{lib.flName}"]
  here ++ libLinkFlags rest

-- Pre-link existence probe for each foreign library; `None` when all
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
-- Cost: one trivial clang invocation per library.  A build whose packages
-- declare none pays nothing (the [] clause returns before the probe source is
-- even written).  [rootManifest] is the root package's manifest.
foreignLibErr : String ->
  String ->
  String ->
  List ForeignLib ->
  <IO> Option String
foreignLibErr _ _ _ [] = None
foreignLibErr cc tmpDir rootManifest libs =
  let probeC = joinPath tmpDir "ffi_lib_probe.c"
  match writeFile probeC "int main(void) { return 0; }\n"
    Err e => Some (couldNotWrite "the foreign-library probe source" e)
    Ok _ => foreignLibErrGo cc tmpDir rootManifest probeC libs

foreignLibErrGo : String ->
  String ->
  String ->
  String ->
  List ForeignLib ->
  <IO> Option String
foreignLibErrGo cc tmpDir rootManifest probeC xs0 = go xs0
  where
    go [] = None
    go (lib :: rest) =
      let probeOut = joinPath tmpDir "ffi_lib_probe.out"
      match runCommand cc ([probeC, "-o", probeOut] ++ libLinkFlags [lib])
        Err e =>
          Some
            "error: could not run \{cc} to check the foreign library `\{lib.flName}`: \{e}"
        -- bucket-adjacent, not fail-open and not converted: a probe failure here
        -- deliberately replaces the probe's own stderr with missingLibMsg, a
        -- purpose-built diagnostic naming the library/manifest line/searched
        -- dirs — intentional UX, not lost information.
        Ok (0, _, _) => go rest
        Ok (_, _, _) => Some (missingLibMsg rootManifest lib)

-- The missing-library diagnostic: names the library, where we looked, the
-- manifest line that declared it, and the edit to the root manifest
-- [rootManifest] that fixes it — instead of clang's bare `ld: library not found
-- for -lfoo`.  A library a dependency declares is searched for in no directory
-- of its own, so the edit is a root line: the dependency's directory spelled
-- from the root project when there is one (`flRemedy`).  Each other dependency
-- line of the name (`flAlso`) is named after it, since the deciding line is
-- not the only one a user may mean to change.
missingLibMsg : String -> ForeignLib -> String
missingLibMsg rootManifest lib =
  let name = lib.flName
  let searched =
    if lib.flDir == "" then
      "the linker's default search path"
    else
      "\{lib.flDir} or on the linker's default search path"
  let pointAt =
    "point the key `\{name}` under [foreign-libraries] in \{rootManifest} at the directory holding it, such as `\{keyValueLine name "vendor/lib"}`"
  let declaredAt =
    "it is declared at \{lib.flManifest}:\{intToString lib.flLine}"
  let fix =
    if lib.flManifest == rootManifest then
      pointAt
    else match lib.flRemedy
      NoRemedy => "\{declaredAt}; \{pointAt}"
      CacheEntry =>
        "\{declaredAt}, a package in the package cache, whose directory is not yours to point into; \{pointAt}"
      WriteDir dir =>
        "\{declaredAt}, whose directory is not searched; write `\{keyValueLine name dir}` under [foreign-libraries] in \{rootManifest}"
  "error [\{BFfiLibNotFound}]: foreign library `\{name}` not found in \{searched}; \{fix}\{joinWith "" (map alsoClause lib.flAlso)}"

-- `; it is also declared at <manifest>:<line> (`dir`)`, the directory left out
-- when the line wrote none.
alsoClause : OtherLine -> String
alsoClause o =
  let dir = match o.olDir
    None => ""
    Some d => " (`\{d}`)"
  "; it is also declared at \{o.olManifest}:\{intToString o.olLine}\{dir}"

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
  let asked = gitAsksOnly ++ ["-C", projRoot, "rev-parse", "--short", "HEAD"]
  match runCommand "git" asked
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
  let asked = gitAsksOnly ++ ["-C", projRoot, "status", "--porcelain"]
  match runCommand "git" asked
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
-- contents of medaka_rt.c and of every header beside it.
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
-- entry.  No cache problem — unset HOME, unwritable cache dir, an unreadable
-- runtime source, a failed mv, a damaged object (cachedWhole) — may ever fail
-- a build that would otherwise succeed.
--
-- Escape hatches: MEDAKA_NO_OBJ_CACHE (any non-empty value) disables it;
-- MEDAKA_CACHE_DIR relocates it; an explicit MEDAKA_RT_OBJ still wins outright,
-- so every existing CI caller (test/build_oracles.sh, the engines gates) is
-- byte-for-byte unaffected.

-- Where the object cache lives.  "" = no cache (disabled, or no home to put it
-- in).  Per-USER and shared across projects on purpose: the object is a pure
-- function of medaka_rt.c, its headers and the clang flags, identical for every
-- project on the machine, so a per-project `.medaka/` would store N identical copies and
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

-- An unreadable input disables object-cache reuse.  A compiler that cannot
-- report its version is keyed by its name alone.
rtObjCacheKey : String -> String -> String -> List String -> <IO> String
rtObjCacheKey cc rtC optFlag rtCflags =
  let flags = [optFlag, "-pthread"] ++ gcSectionsCflags ++ rtCflags
  let version = resultOr "" (ccVersionText cc)
  resultOr
    ""
    (runtimeDigest (debug (cc, version, flags)) (dirOf rtC) [baseOf rtC])

-- Resolve the cached runtime object, populating the cache on a miss.  Returns
-- the object path, or "" meaning "no cached object — compile the .c inline".
cachedRtObj : String -> String -> String -> List String -> <IO> String
cachedRtObj cc rtC optFlag rtCflags =
  let dir = objCacheDir ()
  if dir == "" then
    ""
  else
    let key = rtObjCacheKey cc rtC optFlag rtCflags
    if key == "" then
      ""
    else
      let objPath = joinPath dir "rt-\{key}.o"
      let hit = cachedWhole objPath
      if hit then
        -- Refresh the entry's mtime on every hit (best-effort; a failed touch
        -- costs nothing) so `sweepStaleObjCacheEntries` below ages out only
        -- entries that are genuinely unused, never one this box still hits on
        -- every build.
        bestEffort
          "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"
          (touchEach [objPath, cachedDigestPath objPath])
        objPath
      else
        populateRtObj cc rtC optFlag rtCflags dir objPath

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
                recordCached objPath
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
-- The sweep is nonetheless restricted to this cache's own entry names
-- (`rt-*.o`, the `vm-*.a`, `process-*.a` and `stdio-*.a` archives of
-- driver/build_vm_runtime.mdk, and the `.sha256` of each), because
-- MEDAKA_CACHE_DIR is a user-supplied path: a user may point it at a directory
-- that holds things medaka did not create, and deleting those would be silent
-- data loss no build has any business causing. A future entry class adds its own pattern here; that is a
-- deliberately larger obligation than a shape-agnostic sweep, and the smaller
-- one is not available to a cache that does not own its directory.
-- Every reader refreshes an entry's mtime on a HIT, so this can never sweep a
-- file this box is still actually using.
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
    dir, "-maxdepth", "1", "-type", "f", "(", "-name", "rt-*.o", "-o", "-name",
    "rt-*.o.sha256", "-o", "-name", "vm-*.a", "-o", "-name", "vm-*.a.sha256",
    "-o", "-name", "process-*.a", "-o", "-name", "process-*.a.sha256", "-o",
    "-name", "stdio-*.a", "-o", "-name", "stdio-*.a.sha256", ")", "-mtime",
    "+30", "-delete"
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
  match detectGC cc (dirOf rtC) tmpDir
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
          cachedRtObj cc rtC optFlag (gcCflags ++ ltoCflags lto)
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
      let unitFlags = [optFlag, "-pthread"] ++ gcSectionsCflags ++ gcCflags
      let cacheDir = objCacheDir ()
      let runtimeInputs = do
        process <- runtimeUnitArchive
          cc
          (dirOf rtC)
          "process"
          unitFlags
          cacheDir
          tmpDir
        stdio <- runtimeUnitArchive
          cc
          (dirOf rtC)
          "stdio"
          unitFlags
          cacheDir
          tmpDir
        vm <- linkVmRuntime cc (dirOf rtC) unitFlags cacheDir tmpDir
        -- A linker reads archives left to right, and the VM's extern
        -- adapters call into the process runtime.
        Ok (vm ++ [process, stdio])
      -- The units of a unit build, each as its object when the cache holds or
      -- can make one.  A link with LTO takes bitcode objects, made under the
      -- flag that asks for them.
      let objectsOf units =
        unitObjects
          cc
          (unitFlags ++ ltoCflags lto)
          (envOr "MEDAKA_NO_OBJ_CACHE" "" == "")
          units
      let firstMade = objectsOf (unitInputsBeside llPath)
      -- A unit found damaged is out of the store, and an emission lowers it to
      -- the same key: the entry's IR and every other unit stand.
      let unitMade =
        if firstMade.uoDamaged > 0 && job.ljEmitAgain () then
          objectsOf (unitInputsBeside llPath)
        else
          firstMade
      let unitInputs = unitMade.uoInputs
      let tUnits = now ()
      if not (isEmpty unitInputs) then
        emitPhase
          perfOn
          "unit-obj"
          (tUnits - tRtObj)
          "\{intToString unitMade.uoCompiled} compiled, \{intToString unitMade.uoReused} reused"
      let objInputs runtimes =
        if preludeObj == "" then
          [llPath] ++ unitInputs ++ [rtInput] ++ runtimes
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
      let plainLd = plainLinker lto cc
      let argsWith =
        made process libs =>
          [optFlag, "-pthread"]
            ++ ltoLinkFlags lto
            ++ plainLd
            ++ ltoCacheFlags lto cacheDir
            ++ gcSectionsCflags
            ++ gcCflags
            ++ linkInputs process
            ++ libFlags
            ++ libs
            ++ [sectionsLink, "-lm", "-o", made]
      -- Bound to a `let` (not matched directly) purely so the stopwatch can be read
      -- ONCE, after the clang child exits, without duplicating the row across three
      -- result arms.  Medaka is strict, so this runs clang exactly where the
      -- `match` would.
      finishedAt tmpDir outPath (made =>
        let ccRes = do
          process <- runtimeInputs
          _ <- linkWithGcFallback cc (argsWith made process) gcLibs
          programThere cc made outPath
        let tClang = now ()
        emitPhase perfOn "clang" (tClang - tUnits) inputAbs
        match ccRes
          Err e => Err "error: linking \{inputAbs} failed\n\{e}"
          Ok _ => Ok "built \{inputAbs} -> \{outPath}")

-- What is wrong with [made], the program for [outPath], after a link [cc]
-- reported as done: no file there, or an empty one.  The build would otherwise
-- exit 0 with nothing to run.  A path that is not a regular file
-- (`-o /dev/null`) is left alone.
programThere : String -> String -> String -> <IO> Result String Unit
programThere cc made outPath = match statFile made
  Err why =>
    Err
      "\{cc} exited 0 and left no program at \{outPath}: \{hostTextAt made why}"
  Ok (0, _, True, _) =>
    Err
      "\{cc} exited 0 and left \{outPath} empty (0 bytes); if a second run fails the same way, report the command line."
  Ok _ => Ok ()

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

-- The same idiom for a unit build: the emitter writes every unit but the
-- entry's into [dir], which this makes, and the entry's to stdout.
withUnitEmit : String -> String -> List String -> <IO> (String, List String)
withUnitEmit dir prog args =
  bestEffort "a unit build with no directory fails in the emitter" (makeDir dir)
  (
    "env",
    [
        "MEDAKA_EMIT_UNITS=1",
        "MEDAKA_UNIT_DIR=\{dir}",
        prog,
      ]
      ++ args,
  )

-- The units a unit build's emitter wrote for the entry at [llPath], as its
-- manifest lists them.
unitInputsBeside : String -> <IO> List String
unitInputsBeside llPath =
  match readFile (joinPath (joinPath (dirOf llPath) "units") "manifest")
    Ok text => filter (/= "") (splitOnChar '\n' text)
    Err _ => []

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
-- never reaches an emitter.  The profile is the one the options name
-- (`boHostProfile`), else the selected one; with neither the child checks
-- nothing.
runEmitterFor : Option GateAsk ->
  BuildOptions ->
  String ->
  String ->
  List String ->
  <IO> Result String (Int, String, String)
runEmitterFor frontGate options diagPath prog args =
  let profileSet = match orElse options.boHostProfile !selectedProfile
    Some p => ["\{targetProfileEnv}=\{profileName p}"]
    None => []
  -- A build with no sibling pair must not inherit one: the child would drive an
  -- unrelated entry as a test sibling.
  let siblingSet = match options.boRealTarget
    Some real => ["\{siblingTargetEnv}=\{real}"]
    None => ["-u", siblingTargetEnv]
  -- Always an assignment, the empty one for none: `env` reads no option after
  -- its first assignment, and the sibling's may be one.
  let standInSet = ["\{siblingStandInsEnv}=\{optionOr "" options.boStandIns}"]
  -- An assignment either way, so that a build which does not ask for a binary
  -- that holds itself inherits no request for one.
  let confineSet =
    ["\{confineEmitEnv}=\{if options.boConfine then "1" else ""}"]
  let ackPath = joinPath (dirOf diagPath) "gate.ack"
  let gateSet = match frontGate
    Some ask => gateAssignments ask diagPath ackPath
    None => noGateAssignments
  let res = hearingEmitter (dirOf diagPath) (stampSet =>
    runCommand
      "env"
      (siblingSet
        ++ standInSet
        ++ confineSet
        ++ profileSet
        ++ gateSet
        ++ [stampSet, prog]
        ++ args))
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
emitPreludeObj cc root medaka outObjPath =
  match outputFault "--emit-prelude-obj" outObjPath
    Some why => buildErr why
    None => match probeClang cc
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
emitPreludeObjIn cc root medaka outObjPath tmpDir =
  match detectGC cc (joinPath root "runtime") tmpDir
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
                      made =>
                        [optFlag, "-pthread"]
                          ++ gcSectionsCflags
                          ++ gcCflags
                          ++ ["-c", llPath, "-o", made]
                    let done = finishedAt
                      tmpDir
                      outObjPath
                      (made => match runCommandOk cc (ccArgs made)
                        Err e =>
                          Err
                            "error: clang failed compiling the prelude object\n\{e}"
                        Ok _ => Ok "compiled prelude object -> \{outObjPath}")
                    if isOk done then
                      withBuildNotes None emitErr [] done
                    else
                      done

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
emitRtObj cc root outObjPath = match outputFault "--emit-rt-obj" outObjPath
  Some why => buildErr why
  None =>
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
    let res = match detectGC cc (joinPath root "runtime") tmpDir
      None => buildErr (libgcMissingError ())
      Some (gcCflags, _gcLibs) =>
        let optFlag = clangOptFlag ()
        let rtC = joinPath root "runtime/medaka_rt.c"
        -- -c (compile-only): the section-GC LINK flag has no meaning here — only
        -- the compile flags (gcSectionsCflags) apply, and they must match
        -- clangLink's exactly so the prebuilt object is indistinguishable from
        -- an inline compile (test/diff_compiler_rt_obj.sh).
        let ccArgs =
          made =>
            [optFlag, "-pthread"]
              ++ gcSectionsCflags
              ++ gcCflags
              ++ ltoCflags (detectLto cc)
              ++ ["-c", rtC, "-o", made]
        finishedAt
          tmpDir
          outObjPath
          (made => match runCommandOk cc (ccArgs made)
            Err e => Err "error: compiling runtime object failed\n\{e}"
            Ok _ => Ok "compiled runtime object -> \{outObjPath}")
    cleanupTempDir tmpDir
    res
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("fs") ((mem "findProgram" false) (mem "isDir" false) (mem "makeDirAll" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("file") ((mem "read" false) (mem "withReader" false))))
(DUse false (UseGroup ("bytes") ((mem "toArray" false))))
(DUse false (UseGroup ("temp") ((mem "createDirIn" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "placeFile" false) (mem "placeTexts" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "joinNl" false) (mem "envOr" false) (mem "splitOnChar" false) (mem "gitAsksOnly" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false) (mem "endsWith" false) (mem "lines" false) (mem "replaceFirst" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "trimAscii" false) (mem "words" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "cachedDigestPath" false) (mem "cachedWhole" false) (mem "linkVmRuntime" false) (mem "recordCached" false) (mem "runtimeDigest" false) (mem "runtimeUnitArchive" false) (mem "touchEach" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersion" false) (mem "ccVersionText" false) (mem "installedDir" false))))
(DUse false (UseGroup ("driver" "unit_objects") ((mem "UnitObjects" true) (mem "unitObjects" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "preludeCompilerEnv" false) (mem "shippedInputs" false) (mem "takePreludeDecls" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "findProjectRoot" false) (mem "findProjectRootOrSelf" false) (mem "loadErrorMessage" false) (mem "manifestSiteRoot" false) (mem "packageGraphOfTyped" false) (mem "readDeps" false) (mem "targetEntryRoots" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "entryDirOf" false) (mem "graphPackages" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true) (mem "LinkPlan" true) (mem "OtherLine" true) (mem "Remedy" true) (mem "emptyLinkPlan" false) (mem "linkPlanOf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "keyValueLine" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "cacheRootOf" false) (mem "chopExt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "parse_cache") ((mem "notePreludeParse" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectedProfile" false) (mem "profileName" false) (mem "targetProfileEnv" false))))
(DUse false (UseGroup ("backend" "wasm_loader") ((mem "edgeLoader" false) (mem "edgeBytesLoader" false) (mem "isEdgeLoader" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "hearingEmitter" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false) (mem "gateAssignments" false) (mem "noGateAssignments" false) (mem "readDiagJson" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "emitDiagExitCode" false) (mem "siblingTargetEnv" false) (mem "siblingStandInsEnv" false) (mem "standInRows" false) (mem "mkDiag" false) (mem "parseErrDiag" false) (mem "ppDiag" false) (mem "ppDiagCliSrc" false))))
(DData Public "BuildReport" () ((variant "BuildReport" (ConNamed (field "status" (TyCon "String")) (field "keptIr" (TyApp (TyCon "Option") (TyCon "String"))) (field "keptIrScope" (TyApp (TyCon "Option") (TyCon "String"))) (field "emitterStderr" (TyCon "String")) (field "notes" (TyApp (TyCon "List") (TyCon "Diag"))) (field "diagEnvelope" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "buildOk" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildOk" ((PVar "status")) (EApp (EVar "Ok") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DTypeSig true "buildErr" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildErr" ((PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DData Public "BuildTarget" () ((variant "TNative" (ConPos)) (variant "TWasm" (ConPos))) ())
(DTypeSig false "withBuildNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DTypeSig false "withIrScope" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withIrScope" ((PVar "scope") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIrScope" (EVar "scope"))))))
(DFunDef false "withIrScope" ((PVar "scope") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIrScope" (EVar "scope"))))))
(DTypeSig false "withPlanNotes" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withPlanNotes" ((PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "notes" (EBinOp "++" (EVar "ns") (EFieldAccess (EVar "r") "notes")))))))
(DFunDef false "withPlanNotes" ((PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "notes" (EBinOp "++" (EVar "ns") (EFieldAccess (EVar "r") "notes")))))))
(DTypeSig false "withEnvelopeOk" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withEnvelopeOk" ((PVar "env") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "diagEnvelope" (EVar "env"))))))
(DFunDef false "withEnvelopeOk" (PWild (PVar "err")) (EVar "err"))
(DTypeSig false "refusedWith" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "refusedWith" ((PVar "env") (PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "env"))))))
(DTypeSig false "askedEnvelope" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "askedEnvelope" ((PCon "Some" (PVar "ask")) (PVar "path")) (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "readDiagJson") (EVar "path")) (EVar "None")))
(DFunDef false "askedEnvelope" ((PCon "None") PWild) (EVar "None"))
(DTypeSig true "ppBuildReport" (TyFun (TyCon "BuildReport") (TyCon "String")))
(DFunDef false "ppBuildReport" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "r") "status") (EMatch (EFieldAccess (EVar "r") "keptIr") (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\nkept IR: ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))))) (EFieldAccess (EVar "r") "keptIrScope"))))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "ppDiag") (EVar "d"))))) (EFieldAccess (EVar "r") "notes")))) (EIf (EBinOp "==" (EApp (EVar "stringLength") (EFieldAccess (EVar "r") "emitterStderr")) (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (ELit (LString "\n")) (EFieldAccess (EVar "r") "emitterStderr")))))
(DTypeSig true "exeDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "exeDir" ((PLit LUnit)) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "defaultMedakaRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaRoot" ((PLit LUnit)) (EApp (EVar "exeDir") (ELit LUnit)))
(DTypeSig true "defaultMedakaEmitter" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaEmitter" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "exeDir") (ELit LUnit))) (ELit (LString "medaka_emitter"))))
(DTypeSig true "readPreludeFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeFile" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EVar "validatedPrelude") (EVar "path")) (EVar "src")))))
(DTypeSig false "readPreludeText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeText" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the stdlib prelude at `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src")))))
(DTypeSig false "validatedPrelude" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "validatedPrelude" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "pe")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path")) (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "pe"))))) (ELit (LString "\n  (while loading the implicit prelude)"))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoExpr (EApp (EApp (EVar "notePreludeParse") (EVar "src")) (EVar "decls"))) (DoExpr (EApp (EVar "Ok") (EVar "src")))))))
(DTypeSig true "readPreludeSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs")))))
(DFunDef false "readPreludeSources" ((PVar "stdlibDir")) (EApp (EApp (EVar "readPreludeSourcesAs") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")))
(DTypeSig true "readPreludeSourcesAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs"))))))
(DFunDef false "readPreludeSourcesAs" ((PVar "compiler") (PVar "stdlibDir")) (EBlock (DoLet false false (PVar "rtPath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "runtime.mdk")))) (DoLet false false (PVar "corePath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "core.mdk")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "rtPath"))) (ELam ((PVar "rsrc")) (EMatch (EApp (EVar "readPreludeText") (EVar "corePath")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "csrc")) () (EBlock (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) ((fa "pnCompiler" (EVar "compiler"))))) (DoExpr (EIf (EApp (EVar "takePreludeDecls") (EVar "inputs")) (EApp (EVar "Ok") (EVar "inputs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "corePath")) (EVar "csrc"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "inputs"))))))))))))))))
(DTypeSig false "stripTrailingUnit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripTrailingUnit" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")) (ELit (LString "()\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "makeTempDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeTempDir" (PWild) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "scratchCandidatesFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))) (DoExpr (EMatch (EApp (EVar "firstScratchDir") (EVar "candidates")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "e"))))))))
(DTypeSig false "firstScratchDir" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "firstScratchDir" ((PList)) (EApp (EVar "Err") (ELit (LString "no scratch directory candidate"))))
(DFunDef false "firstScratchDir" ((PList (PVar "root"))) (EApp (EVar "makeScratchIn") (EVar "root")))
(DFunDef false "firstScratchDir" ((PCons (PVar "root") (PVar "rest"))) (EMatch (EApp (EVar "makeScratchIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "firstScratchDir") (EVar "rest")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e2")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "e2"))) (ELit (LString "")))))))))
(DTypeSig false "rootedDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "rootedDir" ((PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EVar "dir") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))
(DTypeSig false "makeScratchIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeScratchIn" ((PVar "root")) (EMatch (EApp (EVar "scratchDirIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" PWild) () (EApp (EVar "makeRootedScratch") (EVar "root")))))
(DTypeSig false "makeRootedScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeRootedScratch" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }")) (ELit (LString "sh")) (EVar "root"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "scratchDirIn") (EVar "root"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err"))))))
(DTypeSig false "scratchDirIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "scratchDirIn" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka_build_XXXXXX")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "out") PWild) () (ELet false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "mktemp -d printed no path"))) (EApp (EVar "Ok") (EApp (EVar "rootedDir") (EVar "dir"))))))))))
(DTypeSig true "defaultScratchRoot" (TyCon "String"))
(DFunDef false "defaultScratchRoot" () (ELit (LString "/var/tmp/medaka-scratch")))
(DTypeSig false "isTmpRoot" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTmpRoot" ((PVar "dir")) (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString "/tmp"))) (EBinOp "==" (EVar "dir") (ELit (LString "/tmp/")))))
(DTypeSig false "isExplicitScratch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isExplicitScratch" ((PVar "tmpdir")) (EBinOp "&&" (EBinOp "/=" (EVar "tmpdir") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isTmpRoot") (EVar "tmpdir")))))
(DTypeSig false "scratchCandidatesFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scratchCandidatesFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir")) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig true "scratchProbeManifest" (TyFun (TyCon "ScratchProbe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ScratchManifestError")) (TyCon "String")))))
(DFunDef false "scratchProbeManifest" ((PVar "probe")) (EBlock (DoLet false false (PVar "stdlib") (EApp (EVar "installedStdlib") (ELit LUnit))) (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlib")) (EFieldAccess (EVar "probe") "spTarget"))) (DoLet false false (PVar "targetRoot") (EApp (EVar "canonicalOrSelf") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EVar "targetRoot"))) (DoExpr (EIf (EApp (EApp (EVar "scratchDepExists") (EFieldAccess (EVar "probe") "spRuntimeDep")) (EVar "deps")) (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: target dependency name ")) (EFieldAccess (EVar "probe") "spRuntimeDep")) (ELit (LString " is already declared"))))) (EMatch (EApp (EApp (EVar "targetGraph") (EVar "stdlib")) (EFieldAccess (EVar "probe") "spTarget")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EVar "fault")))) (arm (PCon "Ok" (PVar "g")) () (EMatch (EApp (EApp (EApp (EVar "scratchLibs") (EVar "probe")) (EVar "home")) (EVar "g")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EVar "why")))) (arm (PCon "Ok" (PVar "libs")) () (EMatch (EApp (EVar "writeProbeShim") (EVar "probe")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EVar "why")))) (arm (PCon "Ok" (PVar "shimDir")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "scratchManifestText") (EFieldAccess (EVar "probe") "spName")) (EBinOp "++" (EVar "deps") (EListLit (ETuple (EFieldAccess (EVar "probe") "spRuntimeDep") (EVar "shimDir"))))) (EVar "libs")))))))))))))
(DTypeSig false "writeProbeShim" (TyFun (TyCon "ScratchProbe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "writeProbeShim" ((PVar "probe")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "probe") "spTmpDir")) (EFieldAccess (EVar "probe") "spRuntimeDep"))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: could not create ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "firstWriteError") (EListLit (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka.toml"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[package]\nname = \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "probe") "spRuntimeDep"))) (ELit (LString "\"\n")))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rt.mdk"))) (ELit (LString "export import runtime.*\n"))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sys.mdk"))) (ELit (LString "export import env.*\n"))))) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))))))
(DTypeSig false "scratchLibs" (TyFun (TyCon "ScratchProbe") (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "scratchLibs" ((PVar "probe") (PVar "home") (PVar "g")) (EIf (EFieldAccess (EVar "probe") "spLinks") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "judgedPlanOf") (EApp (EApp (EApp (EVar "PlanSite") (EApp (EVar "buildCc") (ELit LUnit))) (EFieldAccess (EVar "probe") "spTmpDir")) (EVar "home"))) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "plan")) () (ELet false PWild (EApp (EVar "noteOnce") (EFieldAccess (EVar "plan") "lpNotes")) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "scratchLibRoot")) (EFieldAccess (EVar "plan") "lpLibs")))))))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printedNotes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "printedNotes" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "noteOnce" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteOnce" ((PVar "notes")) (EApp (EApp (EVar "each") (EVar "noteOne")) (EVar "notes")))
(DTypeSig false "noteOne" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteOne" ((PVar "note")) (EIf (EApp (EApp (EVar "elem") (EVar "note")) (EUnOp "!" (EVar "printedNotes"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "printedNotes")) (EBinOp "::" (EVar "note") (EUnOp "!" (EVar "printedNotes"))))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "note"))))))
(DTypeSig false "buildCc" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "buildCc" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang"))))
(DTypeSig false "installedRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedRoot" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))
(DTypeSig false "installedStdlib" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedStdlib" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "installedRoot") (ELit LUnit)))) (ELit (LString "stdlib"))))
(DData Public "ScratchManifestError" () ((variant "TargetPackages" (ConPos (TyCon "String"))) (variant "ScratchFailure" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ScratchManifestError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TargetPackages" (PVar "$der$a0")) (PCon "TargetPackages" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ScratchFailure" (PVar "$der$a0")) (PCon "ScratchFailure" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScratchManifestError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TargetPackages" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TargetPackages ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ScratchFailure" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ScratchFailure ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ScratchProbe" () ((variant "ScratchProbe" (ConNamed (field "spName" (TyCon "String")) (field "spTarget" (TyCon "String")) (field "spRuntimeDep" (TyCon "String")) (field "spTmpDir" (TyCon "String")) (field "spLinks" (TyCon "Bool"))))) ())
(DTypeSig false "scratchDepExists" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "scratchDepExists" (PWild (PList)) (EVar "False"))
(DFunDef false "scratchDepExists" ((PVar "wanted") (PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "scratchDepExists") (EVar "wanted")) (EVar "rest"))))
(DTypeSig true "scratchManifestText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "scratchManifestText" ((PVar "projectName") (PVar "deps") (PVar "libs")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[project]\nname = \"")) (EVar "projectName") (ELit (LString "\"\n")) (EApp (EApp (EVar "renderScratchSection") (ELit (LString "dependencies"))) (EApp (EApp (EVar "map") (EVar "scratchLine")) (EVar "deps"))) (EApp (EApp (EVar "renderScratchSection") (ELit (LString "foreign-libraries"))) (EApp (EApp (EVar "map") (EVar "scratchLine")) (EVar "libs"))))))
(DTypeSig false "renderScratchSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderScratchSection" (PWild (PList)) (ELit (LString "")))
(DFunDef false "renderScratchSection" ((PVar "title") (PVar "lines")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\n[")) (EVar "title") (ELit (LString "]\n")) (EApp (EVar "joinNl") (EVar "lines")) (ELit (LString "\n")))))
(DTypeSig false "scratchLine" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "scratchLine" ((PTuple (PVar "name") (PVar "value"))) (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "value")))
(DTypeSig false "scratchLibRoot" (TyFun (TyCon "ForeignLib") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "scratchLibRoot" ((PVar "lib")) (ETuple (EFieldAccess (EVar "lib") "flName") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (ELit (LString "")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "lib") "flDir")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "removeEntry") (EVar "dir")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))
(DTypeSig false "removeEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntry" ((PVar "dir") (PVar "n")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "n"))) (DoExpr (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EVar "n"))) (EApp (EVar "cleanupTempDir") (EVar "path")) (ELit LUnit)))))))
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
(DFunDef false "sweepRoot" ((PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "startsWith") (ELit (LString "medaka_build_")))) (EVar "names")) (arm (PList) () (ELit LUnit)) (arm (PVar "built") () (EBlock (DoLet false false (PVar "findArgs") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "joinPath") (EVar "root"))) (EVar "built")) (EListLit (ELit (LString "-maxdepth")) (ELit (LString "0")) (ELit (LString "-type")) (ELit (LString "d")) (ELit (LString "-mmin")) (ELit (LString "+360"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "sweepEachStale") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "out"))))) (arm (PCon "Err" PWild) () (ELit LUnit))))))))))
(DTypeSig false "sweepEachStale" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachStale" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachStale" ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "cleanupTempDir") (EVar "d"))) (DoExpr (EApp (EVar "sweepEachStale") (EVar "rest")))))
(DTypeSig false "detectGC" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "detectGC" ((PVar "cc") (PVar "runtimeDir") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "gcPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_PREFIX"))) (ELit (LString "")))) (DoLet false false (PVar "vendored") (EApp (EApp (EVar "joinPath") (EVar "runtimeDir")) (ELit (LString "bdwgc/prefix")))) (DoExpr (EIf (EBinOp "/=" (EVar "gcPrefix") (ELit (LString ""))) (EApp (EVar "detectGCPrefix") (EVar "gcPrefix")) (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "vendored")) (ELit (LString "include/gc.h")))) (EApp (EVar "detectGCPrefix") (EVar "vendored")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--exists")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "cflags") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--cflags")) (ELit (LString "bdw-gc"))))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--variable=libdir")) (ELit (LString "bdw-gc")))))) (DoLet false false (PVar "libs") (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--libs")) (ELit (LString "bdw-gc"))))) (EApp (EApp (EVar "gcStaticLibs") (EVar "archive")) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--static")) (ELit (LString "--libs")) (ELit (LString "bdw-gc")))))))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "words") (EVar "cflags")) (EVar "libs")))))) (arm PWild () (EApp (EApp (EVar "detectGCBrew") (EVar "cc")) (EVar "tmpDir")))))))))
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
(DFunDef false "detectLto" ((PVar "cc")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LTO"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EMatch (EApp (EVar "ccVersion") (EVar "cc")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EApp (EVar "ltoLinker") (EVar "cc")) (EVar "out")) (EVar "None"))) (arm PWild () (EVar "None")))))
(DTypeSig false "ltoLinker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ltoLinker" ((PVar "cc") (PVar "version")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EApp (EVar "Some") (EListLit)) (EIf (EApp (EVar "lldBeside") (EVar "version")) (EApp (EVar "Some") (EVar "lldLinkFlags")) (EApp (EVar "lldFlags") (EVar "cc")))))
(DTypeSig false "lldLinkFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lldLinkFlags" () (EListLit (ELit (LString "-fuse-ld=lld"))))
(DTypeSig false "lldBeside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "lldBeside" ((PVar "version")) (EMatch (EApp (EVar "installedDir") (EVar "version")) (arm (PCon "Some" (PVar "dir")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")))) (EApp (EVar "isSome") (EApp (EVar "findProgram") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "ld.lld")))))) (arm PWild () (EVar "False"))))
(DTypeSig false "lldFlags" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lldFlags" ((PVar "cc")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "-print-prog-name=ld.lld")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "Some") (EVar "lldLinkFlags")) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "plainLinker" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "plainLinker" ((PCon "Some" PWild) PWild) (EListLit))
(DFunDef false "plainLinker" ((PCon "None") (PVar "cc")) (EMatch (EApp (EVar "ccVersion") (EVar "cc")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EApp (EApp (EVar "plainLinkFlags") (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LLD"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EVar "lldBeside") (EVar "out")))) (EVar "onDarwin"))) (arm PWild () (EListLit))))
(DTypeSig false "plainLinkFlags" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Bool"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "plainLinkFlags" ((PVar "kept") (PVar "beside") (PVar "darwin")) (EIf (EBinOp "||" (EBinOp "||" (EVar "kept") (EApp (EVar "not") (EVar "beside"))) (EApp (EVar "darwin") (ELit LUnit))) (EListLit) (EVar "lldLinkFlags")))
(DTypeSig false "ltoCflags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoCflags" ((PCon "None")) (EListLit))
(DFunDef false "ltoCflags" ((PCon "Some" PWild)) (EListLit (ELit (LString "-flto=thin"))))
(DTypeSig false "ltoLinkFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoLinkFlags" ((PCon "None")) (EListLit))
(DFunDef false "ltoLinkFlags" ((PCon "Some" (PVar "linker"))) (EBinOp "::" (ELit (LString "-flto=thin")) (EVar "linker")))
(DTypeSig false "ltoCacheFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ltoCacheFlags" ((PCon "Some" (PCons PWild PWild)) (PVar "cacheDir")) (EIf (EBinOp "||" (EBinOp "==" (EVar "cacheDir") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString ","))) (EVar "cacheDir"))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-Wl,--thinlto-cache-dir=")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinPath") (EVar "cacheDir")) (ELit (LString "thinlto"))))) (ELit (LString ""))) (ELit (LString "-Wl,--thinlto-cache-policy=prune_after=48h:cache_size_bytes=1g")))))
(DFunDef false "ltoCacheFlags" (PWild PWild) (EListLit))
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
(DFunDef false "keepIrOutcome" ((PVar "path") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeOutput") (EVar "path")) (EVar "contents")) (arm (PCon "Ok" PWild) () (ETuple (EApp (EVar "Some") (EVar "path")) (EListLit))) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "None") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "keepIrFailedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not keep IR at ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "")))) (EVar "None")))))))
(DTypeSig false "nativeIrScope" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nativeIrScope" ((PLit LUnit)) (EBlock (DoLet false false (PVar "object") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoExpr (EIf (EBinOp "/=" (EVar "object") (ELit (LString ""))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the program half only: the prelude's code is in ")) (EApp (EVar "$core.display") (EVar "object"))) (ELit (LString "")))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "1"))) (EApp (EVar "Some") (ELit (LString "the entry's unit only: every other unit was compiled apart (MEDAKA_BUILD_UNITS=1)"))) (EVar "None"))))))
(DTypeSig false "labelledIr" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "labelledIr" ((PCon "None") (PVar "ir")) (EVar "ir"))
(DFunDef false "labelledIr" ((PCon "Some" (PVar "scope")) (PVar "ir")) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\n; ")) (EApp (EVar "$core.display") (EVar "scope"))) (ELit (LString "\n")))) (EVar "ir")))
(DData Public "BuildPaths" () ((variant "BuildPaths" (ConNamed (field "bpRoot" (TyCon "String")) (field "bpMedaka" (TyCon "String")) (field "bpCc" (TyCon "String")) (field "bpInput" (TyCon "String")) (field "bpOut" (TyCon "String"))))) ())
(DData Public "BuildOptions" () ((variant "BuildOptions" (ConNamed (field "boKeepIr" (TyCon "Bool")) (field "boQuietEmit" (TyCon "Bool")) (field "boStamp" (TyCon "Bool")) (field "boExtraRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "boStrictEmit" (TyCon "Bool")) (field "boProfile" (TyCon "BuildProfile")) (field "boRealTarget" (TyApp (TyCon "Option") (TyCon "String"))) (field "boStandIns" (TyApp (TyCon "Option") (TyCon "String"))) (field "boConfine" (TyCon "Bool")) (field "boHostProfile" (TyApp (TyCon "Option") (TyCon "TargetProfile")))))) ())
(DTypeSig true "defaultBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "defaultBuildOptions" () (ERecordCreate "BuildOptions" ((fa "boKeepIr" (EVar "False")) (fa "boQuietEmit" (EVar "False")) (fa "boStamp" (EVar "False")) (fa "boExtraRoots" (EListLit)) (fa "boStrictEmit" (EVar "False")) (fa "boProfile" (EVar "BuildNormal")) (fa "boRealTarget" (EVar "None")) (fa "boStandIns" (EVar "None")) (fa "boConfine" (EVar "False")) (fa "boHostProfile" (EVar "None")))))
(DTypeSig true "probeBuildPaths" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildPaths")))))
(DFunDef false "probeBuildPaths" ((PVar "input") (PVar "out")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka"))))) (fa "bpCc" (EApp (EVar "buildCc") (ELit LUnit))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out")))))))
(DTypeSig true "probeBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "probeBuildOptions" () (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boStrictEmit" (EVar "True")) (fa "boProfile" (EVar "BuildProbe")))))
(DTypeSig true "runBuild" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuild" ((PVar "target") (PVar "paths") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "fault") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "outputPathFault") (EFieldAccess (EVar "paths") "bpInput")) (EFieldAccess (EVar "paths") "bpOut"))) (ELam (PWild) (EApp (EApp (EApp (EVar "keptIrFault") (EVar "target")) (EVar "paths")) (EFieldAccess (EVar "options") "boKeepIr"))))) (DoExpr (EMatch (EVar "fault") (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "sweepStaleTempDirs") (ELit LUnit))) (DoExpr (EMatch (EVar "target") (arm (PCon "TNative") () (EApp (EApp (EApp (EVar "runBuildNative") (EVar "paths")) (EVar "options")) (EVar "frontGate"))) (arm (PCon "TWasm") () (EApp (EApp (EApp (EVar "runBuildWasm") (EVar "paths")) (EVar "options")) (EVar "frontGate")))))))))))
(DTypeSig true "outputPathFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outputPathFault" ((PVar "input") (PVar "out")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "input")) (ELit (LString ".mdk"))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "out")) (EApp (EVar "canonicalOrSelf") (EVar "input"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the program would replace its own source `")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString "`; name another file with `-o`")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "outputFault") (ELit (LString "-o"))) (EVar "out")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "outputFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outputFault" ((PVar "flag") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (ELit (LString ""))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "` is empty; give it the name of a file")))) (EIf (EBinOp "==" (EApp (EVar "isDir") (EVar "out")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: it is a directory; name a file in it with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EBinOp "/=" (EApp (EVar "isDir") (EApp (EVar "dirname") (EVar "out"))) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: there is no directory `"))) (EApp (EVar "$core.display") (EApp (EVar "dirname") (EVar "out")))) (ELit (LString "`; create it, or give `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "` another path")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "out")) (EApp (EVar "fileExists") (EVar "out"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "` is a source file, which the program would replace; name another file with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EApp (EVar "holdsOtherThanBuilt") (EVar "out")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "` exists and is not something `medaka build` made; remove it, or name another file with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "linkFault") (EVar "out")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "out")) (EVar "why")))) (arm (PCon "Ok" PWild) () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "holdsOtherThanBuilt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "holdsOtherThanBuilt" ((PVar "out")) (EMatch (EApp (EVar "statFile") (EVar "out")) (arm (PCon "Ok" (PTuple (PVar "size") PWild (PCon "True") PWild)) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "size") (ELit (LInt 0))) (EBinOp "/=" (EApp (EVar "isSymlink") (EVar "out")) (EApp (EVar "Ok") (EVar "True")))))) (EMatch (EApp (EApp (EVar "withReader") (EVar "out")) (ELam ((PVar "r")) (EApp (EApp (EVar "read") (EVar "r")) (ELit (LInt 4))))) (arm (PCon "Ok" (PVar "head")) () (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EVar "toList") (EApp (EVar "toArray") (EVar "head")))) (EVar "builtHeads")))) (arm (PCon "Err" PWild) () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "builtHeads" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "builtHeads" () (EListLit (EListLit (ELit (LInt 127)) (ELit (LInt 69)) (ELit (LInt 76)) (ELit (LInt 70))) (EListLit (ELit (LInt 207)) (ELit (LInt 250)) (ELit (LInt 237)) (ELit (LInt 254))) (EListLit (ELit (LInt 202)) (ELit (LInt 254)) (ELit (LInt 186)) (ELit (LInt 190))) (EListLit (ELit (LInt 0)) (ELit (LInt 97)) (ELit (LInt 115)) (ELit (LInt 109))) (EListLit (ELit (LInt 66)) (ELit (LInt 67)) (ELit (LInt 192)) (ELit (LInt 222))) (EListLit (ELit (LInt 222)) (ELit (LInt 192)) (ELit (LInt 23)) (ELit (LInt 11)))))
(DTypeSig false "keptIrFault" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "keptIrFault" ((PVar "target") (PVar "paths") (PVar "keepIr")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "keptIrPath") (EVar "target")) (EFieldAccess (EVar "paths") "bpOut"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "effectiveKeepIr") (EVar "keepIr")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "kept")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "paths") "bpInput")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the kept IR would replace the source `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpInput"))) (ELit (LString "`; name another file with `-o`")))) (EVar "None")))))
(DTypeSig false "keptIrPath" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keptIrPath" ((PCon "TNative") (PVar "out")) (EBinOp "++" (EVar "out") (ELit (LString ".ll"))))
(DFunDef false "keptIrPath" ((PCon "TWasm") (PVar "out")) (EBinOp "++" (EVar "out") (ELit (LString ".wat"))))
(DTypeSig false "runBuildNative" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNative" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EApp (EApp (EApp (EVar "runBuildNativeIn") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "withBuildScratch" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withBuildScratch" ((PVar "build")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the build: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EVar "build") (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
(DTypeSig false "runBuildNativeIn" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildNativeIn" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "asked") (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EVar "options") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EVar "options") "boQuietEmit")) (fa "boStamp" (EFieldAccess (EVar "options") "boStamp")) (fa "boConfine" (EFieldAccess (EVar "options") "boConfine"))))) (DoLet false false (PVar "builder") (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "builderBuildEnv")) (ELit (LString ""))) (ELit (LString "1"))) (EApp (EApp (EApp (EVar "builderOf") (EVar "paths")) (EVar "asked")) (EApp (EVar "Some") (EFieldAccess (EVar "paths") "bpInput"))) (EVar "None"))) (DoExpr (EMatch (EVar "builder") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "asked")) (EVar "frontGate")) (EVar "None"))) (arm (PCon "Some" (PVar "probe")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "asked")) (EVar "frontGate")) (EApp (EVar "Some") (EVar "probe"))) (arm (PCon "Ok" (PVar "report")) () (EApp (EVar "Ok") (EVar "report"))) (arm (PCon "Err" (PVar "report")) () (EBlock (DoLet false false (PVar "why") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "lines") (EFieldAccess (EVar "report") "status"))))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: the builder did not build ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpInput"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); this compiler's own emitter builds it"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "asked")) (EVar "frontGate")) (EVar "None")))))))))))
(DTypeSig false "probeClang" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeClang" ((PVar "cc")) (EMatch (EApp (EVar "ccVersion") (EVar "cc")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ELit LUnit))) (arm PWild () (EVar "None"))))
(DTypeSig false "clangMissingError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangMissingError" ((PVar "cc")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install the Xcode Command Line Tools with `xcode-select --install`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install it with `apt install clang`")))))
(DTypeSig true "runBuildNativeRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNativeRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EVar "underNoProfile") (ELam (PWild) (EMatch (EApp (EApp (EVar "builderProbe") (EVar "paths")) (EVar "options")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None")) (EVar "None"))) (arm (PCon "Some" (PVar "probe")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None")) (EApp (EVar "Some") (EVar "probe"))) (arm (PCon "Ok" (PVar "report")) () (EApp (EVar "Ok") (EVar "report"))) (arm (PCon "Err" (PVar "report")) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "paths") "bpInput")) (EApp (EVar "probeTarget") (EVar "options")))) (DoLet false false (PVar "why") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "lines") (EFieldAccess (EVar "report") "status"))))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: the builder did not build the probe of ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); this compiler's own emitter builds it"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None")) (EVar "None")))))))))))
(DData Private "BuilderProbe" () ((variant "BuilderProbe" (ConNamed (field "bbEmitter" (TyCon "String")) (field "bbEnv" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "builderEnvFile" (TyCon "String"))
(DFunDef false "builderEnvFile" () (ELit (LString "probe.env")))
(DTypeSig false "builderProbeEnv" (TyCon "String"))
(DFunDef false "builderProbeEnv" () (ELit (LString "MEDAKA_TEST_BUILDER")))
(DTypeSig false "builderBuildEnv" (TyCon "String"))
(DFunDef false "builderBuildEnv" () (ELit (LString "MEDAKA_BUILD_BUILDER")))
(DTypeSig false "builderProbe" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuilderProbe"))))))
(DFunDef false "builderProbe" ((PVar "paths") (PVar "options")) (EApp (EApp (EApp (EVar "builderOf") (EVar "paths")) (EVar "options")) (EApp (EVar "probeTarget") (EVar "options"))))
(DTypeSig false "builderOf" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuilderProbe")))))))
(DFunDef false "builderOf" ((PVar "paths") (PVar "options") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString ".medaka")))) (ELit (LString "builder")))) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka_emitter")))) (DoLet false false (PVar "chosen") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (ELit (LString ""))) (ELit (LString ""))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "builderProbeEnv")) (ELit (LString ""))) (ELit (LString "0")))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "/=" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString "")))) (EFieldAccess (EVar "options") "boKeepIr"))) (DoExpr (EIf (EBinOp "||" (EVar "chosen") (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "emitter")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EVar "target")) (ELam ((PVar "real")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "findProjectRoot") (EApp (EApp (EVar "entryDirOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (EVar "real")))) (ELam ((PVar "project")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "manifestSiteRoot") (EVar "project")) (arm (PCon "Ok" (PCon "Some" (PVar "rel"))) () (EApp (EVar "Some") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "project")) (EVar "rel"))))) (arm PWild () (EVar "None")))) (ELam ((PVar "base")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "builderEnvFile"))))) (ELam ((PVar "text")) (ELet false (PVar "set") (EApp (EApp (EVar "filter") (EVar "isBuilderSetting")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\n"))) (EVar "text"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "base") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "set")))) (EApp (EVar "Some") (ERecordCreate "BuilderProbe" ((fa "bbEmitter" (EVar "emitter")) (fa "bbEnv" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "-u")) (EVar "targetProfileEnv") (ELit (LString "-u")) (EVar "preludeCompilerEnv") (ELit (LString "MEDAKA_STRICT="))) (EVar "set")) (EListLit (ELit (LString "MEDAKA_UNIT_JOBS=1")))))))) (EVar "None")))))))))))))))
(DTypeSig false "probeTarget" (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "probeTarget" ((PVar "options")) (EMatch (ETuple (EFieldAccess (EVar "options") "boRealTarget") (EFieldAccess (EVar "options") "boStandIns")) (arm (PTuple (PCon "Some" (PVar "real")) PWild) () (EApp (EVar "Some") (EVar "real"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "rowsFile"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "rowsFile")))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "standInRows") (EVar "text")))) (ELam ((PVar "rows")) (EMatch (EApp (EVar "omKeys") (EVar "rows")) (arm (PCons (PVar "copy") PWild) () (EApp (EApp (EVar "omLookup") (EVar "copy")) (EVar "rows"))) (arm (PList) () (EVar "None")))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "None"))))
(DTypeSig false "isBuilderSetting" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBuilderSetting" ((PVar "line")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PTuple (PVar "name") PWild)) () (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "MEDAKA_"))) (EVar "name")) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "_"))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))))) (EApp (EVar "chars") (EVar "name"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "underNoProfile" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "underNoProfile" ((PVar "build")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "selectedProfile"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PVar "res") (EApp (EVar "build") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "held"))) (DoExpr (EVar "res"))))
(DTypeSig false "runBuildNativeRootsGo" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyApp (TyCon "Option") (TyCon "BuilderProbe")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "runBuildNativeRootsGo" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate") (PVar "builder")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "cc") (EFieldAccess (EVar "paths") "bpCc")) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputHome") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "inputAbs"))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "inputAbs")) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.ll")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "emitter2") (EMatch (EVar "builder") (arm (PCon "Some" (PVar "probe")) () (EFieldAccess (EVar "probe") "bbEmitter")) (arm (PCon "None") () (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EFieldAccess (EVar "paths") "bpMedaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg1") (PVar "emitArgs1")) (EIf (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString ""))) (ETuple (EVar "emitProg0") (EVar "emitArgs0")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "program"))) (EVar "emitProg0")) (EVar "emitArgs0")))) (DoLet false false (PTuple (PVar "emitProg2") (PVar "emitArgs2")) (EIf (EFieldAccess (EVar "options") "boStrictEmit") (EApp (EApp (EVar "withStrictEmit") (EVar "emitProg1")) (EVar "emitArgs1")) (ETuple (EVar "emitProg1") (EVar "emitArgs1")))) (DoLet false false (PTuple (PVar "emitProg3") (PVar "emitArgs3")) (EIf (EBinOp "&&" (EVar "useNative") (EApp (EVar "isNone") (EVar "builder"))) (EApp (EApp (EVar "withPreludeCompiler") (EVar "emitProg2")) (EVar "emitArgs2")) (ETuple (EVar "emitProg2") (EVar "emitArgs2")))) (DoLet false false (PTuple (PVar "emitProg4") (PVar "emitArgs4")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EVar "builder")) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString "")))) (EApp (EApp (EApp (EVar "withUnitEmit") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "units")))) (EVar "emitProg3")) (EVar "emitArgs3")) (ETuple (EVar "emitProg3") (EVar "emitArgs3")))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EMatch (EVar "builder") (arm (PCon "Some" (PVar "probe")) () (ETuple (ELit (LString "env")) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "probe") "bbEnv") (EListLit (EVar "emitProg4"))) (EVar "emitArgs4")))) (arm (PCon "None") () (ETuple (EVar "emitProg4") (EVar "emitArgs4"))))) (DoLet false false (PVar "place") (ERecordCreate "EntryPlace" ((fa "epStdlibDir" (EVar "stdlibDir")) (fa "epInput" (EVar "inputAbs")) (fa "epHome" (EVar "inputHome"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "linkInputsOf") (EVar "frontGate")) (EVar "paths")) (EVar "tmpDir")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "buildErr") (EVar "status"))) (arm (PCon "Ok" (PTuple (PVar "projRoot") (PVar "plan"))) () (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EIf (EFieldAccess (EVar "options") "boQuietEmit") (EListLit) (EFieldAccess (EVar "plan") "lpNotes")))) (DoLet false false (PVar "planNotes") (EIf (EFieldAccess (EVar "options") "boQuietEmit") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WFfiLibDirUnused")) (EVar "n")) (EVar "None")))) (EFieldAccess (EVar "plan") "lpNotes")) (EListLit))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "tEmit0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitRes") (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (EVar "options")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs"))) (DoLet false false (PVar "tEmit1") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit-ir"))) (EBinOp "-" (EVar "tEmit1") (EVar "tEmit0"))) (EVar "inputAbs"))) (DoExpr (EApp (EApp (EVar "withPlanNotes") (EVar "planNotes")) (EMatch (EVar "emitRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EIf (EApp (EVar "isNone") (EApp (EVar "probeClang") (EVar "cc"))) (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc"))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EBinOp "++" (EVar "programModuleName") (EVar "ir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "clangLink") (ERecordCreate "LinkJob" ((fa "ljCc" (EVar "cc")) (fa "ljRtC" (EVar "rtC")) (fa "ljLlPath" (EVar "llPath")) (fa "ljOut" (EVar "outPath")) (fa "ljInput" (EVar "inputAbs")) (fa "ljTmpDir" (EVar "tmpDir")) (fa "ljProfile" (EFieldAccess (EVar "options") "boProfile")) (fa "ljEmitAgain" (ELam (PWild) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (EVar "options")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (EVar "projRoot")) (EFieldAccess (EVar "plan") "lpLibs")) (EFieldAccess (EVar "options") "boStamp"))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EApp (EApp (EVar "keptIrPath") (EVar "TNative")) (EVar "outPath"))) (EApp (EApp (EVar "labelledIr") (EApp (EVar "nativeIrScope") (ELit LUnit))) (EVar "ir"))) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EVar "withIrScope") (EApp (EVar "nativeIrScope") (ELit LUnit))) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))))))))
(DData Private "EntryPlace" () ((variant "EntryPlace" (ConNamed (field "epStdlibDir" (TyCon "String")) (field "epInput" (TyCon "String")) (field "epHome" (TyCon "String"))))) ())
(DTypeSig false "judgedFirst" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "EntryPlace") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PackageGraph")))))))
(DFunDef false "judgedFirst" ((PCon "None") PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "judgedFirst" ((PCon "Some" (PVar "ask")) (PVar "place")) (EMatch (EApp (EApp (EVar "targetGraph") (EFieldAccess (EVar "place") "epStdlibDir")) (EFieldAccess (EVar "place") "epInput")) (arm (PCon "Err" (PVar "fault")) () (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Err") (EVar "fault")))) (arm (PCon "Ok" (PVar "g")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "g"))))))
(DTypeSig false "targetGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageGraph"))))))
(DFunDef false "targetGraph" ((PVar "stdlibDir") (PVar "input")) (EMatch (EApp (EApp (EVar "packageGraphOfTyped") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "input"))) (EVar "input")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "loadErrorMessage") (EVar "fault")))) (arm (PCon "Ok" (PTuple PWild (PVar "g"))) () (EApp (EVar "Ok") (EVar "g")))))
(DTypeSig true "linkedLibraries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ForeignLib")))))))
(DFunDef false "linkedLibraries" ((PVar "stdlibDir") (PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "targetGraph") (EVar "stdlibDir")) (EVar "input"))) (ELam ((PVar "g")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planOfGraph") (ELit (LString ""))) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "plan")) () (EApp (EVar "Ok") (EFieldAccess (EVar "plan") "lpLibs")))))))))
(DTypeSig false "linkInputsOf" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "EntryPlace") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))))
(DFunDef false "linkInputsOf" ((PCon "None") PWild PWild (PVar "place")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "targetGraph") (EFieldAccess (EVar "place") "epStdlibDir")) (EFieldAccess (EVar "place") "epInput"))) (ELam ((PVar "g")) (EApp (EApp (EVar "planOfGraph") (EFieldAccess (EVar "place") "epHome")) (EVar "g")))))
(DFunDef false "linkInputsOf" ((PVar "frontGate") (PVar "paths") (PVar "tmpDir") (PVar "place")) (EMatch (EApp (EApp (EVar "judgedFirst") (EVar "frontGate")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "Err") (EVar "status"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (ETuple (EFieldAccess (EVar "place") "epHome") (EVar "emptyLinkPlan")))) (arm (PCon "Ok" (PCon "Some" (PVar "g"))) () (EApp (EApp (EVar "judgedPlanOf") (EApp (EApp (EApp (EVar "PlanSite") (EFieldAccess (EVar "paths") "bpCc")) (EVar "tmpDir")) (EFieldAccess (EVar "place") "epHome"))) (EVar "g")))))
(DTypeSig false "planOfGraph" (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "planOfGraph" ((PVar "home") (PVar "g")) (EBlock (DoLet false false (PVar "root") (EMatch (EApp (EVar "graphPackages") (EVar "g")) (arm (PCons (PVar "r") PWild) () (EVar "r")) (arm (PList) () (EVar "home")))) (DoExpr (EMatch (EApp (EVar "linkPlanOf") (EVar "g")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "plan")) () (EApp (EVar "Ok") (ETuple (EVar "root") (EVar "plan"))))))))
(DData Private "PlanSite" () ((variant "PlanSite" (ConNamed (field "psCc" (TyCon "String")) (field "psTmpDir" (TyCon "String")) (field "psHome" (TyCon "String"))))) ())
(DTypeSig false "judgedPlanOf" (TyFun (TyCon "PlanSite") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "judgedPlanOf" ((PVar "site") (PVar "g")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planOfGraph") (EFieldAccess (EVar "site") "psHome")) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "root") (PVar "plan")) () (ELet false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "plan") "lpLibs"))) (EApp (EVar "isNone") (EApp (EVar "probeClang") (EFieldAccess (EVar "site") "psCc")))) (EApp (EVar "Err") (EApp (EVar "clangMissingError") (EFieldAccess (EVar "site") "psCc"))) (EMatch (EApp (EApp (EApp (EApp (EVar "foreignLibErr") (EFieldAccess (EVar "site") "psCc")) (EFieldAccess (EVar "site") "psTmpDir")) (EVar "manifest")) (EFieldAccess (EVar "plan") "lpLibs")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "Ok") (ETuple (EVar "root") (EVar "plan"))))))))))))
(DTypeSig false "runBuildWasm" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasm" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EApp (EApp (EApp (EVar "runBuildWasmIn") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "runBuildWasmIn" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildWasmIn" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EApp (EApp (EApp (EApp (EVar "runBuildWasmRootsGo") (EVar "paths")) (EVar "tmpDir")) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EVar "options") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EVar "options") "boQuietEmit"))))) (EVar "frontGate")))
(DTypeSig true "runBuildWasmRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasmRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EVar "underNoProfile") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "runBuildWasmRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None")))))
(DTypeSig false "runBuildWasmRootsGo" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildWasmRootsGo" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "inputAbs")) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "watPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.wat")))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "wasmEmitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "edgeOutErr") (EApp (EVar "edgeOutPathError") (EVar "outPath"))) (DoLet false false (PVar "place") (ERecordCreate "EntryPlace" ((fa "epStdlibDir" (EVar "stdlibDir")) (fa "epInput" (EVar "inputAbs")) (fa "epHome" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "inputAbs")))))) (DoLet false false (PVar "early") (EMatch (EApp (EApp (EVar "judgedFirst") (EVar "frontGate")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "Some") (EVar "status"))) (arm (PCon "Ok" PWild) () (EVar "edgeOutErr")))) (DoExpr (EMatch (EVar "early") (arm (PCon "Some" (PVar "status")) () (EApp (EVar "buildErr") (EVar "status"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "wasmEmitter") (ELit (LString ""))) (EApp (EVar "buildErr") (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "wasmEmitterUnset") (ELit (LString "--target wasm"))))) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "wasmEmitter"))) (EApp (EVar "buildErr") (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "wasmEmitterMissing") (EVar "wasmEmitter")))) (EMatch (EApp (EVar "probeWasmTools") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm-tools not found on PATH; ")) (EApp (EVar "$core.display") (EVar "wasmToolsRemedy"))) (ELit (LString ""))))) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EIf (EFieldAccess (EVar "options") "boStrictEmit") (EApp (EApp (EVar "withStrictEmit") (EVar "wasmEmitter")) (EVar "emitArgsBase")) (ETuple (EVar "wasmEmitter") (EVar "emitArgsBase")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (EVar "options")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the wasm emitter `")) (EApp (EVar "$core.display") (EVar "wasmEmitter"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "watRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "wat") (EApp (EVar "stripTrailingUnit") (EVar "watRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "wat")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter produced empty WAT for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "watPath")) (EVar "wat")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "WAT"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EMatch (EApp (EApp (EVar "writeEdgeLoader") (EVar "root")) (EVar "outPath")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "r")))))) (EApp (EApp (EApp (EVar "wasmAssemble") (EVar "watPath")) (EVar "outPath")) (EVar "inputAbs")))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EApp (EApp (EVar "keptIrPath") (EVar "TWasm")) (EVar "outPath"))) (EVar "wat")) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))))))))
(DTypeSig false "dropTrailingNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingNewline" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "forwardEmitterStderr" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "forwardEmitterStderr" ((PVar "quiet") (PVar "err")) (EIf (EBinOp "||" (EVar "quiet") (EBinOp "==" (EApp (EVar "stringLength") (EVar "err")) (ELit (LInt 0)))) (ELit LUnit) (EApp (EVar "ePutStr") (EVar "err"))))
(DTypeSig false "probeWasmTools" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeWasmTools" (PWild) (EIf (EApp (EVar "toolReachable") (ELit (LString "wasm-tools"))) (EApp (EVar "Some") (ELit LUnit)) (EVar "None")))
(DTypeSig true "toolReachable" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "toolReachable" ((PVar "tool")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "tool")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "wasmEmitterUnset" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmEmitterUnset" ((PVar "verb")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"))))
(DTypeSig true "wasmEmitterMissing" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmEmitterMissing" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_WASM_EMITTER points to a missing binary: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "; build it with `sh test/wasm/build_wasm_oracle.sh`"))))
(DTypeSig true "wasmToolsRemedy" (TyCon "String"))
(DFunDef false "wasmToolsRemedy" () (ELit (LString "install it with `cargo install wasm-tools`")))
(DTypeSig false "wasmAssemble" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "wasmAssemble" ((PVar "watPath") (PVar "outPath") (PVar "inputAbs")) (EApp (EApp (EApp (EVar "finishedAt") (EApp (EVar "dirOf") (EVar "watPath"))) (EVar "outPath")) (ELam ((PVar "made")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: assembling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "parse")) (EVar "watPath") (ELit (LString "-o")) (EVar "made"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: validating ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "validate")) (ELit (LString "--features=all")) (EVar "made"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: stripping ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "strip")) (ELit (LString "--all")) (EVar "made") (ELit (LString "-o")) (EVar "made"))))) (ELam (PWild) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))
(DTypeSig false "finishedAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "finishedAt" ((PVar "tmpDir") (PVar "outPath") (PVar "make")) (EBlock (DoLet false false (PVar "made") (EIf (EApp (EVar "isSpecial") (EVar "outPath")) (EApp (EVar "Ok") (EVar "outPath")) (EApp (EApp (EVar "stagedName") (EVar "tmpDir")) (EVar "outPath")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "couldNotWrite") (EVar "outPath"))) (EVar "made"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "make") (EVar "path"))) (ELam ((PVar "status")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "path") (EVar "outPath")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "mapErr") (EApp (EVar "couldNotWrite") (EVar "outPath"))) (EApp (EApp (EVar "placeFile") (EVar "path")) (EVar "outPath"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EVar "status"))))))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "Ok" (PVar "status")) () (EApp (EVar "buildOk") (EVar "status")))))))
(DTypeSig false "stagedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "stagedName" ((PVar "tmpDir") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "createDirIn") (EVar "tmpDir")))) (ELam ((PVar "dir")) (EApp (EVar "Ok") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseOf") (EVar "outPath")))))))
(DTypeSig false "isSpecial" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isSpecial" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDirectory") (PVar "isFile") PWild)) () (EApp (EVar "not") (EBinOp "||" (EVar "isDirectory") (EVar "isFile")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "edgeOutPathError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutPathError" ((PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (ELit (LString "")))) (EVar "None") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "edgeOutNameError") (EVar "p")) (EVar "outPath"))) (ELam (PWild) (EApp (EApp (EVar "findMap") (EApp (EVar "edgeTaken") (EVar "p"))) (EApp (EVar "edgeFiles") (EVar "outPath")))))))))
(DTypeSig false "edgeFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "edgeFiles" ((PVar "outPath")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "chopExt") (EVar "outPath"))) (DoExpr (EListLit (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".mjs"))) (EVar "isEdgeLoader")) (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".bytes.mjs"))) (EVar "isEdgeLoader")) (ETuple (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "outPath"))) (ELit (LString "medaka_host.mjs"))) (EApp (EVar "startsWith") (ELit (LString "// medaka_host.mjs "))))))))
(DTypeSig false "edgeTaken" (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "edgeTaken" ((PVar "p") (PTuple (PVar "path") (PVar "written"))) (EBlock (DoLet false false (PVar "own") (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "written") (EVar "text"))) (arm (PCon "Err" PWild) () (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))))) (DoExpr (EIf (EBinOp "||" (EVar "own") (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True")))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader to `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`, which is a file no build wrote; move it, or choose another `-o` name"))))))))
(DTypeSig false "edgeOutNameError" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutNameError" ((PVar "p") (PVar "outPath")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "outPath")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".wasm"))) (EVar "outPath"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader beside the wasm and needs `-o` to end in `.wasm`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "stem") (ELit (LString "medaka_host"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".bytes"))) (EVar "stem"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mjs` and `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".bytes.mjs` beside the wasm, which would collide with the host module copy or the other loader form; choose a `-o` name other than `medaka_host` or one ending in `.bytes`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EVar "None"))))))
(DTypeSig false "writeEdgeLoader" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writeEdgeLoader" ((PVar "root") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeTexts") (EVar "p")) (EApp (EVar "baseOf") (EVar "outPath")))) (ELam ((PVar "texts")) (EApp (EApp (EApp (EApp (EVar "writeEdgeFiles") (EVar "root")) (EVar "outPath")) (EVar "p")) (EVar "texts")))))))
(DTypeSig false "edgeTexts" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "edgeTexts" ((PVar "p") (PVar "wasmFile")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (EVar "wasmFile"))) (ELam ((PVar "sourceForm")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "sourceForm") (EVar "b")))) (EApp (EApp (EVar "edgeBytesLoader") (EVar "p")) (EVar "wasmFile"))))))
(DTypeSig false "writeEdgeFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "writeEdgeFiles" ((PVar "root") (PVar "outPath") (PVar "_p") (PTuple (PVar "sourceForm") (PVar "bytesForm"))) (EBlock (DoLet false false (PVar "hostSrc") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "playground/medaka_host.mjs")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "hostSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the wasm host module at `")) (EApp (EVar "$core.display") (EVar "hostSrc"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "hostSrc")) (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "host")) () (EApp (EVar "firstWriteError") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "edgeFiles") (EVar "outPath")))) (EListLit (EVar "sourceForm") (EVar "bytesForm") (EVar "host")))))))))
(DTypeSig false "linkFault" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "linkFault" ((PVar "path")) (EMatch (EApp (EVar "isSymlink") (EVar "path")) (arm (PCon "Ok" (PCon "True")) () (EIf (EApp (EVar "keptBySystem") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path")))) (EApp (EVar "Err") (ELit (LString "it is a symbolic link the system keeps, which a build neither writes through nor removes; name a file"))) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "False") PWild)) () (EApp (EVar "Err") (ELit (LString "it is a symbolic link to something other than a file, and a build writes through no link")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "keptBySystem" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "keptBySystem" ((PVar "holder")) (EApp (EApp (EVar "any") (ELam ((PVar "root")) (EBinOp "||" (EBinOp "==" (EVar "holder") (EVar "root")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (EVar "holder"))))) (EListLit (ELit (LString "/dev")) (ELit (LString "/proc")))))
(DTypeSig false "writeOutput" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeOutput" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "linkFault") (EVar "path"))) (ELam (PWild) (EIf (EApp (EVar "isSpecial") (EVar "path")) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")) (EApp (EApp (EVar "mapErr") (EVar "snd")) (EApp (EVar "placeTexts") (EListLit (ETuple (EVar "path") (EVar "text")))))))))
(DTypeSig false "couldNotWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "couldNotWrite" ((PVar "what") (PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "what")) (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "firstWriteError" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstWriteError" ((PList)) (EVar "None"))
(DFunDef false "firstWriteError" ((PCons (PTuple (PVar "path") (PVar "text")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "writeOutput") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "firstWriteError") (EVar "rest")))))
(DTypeSig false "clangOptFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangOptFlag" ((PLit LUnit)) (EBlock (DoLet false false (PVar "optFlagRaw") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_CLANG_OPT"))) (ELit (LString "-O2")))) (DoExpr (EIf (EBinOp "==" (EVar "optFlagRaw") (ELit (LString ""))) (ELit (LString "-O2")) (EVar "optFlagRaw")))))
(DData Public "BuildProfile" () ((variant "BuildNormal" (ConPos)) (variant "BuildProbe" (ConPos))) ())
(DTypeSig false "profileClang" (TyFun (TyCon "BuildProfile") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "profileClang" ((PCon "BuildNormal") (PVar "normalOpt") PWild) (ETuple (EVar "normalOpt") (EVar "True")))
(DFunDef false "profileClang" ((PCon "BuildProbe") PWild (PVar "probeOpt")) (EIf (EBinOp "||" (EBinOp "==" (EVar "probeOpt") (ELit (LString ""))) (EBinOp "==" (EVar "probeOpt") (ELit (LString "-O0")))) (ETuple (ELit (LString "-O0")) (EVar "False")) (ETuple (EVar "probeOpt") (EVar "True"))))
(DTypeSig false "resolveProfile" (TyFun (TyCon "BuildProfile") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool")))))
(DFunDef false "resolveProfile" ((PVar "profile")) (EApp (EApp (EApp (EVar "profileClang") (EVar "profile")) (EApp (EVar "clangOptFlag") (ELit LUnit))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_CLANG_OPT"))) (ELit (LString "")))))
(DData Private "LinkJob" () ((variant "LinkJob" (ConNamed (field "ljCc" (TyCon "String")) (field "ljRtC" (TyCon "String")) (field "ljLlPath" (TyCon "String")) (field "ljOut" (TyCon "String")) (field "ljInput" (TyCon "String")) (field "ljTmpDir" (TyCon "String")) (field "ljProfile" (TyCon "BuildProfile")) (field "ljEmitAgain" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))))) ())
(DTypeSig false "clangLink" (TyFun (TyCon "LinkJob") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "clangLink" ((PVar "job") (PVar "projRoot") (PVar "libs") (PVar "stampBuild")) (EMatch (EApp (EApp (EApp (EApp (EVar "provenanceObject") (EVar "stampBuild")) (EFieldAccess (EVar "job") "ljCc")) (EFieldAccess (EVar "job") "ljTmpDir")) (EVar "projRoot")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "Ok" (PVar "provObj")) () (EApp (EApp (EApp (EVar "clangLinkGo") (EVar "job")) (EApp (EVar "libLinkFlags") (EVar "libs"))) (EVar "provObj")))))
(DTypeSig false "libLinkFlags" (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "libLinkFlags" ((PList)) (EListLit))
(DFunDef false "libLinkFlags" ((PCons (PVar "lib") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flDir"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "libLinkFlags") (EVar "rest"))))))
(DTypeSig false "foreignLibErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "foreignLibErr" (PWild PWild PWild (PList)) (EVar "None"))
(DFunDef false "foreignLibErr" ((PVar "cc") (PVar "tmpDir") (PVar "rootManifest") (PVar "libs")) (EBlock (DoLet false false (PVar "probeC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ffi_lib_probe.c")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probeC")) (ELit (LString "int main(void) { return 0; }\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the foreign-library probe source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "foreignLibErrGo") (EVar "cc")) (EVar "tmpDir")) (EVar "rootManifest")) (EVar "probeC")) (EVar "libs")))))))
(DTypeSig false "foreignLibErrGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "foreignLibErrGo" ((PVar "cc") (PVar "tmpDir") (PVar "rootManifest") (PVar "probeC") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "lib") (PVar "rest"))) (EBlock (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ffi_lib_probe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EBinOp "++" (EListLit (EVar "probeC") (ELit (LString "-o")) (EVar "probeOut")) (EApp (EVar "libLinkFlags") (EListLit (EVar "lib"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " to check the foreign library `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EApp (EVar "Some") (EApp (EApp (EVar "missingLibMsg") (EVar "rootManifest")) (EVar "lib")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "missingLibMsg" (TyFun (TyCon "String") (TyFun (TyCon "ForeignLib") (TyCon "String"))))
(DFunDef false "missingLibMsg" ((PVar "rootManifest") (PVar "lib")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "lib") "flName")) (DoLet false false (PVar "searched") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (ELit (LString "the linker's default search path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flDir"))) (ELit (LString " or on the linker's default search path"))))) (DoLet false false (PVar "pointAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "point the key `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "rootManifest"))) (ELit (LString " at the directory holding it, such as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (ELit (LString "vendor/lib"))))) (ELit (LString "`")))) (DoLet false false (PVar "declaredAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it is declared at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "flLine")))) (ELit (LString "")))) (DoLet false false (PVar "fix") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flManifest") (EVar "rootManifest")) (EVar "pointAt") (EMatch (EFieldAccess (EVar "lib") "flRemedy") (arm (PCon "NoRemedy") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "pointAt"))) (ELit (LString "")))) (arm (PCon "CacheEntry") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString ", a package in the package cache, whose directory is not yours to point into; "))) (EApp (EVar "$core.display") (EVar "pointAt"))) (ELit (LString "")))) (arm (PCon "WriteDir" (PVar "dir")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString ", whose directory is not searched; write `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "dir")))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "rootManifest"))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error [")) (EApp (EVar "$core.display") (EVar "BFfiLibNotFound"))) (ELit (LString "]: foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` not found in "))) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "alsoClause")) (EFieldAccess (EVar "lib") "flAlso"))))) (ELit (LString ""))))))
(DTypeSig false "alsoClause" (TyFun (TyCon "OtherLine") (TyCon "String")))
(DFunDef false "alsoClause" ((PVar "o")) (EBlock (DoLet false false (PVar "dir") (EMatch (EFieldAccess (EVar "o") "olDir") (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "d")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (`")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`)")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; it is also declared at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "o") "olManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "o") "olLine")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))))))
(DTypeSig false "provenanceObject" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "provenanceObject" ((PCon "False") PWild PWild PWild) (EApp (EVar "Ok") (ELit (LString ""))))
(DFunDef false "provenanceObject" ((PCon "True") (PVar "cc") (PVar "tmpDir") (PVar "projRoot")) (EBlock (DoLet false false (PVar "provC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.c")))) (DoLet false false (PVar "provO") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.o")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "provC")) (EApp (EVar "provenanceSource") (EVar "projRoot"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the build-provenance source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "clangOptFlag") (ELit LUnit)) (ELit (LString "-c"))) (EVar "gcSectionsCflags")) (EListLit (EVar "provC") (ELit (LString "-o")) (EVar "provO")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling the build-provenance stamp failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "provO")))))))))))
(DTypeSig false "provenanceSource" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "provenanceSource" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "fingerprint") (EApp (EVar "stampSafe") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (DoLet false false (PVar "commit") (EApp (EVar "stampSafe") (EApp (EVar "stampCommit") (EVar "projRoot")))) (DoLet false false (PVar "date") (EApp (EVar "stampSafe") (EApp (EVar "stampDate") (ELit LUnit)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "const char mdk_build_fingerprint_str[] = \"")) (EVar "fingerprint") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_commit_str[] = \"")) (EVar "commit") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_date_str[] = \"")) (EVar "date") (ELit (LString "\";\n")))))))
(DTypeSig false "stampSafe" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stampSafe" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "s")) (EApp (EApp (EVar "contains") (ELit (LString "\\"))) (EVar "s"))) (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "s"))) (ELit (LString "")) (EVar "s")))
(DTypeSig false "stampCommit" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampCommit" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "rev-parse")) (ELit (LString "--short")) (ELit (LString "HEAD"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "short") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "short") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "short") (EApp (EVar "stampDirtySuffix") (EVar "projRoot"))))))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "stampDirtySuffix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDirtySuffix" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "status")) (ELit (LString "--porcelain"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString ""))) (ELit (LString "")) (ELit (LString "-dirty")))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "stampDate" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDate" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "date"))) (EListLit (ELit (LString "-u")) (ELit (LString "+%Y-%m-%d")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm PWild () (ELit (LString "")))))
(DTypeSig true "objCacheDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "objCacheDir" (PWild) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))))
(DTypeSig false "rtObjCacheKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "rtObjCacheKey" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags")) (EBlock (DoLet false false (PVar "flags") (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "rtCflags"))) (DoLet false false (PVar "version") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "ccVersionText") (EVar "cc")))) (DoExpr (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "runtimeDigest") (EApp (EVar "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags")))) (EApp (EVar "dirOf") (EVar "rtC"))) (EListLit (EApp (EVar "baseOf") (EVar "rtC"))))))))
(DTypeSig false "cachedRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "cachedRtObj" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "rtObjCacheKey") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "rtCflags"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "objPath") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "rt-")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".o"))))) (DoLet false false (PVar "hit") (EApp (EVar "cachedWhole") (EVar "objPath"))) (DoExpr (EIf (EVar "hit") (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"))) (EApp (EVar "touchEach") (EListLit (EVar "objPath") (EApp (EVar "cachedDigestPath") (EVar "objPath")))))) (DoExpr (EVar "objPath"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "populateRtObj") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "rtCflags")) (EVar "dir")) (EVar "objPath"))))))))))))
(DTypeSig false "populateRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))))
(DFunDef false "populateRtObj" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags") (PVar "dir") (PVar "objPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rtobj_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "tOut") PWild)) () (EBlock (DoLet false false (PVar "tmpObj") (EApp (EVar "trimAscii") (EVar "tOut"))) (DoExpr (EIf (EBinOp "==" (EVar "tmpObj") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "rtCflags")) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "tmpObj")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "tmpObj") (EVar "objPath"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoExpr (EApp (EVar "recordCached") (EVar "objPath"))) (DoExpr (EApp (EVar "sweepStaleObjCacheEntries") (EVar "dir"))) (DoExpr (EVar "objPath")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed mv; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString ""))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed compile; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString "")))))))))))) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "sweepStaleObjCacheEntries" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleObjCacheEntries" ((PVar "dir")) (EBlock (DoLet false false (PVar "findArgs") (EListLit (EVar "dir") (ELit (LString "-maxdepth")) (ELit (LString "1")) (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "(")) (ELit (LString "-name")) (ELit (LString "rt-*.o")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "rt-*.o.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "vm-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "vm-*.a.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "process-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "process-*.a.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "stdio-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "stdio-*.a.sha256")) (ELit (LString ")")) (ELit (LString "-mtime")) (ELit (LString "+30")) (ELit (LString "-delete")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig false "rtObjNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rtObjNote" ((PVar "rtObjEnv") (PVar "rtCached")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EBinOp "==" (EVar "rtCached") (EVar "rtObjEnv"))) (ELit (LString "MEDAKA_RT_OBJ (explicit)")) (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (ELit (LString "inline (no cache)")) (EBinOp "++" (EBinOp "++" (ELit (LString "cache ")) (EApp (EVar "$core.display") (EVar "rtCached"))) (ELit (LString ""))))))
(DTypeSig false "clangLinkGo" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "clangLinkGo" ((PVar "job") (PVar "libFlags") (PVar "provObj")) (EApp (EApp (EApp (EApp (EApp (EVar "clangLinkTimed") (EVar "job")) (EVar "libFlags")) (EVar "provObj")) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "clangLinkTimed" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "clangLinkTimed" ((PVar "job") (PVar "libFlags") (PVar "provObj") (PVar "perfOn") (PVar "tLink0")) (EBlock (DoLet false false (PVar "cc") (EFieldAccess (EVar "job") "ljCc")) (DoLet false false (PVar "rtC") (EFieldAccess (EVar "job") "ljRtC")) (DoLet false false (PVar "llPath") (EFieldAccess (EVar "job") "ljLlPath")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "job") "ljOut")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "job") "ljInput")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "job") "ljTmpDir")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "gcLibs"))) () (EBlock (DoLet false false (PVar "tGcProbe") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "gc-probe"))) (EBinOp "-" (EVar "tGcProbe") (EVar "tLink0"))) (EVar "cc"))) (DoLet false false (PTuple (PVar "optFlag") (PVar "ltoAllowed")) (EApp (EVar "resolveProfile") (EFieldAccess (EVar "job") "ljProfile"))) (DoLet false false (PVar "lto") (EIf (EVar "ltoAllowed") (EApp (EVar "detectLto") (EVar "cc")) (EVar "None"))) (DoLet false false (PVar "rtObjEnv") (EIf (EVar "ltoAllowed") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_RT_OBJ"))) (ELit (LString ""))) (ELit (LString "")))) (DoLet false false (PVar "rtCached") (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "rtObjEnv"))) (EVar "rtObjEnv") (EApp (EApp (EApp (EApp (EVar "cachedRtObj") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EBinOp "++" (EVar "gcCflags") (EApp (EVar "ltoCflags") (EVar "lto")))))) (DoLet false false (PVar "rtInput") (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (EVar "rtC") (EVar "rtCached"))) (DoLet false false (PVar "tRtObj") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "rt-obj"))) (EBinOp "-" (EVar "tRtObj") (EVar "tGcProbe"))) (EApp (EApp (EVar "rtObjNote") (EVar "rtObjEnv")) (EVar "rtCached")))) (DoLet false false (PVar "preludeObj") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoLet false false (PVar "unitFlags") (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags"))) (DoLet false false (PVar "cacheDir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoLet false false (PVar "runtimeInputs") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runtimeUnitArchive") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "process"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runtimeUnitArchive") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "stdio"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "stdio")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "linkVmRuntime") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "vm")) (EApp (EVar "Ok") (EBinOp "++" (EVar "vm") (EListLit (EVar "process") (EVar "stdio"))))))))))) (DoLet false true (PVar "objectsOf") (ELam ((PVar "units")) (EApp (EApp (EApp (EApp (EVar "unitObjects") (EVar "cc")) (EBinOp "++" (EVar "unitFlags") (EApp (EVar "ltoCflags") (EVar "lto")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString "")))) (EVar "units")))) (DoLet false false (PVar "firstMade") (EApp (EVar "objectsOf") (EApp (EVar "unitInputsBeside") (EVar "llPath")))) (DoLet false false (PVar "unitMade") (EIf (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "firstMade") "uoDamaged") (ELit (LInt 0))) (EApp (EFieldAccess (EVar "job") "ljEmitAgain") (ELit LUnit))) (EApp (EVar "objectsOf") (EApp (EVar "unitInputsBeside") (EVar "llPath"))) (EVar "firstMade"))) (DoLet false false (PVar "unitInputs") (EFieldAccess (EVar "unitMade") "uoInputs")) (DoLet false false (PVar "tUnits") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "unitInputs"))) (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "unit-obj"))) (EBinOp "-" (EVar "tUnits") (EVar "tRtObj"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "unitMade") "uoCompiled")))) (ELit (LString " compiled, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "unitMade") "uoReused")))) (ELit (LString " reused")))) (ELit LUnit))) (DoLet false true (PVar "objInputs") (ELam ((PVar "runtimes")) (EIf (EBinOp "==" (EVar "preludeObj") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "llPath")) (EVar "unitInputs")) (EListLit (EVar "rtInput"))) (EVar "runtimes")) (EBinOp "++" (EListLit (EVar "llPath") (EVar "preludeObj") (EVar "rtInput")) (EVar "runtimes"))))) (DoLet false true (PVar "linkInputs") (ELam ((PVar "process")) (EIf (EBinOp "==" (EVar "provObj") (ELit (LString ""))) (EApp (EVar "objInputs") (EVar "process")) (EBinOp "++" (EApp (EVar "objInputs") (EVar "process")) (EListLit (EVar "provObj")))))) (DoLet false false (PVar "sectionsLink") (EApp (EVar "gcSectionsLinkFlag") (ELit LUnit))) (DoLet false false (PVar "plainLd") (EApp (EApp (EVar "plainLinker") (EVar "lto")) (EVar "cc"))) (DoLet false false (PVar "argsWith") (ELam ((PVar "made") (PVar "process") (PVar "libs")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EApp (EVar "ltoLinkFlags") (EVar "lto"))) (EVar "plainLd")) (EApp (EApp (EVar "ltoCacheFlags") (EVar "lto")) (EVar "cacheDir"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "linkInputs") (EVar "process"))) (EVar "libFlags")) (EVar "libs")) (EListLit (EVar "sectionsLink") (ELit (LString "-lm")) (ELit (LString "-o")) (EVar "made"))))) (DoExpr (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outPath")) (ELam ((PVar "made")) (EBlock (DoLet false false (PVar "ccRes") (EApp (EApp (EVar "$core.andThen") (EVar "runtimeInputs")) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "linkWithGcFallback") (EVar "cc")) (EApp (EApp (EVar "argsWith") (EVar "made")) (EVar "process"))) (EVar "gcLibs"))) (ELam (PWild) (EApp (EApp (EApp (EVar "programThere") (EVar "cc")) (EVar "made")) (EVar "outPath"))))))) (DoLet false false (PVar "tClang") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "clang"))) (EBinOp "-" (EVar "tClang") (EVar "tUnits"))) (EVar "inputAbs"))) (DoExpr (EMatch (EVar "ccRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: linking ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))))))
(DTypeSig false "programThere" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "programThere" ((PVar "cc") (PVar "made") (PVar "outPath")) (EMatch (EApp (EVar "statFile") (EVar "made")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " exited 0 and left no program at "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "made")) (EVar "why")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild (PCon "True") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " exited 0 and left "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " empty (0 bytes); if a second run fails the same way, report the command line."))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "linkWithGcFallback" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "linkWithGcFallback" ((PVar "cc") (PVar "argsWith") (PVar "gcLibs")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "gcLibs"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "shared") (EApp (EVar "gcSharedLibs") (EVar "gcLibs"))) (DoExpr (EIf (EBinOp "==" (EVar "shared") (EVar "gcLibs")) (EApp (EVar "Err") (EVar "e")) (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "shared")))))))))
(DTypeSig false "preludeObjOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "preludeObjOf" (PWild) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_PRELUDE_OBJ"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "p") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "p"))) (EVar "p") (ELit (LString ""))))))
(DTypeSig false "withEmitHalf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withEmitHalf" ((PVar "half") (PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMIT_HALF=")) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))
(DTypeSig false "withUnitEmit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "withUnitEmit" ((PVar "dir") (PVar "prog") (PVar "args")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a unit build with no directory fails in the emitter"))) (EApp (EVar "makeDir") (EVar "dir")))) (DoExpr (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_EMIT_UNITS=1")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_UNIT_DIR=")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig false "unitInputsBeside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unitInputsBeside" ((PVar "llPath")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "llPath"))) (ELit (LString "units")))) (ELit (LString "manifest")))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\n"))) (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig false "withStrictEmit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withStrictEmit" ((PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_STRICT=1")) (EVar "prog")) (EVar "args"))))
(DTypeSig false "withPreludeCompiler" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withPreludeCompiler" ((PVar "prog") (PVar "args")) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (ETuple (EVar "prog") (EVar "args"))) (arm (PVar "id") () (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "preludeCompilerEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig false "runEmitterFor" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "BuildOptions") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "runEmitterFor" ((PVar "frontGate") (PVar "options") (PVar "diagPath") (PVar "prog") (PVar "args")) (EBlock (DoLet false false (PVar "profileSet") (EMatch (EApp (EApp (EVar "orElse") (EFieldAccess (EVar "options") "boHostProfile")) (EUnOp "!" (EVar "selectedProfile"))) (arm (PCon "Some" (PVar "p")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "targetProfileEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "siblingSet") (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "Some" (PVar "real")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingTargetEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit (ELit (LString "-u")) (EVar "siblingTargetEnv"))))) (DoLet false false (PVar "standInSet") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingStandInsEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "options") "boStandIns")))) (ELit (LString ""))))) (DoLet false false (PVar "confineSet") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "confineEmitEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "options") "boConfine") (ELit (LString "1")) (ELit (LString ""))))) (ELit (LString ""))))) (DoLet false false (PVar "ackPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELit (LString "gate.ack")))) (DoLet false false (PVar "gateSet") (EMatch (EVar "frontGate") (arm (PCon "Some" (PVar "ask")) () (EApp (EApp (EApp (EVar "gateAssignments") (EVar "ask")) (EVar "diagPath")) (EVar "ackPath"))) (arm (PCon "None") () (EVar "noGateAssignments")))) (DoLet false false (PVar "res") (EApp (EApp (EVar "hearingEmitter") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELam ((PVar "stampSet")) (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "siblingSet") (EVar "standInSet")) (EVar "confineSet")) (EVar "profileSet")) (EVar "gateSet")) (EListLit (EVar "stampSet") (EVar "prog"))) (EVar "args")))))) (DoExpr (EMatch (ETuple (EVar "frontGate") (EVar "res")) (arm (PTuple (PCon "Some" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EIf (EApp (EVar "fileExists") (EVar "ackPath")) (EVar "res") (EApp (EVar "Err") (ELit (LString "emitter did not run the front-end gate; rebuild it with `make medaka`"))))) (arm PWild () (EVar "res"))))))
(DTypeSig true "emitPreludeObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "emitPreludeObj" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath")) (EMatch (EApp (EApp (EVar "outputFault") (ELit (LString "--emit-prelude-obj"))) (EVar "outObjPath")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the prelude compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "emitPreludeObjIn") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "outObjPath")) (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))))))
(DTypeSig false "emitPreludeObjIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "emitPreludeObjIn" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath") (PVar "tmpDir")) (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime")))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "stubPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude_entry.mdk")))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude.ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "stubPath")) (ELit (LString "main = ()\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the prelude-object entry stub"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "emitArgsBase") (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk"))) (EVar "stubPath") (EVar "tmpDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (DoLet false false (PVar "emitter2") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EVar "medaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "prelude"))) (EVar "emitProg0")) (EVar "emitArgs0"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoExpr (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed emitting the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EVar "ir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "prelude IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "ccArgs") (ELam ((PVar "made")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EListLit (ELit (LString "-c")) (EVar "llPath") (ELit (LString "-o")) (EVar "made"))))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outObjPath")) (ELam ((PVar "made")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "ccArgs") (EVar "made"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: clang failed compiling the prelude object\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled prelude object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))) (DoExpr (EIf (EApp (EVar "isOk") (EVar "done")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "None")) (EVar "emitErr")) (EListLit)) (EVar "done")) (EVar "done"))))))))))))))))))))))))
(DTypeSig true "emitRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObj" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EApp (EVar "outputFault") (ELit (LString "--emit-rt-obj"))) (EVar "outObjPath")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EIf (EApp (EVar "not") (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "emitRtObjGo") (EVar "cc")) (EVar "root")) (EVar "outObjPath"))))))))
(DTypeSig false "emitRtObjGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObjGo" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the runtime compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime")))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "ccArgs") (ELam ((PVar "made")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "ltoCflags") (EApp (EVar "detectLto") (EVar "cc")))) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "made"))))) (DoExpr (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outObjPath")) (ELam ((PVar "made")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "ccArgs") (EVar "made"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling runtime object failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled runtime object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))))))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("fs") ((mem "findProgram" false) (mem "isDir" false) (mem "makeDirAll" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("file") ((mem "read" false) (mem "withReader" false))))
(DUse false (UseGroup ("bytes") ((mem "toArray" false))))
(DUse false (UseGroup ("temp") ((mem "createDirIn" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "placeFile" false) (mem "placeTexts" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "joinNl" false) (mem "envOr" false) (mem "splitOnChar" false) (mem "gitAsksOnly" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false) (mem "endsWith" false) (mem "lines" false) (mem "replaceFirst" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "trimAscii" false) (mem "words" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "cachedDigestPath" false) (mem "cachedWhole" false) (mem "linkVmRuntime" false) (mem "recordCached" false) (mem "runtimeDigest" false) (mem "runtimeUnitArchive" false) (mem "touchEach" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersion" false) (mem "ccVersionText" false) (mem "installedDir" false))))
(DUse false (UseGroup ("driver" "unit_objects") ((mem "UnitObjects" true) (mem "unitObjects" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "preludeCompilerEnv" false) (mem "shippedInputs" false) (mem "takePreludeDecls" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "findProjectRoot" false) (mem "findProjectRootOrSelf" false) (mem "loadErrorMessage" false) (mem "manifestSiteRoot" false) (mem "packageGraphOfTyped" false) (mem "readDeps" false) (mem "targetEntryRoots" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "PackageGraph" false) (mem "entryDirOf" false) (mem "graphPackages" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true) (mem "LinkPlan" true) (mem "OtherLine" true) (mem "Remedy" true) (mem "emptyLinkPlan" false) (mem "linkPlanOf" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "keyValueLine" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "cacheRootOf" false) (mem "chopExt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "parse_cache") ((mem "notePreludeParse" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectedProfile" false) (mem "profileName" false) (mem "targetProfileEnv" false))))
(DUse false (UseGroup ("backend" "wasm_loader") ((mem "edgeLoader" false) (mem "edgeBytesLoader" false) (mem "isEdgeLoader" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "hearingEmitter" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false) (mem "gateAssignments" false) (mem "noGateAssignments" false) (mem "readDiagJson" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "emitDiagExitCode" false) (mem "siblingTargetEnv" false) (mem "siblingStandInsEnv" false) (mem "standInRows" false) (mem "mkDiag" false) (mem "parseErrDiag" false) (mem "ppDiag" false) (mem "ppDiagCliSrc" false))))
(DData Public "BuildReport" () ((variant "BuildReport" (ConNamed (field "status" (TyCon "String")) (field "keptIr" (TyApp (TyCon "Option") (TyCon "String"))) (field "keptIrScope" (TyApp (TyCon "Option") (TyCon "String"))) (field "emitterStderr" (TyCon "String")) (field "notes" (TyApp (TyCon "List") (TyCon "Diag"))) (field "diagEnvelope" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "buildOk" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildOk" ((PVar "status")) (EApp (EVar "Ok") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DTypeSig true "buildErr" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildErr" ((PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DData Public "BuildTarget" () ((variant "TNative" (ConPos)) (variant "TWasm" (ConPos))) ())
(DTypeSig false "withBuildNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DTypeSig false "withIrScope" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withIrScope" ((PVar "scope") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIrScope" (EVar "scope"))))))
(DFunDef false "withIrScope" ((PVar "scope") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIrScope" (EVar "scope"))))))
(DTypeSig false "withPlanNotes" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withPlanNotes" ((PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "notes" (EBinOp "++" (EVar "ns") (EFieldAccess (EVar "r") "notes")))))))
(DFunDef false "withPlanNotes" ((PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "notes" (EBinOp "++" (EVar "ns") (EFieldAccess (EVar "r") "notes")))))))
(DTypeSig false "withEnvelopeOk" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withEnvelopeOk" ((PVar "env") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "diagEnvelope" (EVar "env"))))))
(DFunDef false "withEnvelopeOk" (PWild (PVar "err")) (EVar "err"))
(DTypeSig false "refusedWith" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "refusedWith" ((PVar "env") (PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "env"))))))
(DTypeSig false "askedEnvelope" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "askedEnvelope" ((PCon "Some" (PVar "ask")) (PVar "path")) (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "readDiagJson") (EVar "path")) (EVar "None")))
(DFunDef false "askedEnvelope" ((PCon "None") PWild) (EVar "None"))
(DTypeSig true "ppBuildReport" (TyFun (TyCon "BuildReport") (TyCon "String")))
(DFunDef false "ppBuildReport" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "r") "status") (EMatch (EFieldAccess (EVar "r") "keptIr") (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\nkept IR: ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))))) (EFieldAccess (EVar "r") "keptIrScope"))))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "ppDiag") (EVar "d"))))) (EFieldAccess (EVar "r") "notes")))) (EIf (EBinOp "==" (EApp (EVar "stringLength") (EFieldAccess (EVar "r") "emitterStderr")) (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (ELit (LString "\n")) (EFieldAccess (EVar "r") "emitterStderr")))))
(DTypeSig true "exeDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "exeDir" ((PLit LUnit)) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "defaultMedakaRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaRoot" ((PLit LUnit)) (EApp (EVar "exeDir") (ELit LUnit)))
(DTypeSig true "defaultMedakaEmitter" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaEmitter" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "exeDir") (ELit LUnit))) (ELit (LString "medaka_emitter"))))
(DTypeSig true "readPreludeFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeFile" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "path"))) (ELam ((PVar "src")) (EApp (EApp (EVar "validatedPrelude") (EVar "path")) (EVar "src")))))
(DTypeSig false "readPreludeText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readPreludeText" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the stdlib prelude at `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src")))))
(DTypeSig false "validatedPrelude" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "validatedPrelude" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "pe")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path")) (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "pe"))))) (ELit (LString "\n  (while loading the implicit prelude)"))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoExpr (EApp (EApp (EVar "notePreludeParse") (EVar "src")) (EVar "decls"))) (DoExpr (EApp (EVar "Ok") (EVar "src")))))))
(DTypeSig true "readPreludeSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs")))))
(DFunDef false "readPreludeSources" ((PVar "stdlibDir")) (EApp (EApp (EVar "readPreludeSourcesAs") (EApp (EVar "buildFingerprint") (ELit LUnit))) (EVar "stdlibDir")))
(DTypeSig true "readPreludeSourcesAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeInputs"))))))
(DFunDef false "readPreludeSourcesAs" ((PVar "compiler") (PVar "stdlibDir")) (EBlock (DoLet false false (PVar "rtPath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "runtime.mdk")))) (DoLet false false (PVar "corePath") (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (ELit (LString "core.mdk")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeText") (EVar "rtPath"))) (ELam ((PVar "rsrc")) (EMatch (EApp (EVar "readPreludeText") (EVar "corePath")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "csrc")) () (EBlock (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) ((fa "pnCompiler" (EVar "compiler"))))) (DoExpr (EIf (EApp (EVar "takePreludeDecls") (EVar "inputs")) (EApp (EVar "Ok") (EVar "inputs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "rtPath")) (EVar "rsrc"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "validatedPrelude") (EVar "corePath")) (EVar "csrc"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "inputs"))))))))))))))))
(DTypeSig false "stripTrailingUnit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripTrailingUnit" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")) (ELit (LString "()\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "makeTempDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeTempDir" (PWild) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "scratchCandidatesFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))) (DoExpr (EMatch (EApp (EVar "firstScratchDir") (EVar "candidates")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "e"))))))))
(DTypeSig false "firstScratchDir" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "firstScratchDir" ((PList)) (EApp (EVar "Err") (ELit (LString "no scratch directory candidate"))))
(DFunDef false "firstScratchDir" ((PList (PVar "root"))) (EApp (EVar "makeScratchIn") (EVar "root")))
(DFunDef false "firstScratchDir" ((PCons (PVar "root") (PVar "rest"))) (EMatch (EApp (EVar "makeScratchIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "firstScratchDir") (EVar "rest")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e2")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "e2"))) (ELit (LString "")))))))))
(DTypeSig false "rootedDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "rootedDir" ((PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EVar "dir") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))
(DTypeSig false "makeScratchIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeScratchIn" ((PVar "root")) (EMatch (EApp (EVar "scratchDirIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" PWild) () (EApp (EVar "makeRootedScratch") (EVar "root")))))
(DTypeSig false "makeRootedScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeRootedScratch" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }")) (ELit (LString "sh")) (EVar "root"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "scratchDirIn") (EVar "root"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err"))))))
(DTypeSig false "scratchDirIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "scratchDirIn" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka_build_XXXXXX")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "out") PWild) () (ELet false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "mktemp -d printed no path"))) (EApp (EVar "Ok") (EApp (EVar "rootedDir") (EVar "dir"))))))))))
(DTypeSig true "defaultScratchRoot" (TyCon "String"))
(DFunDef false "defaultScratchRoot" () (ELit (LString "/var/tmp/medaka-scratch")))
(DTypeSig false "isTmpRoot" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTmpRoot" ((PVar "dir")) (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString "/tmp"))) (EBinOp "==" (EVar "dir") (ELit (LString "/tmp/")))))
(DTypeSig false "isExplicitScratch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isExplicitScratch" ((PVar "tmpdir")) (EBinOp "&&" (EBinOp "/=" (EVar "tmpdir") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isTmpRoot") (EVar "tmpdir")))))
(DTypeSig false "scratchCandidatesFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scratchCandidatesFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir")) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig true "scratchProbeManifest" (TyFun (TyCon "ScratchProbe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ScratchManifestError")) (TyCon "String")))))
(DFunDef false "scratchProbeManifest" ((PVar "probe")) (EBlock (DoLet false false (PVar "stdlib") (EApp (EVar "installedStdlib") (ELit LUnit))) (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlib")) (EFieldAccess (EVar "probe") "spTarget"))) (DoLet false false (PVar "targetRoot") (EApp (EVar "canonicalOrSelf") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EVar "targetRoot"))) (DoExpr (EIf (EApp (EApp (EVar "scratchDepExists") (EFieldAccess (EVar "probe") "spRuntimeDep")) (EVar "deps")) (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: target dependency name ")) (EFieldAccess (EVar "probe") "spRuntimeDep")) (ELit (LString " is already declared"))))) (EMatch (EApp (EApp (EVar "targetGraph") (EVar "stdlib")) (EFieldAccess (EVar "probe") "spTarget")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EVar "fault")))) (arm (PCon "Ok" (PVar "g")) () (EMatch (EApp (EApp (EApp (EVar "scratchLibs") (EVar "probe")) (EVar "home")) (EVar "g")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "TargetPackages") (EVar "why")))) (arm (PCon "Ok" (PVar "libs")) () (EMatch (EApp (EVar "writeProbeShim") (EVar "probe")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "ScratchFailure") (EVar "why")))) (arm (PCon "Ok" (PVar "shimDir")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "scratchManifestText") (EFieldAccess (EVar "probe") "spName")) (EBinOp "++" (EVar "deps") (EListLit (ETuple (EFieldAccess (EVar "probe") "spRuntimeDep") (EVar "shimDir"))))) (EVar "libs")))))))))))))
(DTypeSig false "writeProbeShim" (TyFun (TyCon "ScratchProbe") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "writeProbeShim" ((PVar "probe")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "probe") "spTmpDir")) (EFieldAccess (EVar "probe") "spRuntimeDep"))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "native probe scratch manifest: could not create ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "firstWriteError") (EListLit (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka.toml"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[package]\nname = \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "probe") "spRuntimeDep"))) (ELit (LString "\"\n")))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rt.mdk"))) (ELit (LString "export import runtime.*\n"))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sys.mdk"))) (ELit (LString "export import env.*\n"))))) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))))))
(DTypeSig false "scratchLibs" (TyFun (TyCon "ScratchProbe") (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "scratchLibs" ((PVar "probe") (PVar "home") (PVar "g")) (EIf (EFieldAccess (EVar "probe") "spLinks") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "judgedPlanOf") (EApp (EApp (EApp (EVar "PlanSite") (EApp (EVar "buildCc") (ELit LUnit))) (EFieldAccess (EVar "probe") "spTmpDir")) (EVar "home"))) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "plan")) () (ELet false PWild (EApp (EVar "noteOnce") (EFieldAccess (EVar "plan") "lpNotes")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "scratchLibRoot")) (EFieldAccess (EVar "plan") "lpLibs")))))))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printedNotes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "printedNotes" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "noteOnce" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteOnce" ((PVar "notes")) (EApp (EApp (EDictApp "each") (EVar "noteOne")) (EVar "notes")))
(DTypeSig false "noteOne" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "noteOne" ((PVar "note")) (EIf (EApp (EApp (EDictApp "elem") (EVar "note")) (EUnOp "!" (EVar "printedNotes"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "printedNotes")) (EBinOp "::" (EVar "note") (EUnOp "!" (EVar "printedNotes"))))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "note"))))))
(DTypeSig false "buildCc" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "buildCc" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang"))))
(DTypeSig false "installedRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedRoot" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))
(DTypeSig false "installedStdlib" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedStdlib" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "installedRoot") (ELit LUnit)))) (ELit (LString "stdlib"))))
(DData Public "ScratchManifestError" () ((variant "TargetPackages" (ConPos (TyCon "String"))) (variant "ScratchFailure" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ScratchManifestError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TargetPackages" (PVar "$der$a0")) (PCon "TargetPackages" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ScratchFailure" (PVar "$der$a0")) (PCon "ScratchFailure" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScratchManifestError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TargetPackages" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TargetPackages ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ScratchFailure" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ScratchFailure ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "ScratchProbe" () ((variant "ScratchProbe" (ConNamed (field "spName" (TyCon "String")) (field "spTarget" (TyCon "String")) (field "spRuntimeDep" (TyCon "String")) (field "spTmpDir" (TyCon "String")) (field "spLinks" (TyCon "Bool"))))) ())
(DTypeSig false "scratchDepExists" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "scratchDepExists" (PWild (PList)) (EVar "False"))
(DFunDef false "scratchDepExists" ((PVar "wanted") (PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "wanted")) (EApp (EApp (EVar "scratchDepExists") (EVar "wanted")) (EVar "rest"))))
(DTypeSig true "scratchManifestText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "scratchManifestText" ((PVar "projectName") (PVar "deps") (PVar "libs")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[project]\nname = \"")) (EVar "projectName") (ELit (LString "\"\n")) (EApp (EApp (EVar "renderScratchSection") (ELit (LString "dependencies"))) (EApp (EApp (EMethodRef "map") (EVar "scratchLine")) (EVar "deps"))) (EApp (EApp (EVar "renderScratchSection") (ELit (LString "foreign-libraries"))) (EApp (EApp (EMethodRef "map") (EVar "scratchLine")) (EVar "libs"))))))
(DTypeSig false "renderScratchSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderScratchSection" (PWild (PList)) (ELit (LString "")))
(DFunDef false "renderScratchSection" ((PVar "title") (PVar "lines")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\n[")) (EVar "title") (ELit (LString "]\n")) (EApp (EVar "joinNl") (EVar "lines")) (ELit (LString "\n")))))
(DTypeSig false "scratchLine" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "scratchLine" ((PTuple (PVar "name") (PVar "value"))) (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "value")))
(DTypeSig false "scratchLibRoot" (TyFun (TyCon "ForeignLib") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "scratchLibRoot" ((PVar "lib")) (ETuple (EFieldAccess (EVar "lib") "flName") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (ELit (LString "")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "lib") "flDir")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "removeEntry") (EVar "dir")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))
(DTypeSig false "removeEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntry" ((PVar "dir") (PVar "n")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "n"))) (DoExpr (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EVar "n"))) (EApp (EVar "cleanupTempDir") (EVar "path")) (ELit LUnit)))))))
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
(DFunDef false "sweepRoot" ((PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EVar "startsWith") (ELit (LString "medaka_build_")))) (EVar "names")) (arm (PList) () (ELit LUnit)) (arm (PVar "built") () (EBlock (DoLet false false (PVar "findArgs") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "joinPath") (EVar "root"))) (EVar "built")) (EListLit (ELit (LString "-maxdepth")) (ELit (LString "0")) (ELit (LString "-type")) (ELit (LString "d")) (ELit (LString "-mmin")) (ELit (LString "+360"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "sweepEachStale") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "out"))))) (arm (PCon "Err" PWild) () (ELit LUnit))))))))))
(DTypeSig false "sweepEachStale" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachStale" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachStale" ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "cleanupTempDir") (EVar "d"))) (DoExpr (EApp (EVar "sweepEachStale") (EVar "rest")))))
(DTypeSig false "detectGC" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "detectGC" ((PVar "cc") (PVar "runtimeDir") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "gcPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_PREFIX"))) (ELit (LString "")))) (DoLet false false (PVar "vendored") (EApp (EApp (EVar "joinPath") (EVar "runtimeDir")) (ELit (LString "bdwgc/prefix")))) (DoExpr (EIf (EBinOp "/=" (EVar "gcPrefix") (ELit (LString ""))) (EApp (EVar "detectGCPrefix") (EVar "gcPrefix")) (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "vendored")) (ELit (LString "include/gc.h")))) (EApp (EVar "detectGCPrefix") (EVar "vendored")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--exists")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "cflags") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--cflags")) (ELit (LString "bdw-gc"))))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--variable=libdir")) (ELit (LString "bdw-gc")))))) (DoLet false false (PVar "libs") (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--libs")) (ELit (LString "bdw-gc"))))) (EApp (EApp (EVar "gcStaticLibs") (EVar "archive")) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--static")) (ELit (LString "--libs")) (ELit (LString "bdw-gc")))))))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "words") (EVar "cflags")) (EVar "libs")))))) (arm PWild () (EApp (EApp (EVar "detectGCBrew") (EVar "cc")) (EVar "tmpDir")))))))))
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
(DFunDef false "detectLto" ((PVar "cc")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LTO"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EMatch (EApp (EVar "ccVersion") (EVar "cc")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EApp (EVar "ltoLinker") (EVar "cc")) (EVar "out")) (EVar "None"))) (arm PWild () (EVar "None")))))
(DTypeSig false "ltoLinker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ltoLinker" ((PVar "cc") (PVar "version")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EApp (EVar "Some") (EListLit)) (EIf (EApp (EVar "lldBeside") (EVar "version")) (EApp (EVar "Some") (EVar "lldLinkFlags")) (EApp (EVar "lldFlags") (EVar "cc")))))
(DTypeSig false "lldLinkFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lldLinkFlags" () (EListLit (ELit (LString "-fuse-ld=lld"))))
(DTypeSig false "lldBeside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "lldBeside" ((PVar "version")) (EMatch (EApp (EVar "installedDir") (EVar "version")) (arm (PCon "Some" (PVar "dir")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")))) (EApp (EVar "isSome") (EApp (EVar "findProgram") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "ld.lld")))))) (arm PWild () (EVar "False"))))
(DTypeSig false "lldFlags" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lldFlags" ((PVar "cc")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "-print-prog-name=ld.lld")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "Some") (EVar "lldLinkFlags")) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "plainLinker" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "plainLinker" ((PCon "Some" PWild) PWild) (EListLit))
(DFunDef false "plainLinker" ((PCon "None") (PVar "cc")) (EMatch (EApp (EVar "ccVersion") (EVar "cc")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EApp (EApp (EVar "plainLinkFlags") (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LLD"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EVar "lldBeside") (EVar "out")))) (EVar "onDarwin"))) (arm PWild () (EListLit))))
(DTypeSig false "plainLinkFlags" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Bool"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "plainLinkFlags" ((PVar "kept") (PVar "beside") (PVar "darwin")) (EIf (EBinOp "||" (EBinOp "||" (EVar "kept") (EApp (EVar "not") (EVar "beside"))) (EApp (EVar "darwin") (ELit LUnit))) (EListLit) (EVar "lldLinkFlags")))
(DTypeSig false "ltoCflags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoCflags" ((PCon "None")) (EListLit))
(DFunDef false "ltoCflags" ((PCon "Some" PWild)) (EListLit (ELit (LString "-flto=thin"))))
(DTypeSig false "ltoLinkFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoLinkFlags" ((PCon "None")) (EListLit))
(DFunDef false "ltoLinkFlags" ((PCon "Some" (PVar "linker"))) (EBinOp "::" (ELit (LString "-flto=thin")) (EVar "linker")))
(DTypeSig false "ltoCacheFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ltoCacheFlags" ((PCon "Some" (PCons PWild PWild)) (PVar "cacheDir")) (EIf (EBinOp "||" (EBinOp "==" (EVar "cacheDir") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString ","))) (EVar "cacheDir"))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-Wl,--thinlto-cache-dir=")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinPath") (EVar "cacheDir")) (ELit (LString "thinlto"))))) (ELit (LString ""))) (ELit (LString "-Wl,--thinlto-cache-policy=prune_after=48h:cache_size_bytes=1g")))))
(DFunDef false "ltoCacheFlags" (PWild PWild) (EListLit))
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
(DFunDef false "keepIrOutcome" ((PVar "path") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeOutput") (EVar "path")) (EVar "contents")) (arm (PCon "Ok" PWild) () (ETuple (EApp (EVar "Some") (EVar "path")) (EListLit))) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "None") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "keepIrFailedCode")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not keep IR at ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString "")))) (EVar "None")))))))
(DTypeSig false "nativeIrScope" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nativeIrScope" ((PLit LUnit)) (EBlock (DoLet false false (PVar "object") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoExpr (EIf (EBinOp "/=" (EVar "object") (ELit (LString ""))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the program half only: the prelude's code is in ")) (EApp (EVar "$core.display") (EVar "object"))) (ELit (LString "")))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "1"))) (EApp (EVar "Some") (ELit (LString "the entry's unit only: every other unit was compiled apart (MEDAKA_BUILD_UNITS=1)"))) (EVar "None"))))))
(DTypeSig false "labelledIr" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "labelledIr" ((PCon "None") (PVar "ir")) (EVar "ir"))
(DFunDef false "labelledIr" ((PCon "Some" (PVar "scope")) (PVar "ir")) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\n; ")) (EApp (EVar "$core.display") (EVar "scope"))) (ELit (LString "\n")))) (EVar "ir")))
(DData Public "BuildPaths" () ((variant "BuildPaths" (ConNamed (field "bpRoot" (TyCon "String")) (field "bpMedaka" (TyCon "String")) (field "bpCc" (TyCon "String")) (field "bpInput" (TyCon "String")) (field "bpOut" (TyCon "String"))))) ())
(DData Public "BuildOptions" () ((variant "BuildOptions" (ConNamed (field "boKeepIr" (TyCon "Bool")) (field "boQuietEmit" (TyCon "Bool")) (field "boStamp" (TyCon "Bool")) (field "boExtraRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "boStrictEmit" (TyCon "Bool")) (field "boProfile" (TyCon "BuildProfile")) (field "boRealTarget" (TyApp (TyCon "Option") (TyCon "String"))) (field "boStandIns" (TyApp (TyCon "Option") (TyCon "String"))) (field "boConfine" (TyCon "Bool")) (field "boHostProfile" (TyApp (TyCon "Option") (TyCon "TargetProfile")))))) ())
(DTypeSig true "defaultBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "defaultBuildOptions" () (ERecordCreate "BuildOptions" ((fa "boKeepIr" (EVar "False")) (fa "boQuietEmit" (EVar "False")) (fa "boStamp" (EVar "False")) (fa "boExtraRoots" (EListLit)) (fa "boStrictEmit" (EVar "False")) (fa "boProfile" (EVar "BuildNormal")) (fa "boRealTarget" (EVar "None")) (fa "boStandIns" (EVar "None")) (fa "boConfine" (EVar "False")) (fa "boHostProfile" (EVar "None")))))
(DTypeSig true "probeBuildPaths" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildPaths")))))
(DFunDef false "probeBuildPaths" ((PVar "input") (PVar "out")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka"))))) (fa "bpCc" (EApp (EVar "buildCc") (ELit LUnit))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out")))))))
(DTypeSig true "probeBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "probeBuildOptions" () (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boStrictEmit" (EVar "True")) (fa "boProfile" (EVar "BuildProbe")))))
(DTypeSig true "runBuild" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuild" ((PVar "target") (PVar "paths") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "fault") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EVar "outputPathFault") (EFieldAccess (EVar "paths") "bpInput")) (EFieldAccess (EVar "paths") "bpOut"))) (ELam (PWild) (EApp (EApp (EApp (EVar "keptIrFault") (EVar "target")) (EVar "paths")) (EFieldAccess (EVar "options") "boKeepIr"))))) (DoExpr (EMatch (EVar "fault") (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "sweepStaleTempDirs") (ELit LUnit))) (DoExpr (EMatch (EVar "target") (arm (PCon "TNative") () (EApp (EApp (EApp (EVar "runBuildNative") (EVar "paths")) (EVar "options")) (EVar "frontGate"))) (arm (PCon "TWasm") () (EApp (EApp (EApp (EVar "runBuildWasm") (EVar "paths")) (EVar "options")) (EVar "frontGate")))))))))))
(DTypeSig true "outputPathFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outputPathFault" ((PVar "input") (PVar "out")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "input")) (ELit (LString ".mdk"))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "out")) (EApp (EVar "canonicalOrSelf") (EVar "input"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the program would replace its own source `")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString "`; name another file with `-o`")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "outputFault") (ELit (LString "-o"))) (EVar "out")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "outputFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outputFault" ((PVar "flag") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (ELit (LString ""))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "` is empty; give it the name of a file")))) (EIf (EBinOp "==" (EApp (EVar "isDir") (EVar "out")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: it is a directory; name a file in it with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EBinOp "/=" (EApp (EVar "isDir") (EApp (EVar "dirname") (EVar "out"))) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: there is no directory `"))) (EApp (EVar "$core.display") (EApp (EVar "dirname") (EVar "out")))) (ELit (LString "`; create it, or give `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "` another path")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "out")) (EApp (EVar "fileExists") (EVar "out"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "` is a source file, which the program would replace; name another file with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EApp (EVar "holdsOtherThanBuilt") (EVar "out")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "` exists and is not something `medaka build` made; remove it, or name another file with `"))) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "`")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "linkFault") (EVar "out")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "out")) (EVar "why")))) (arm (PCon "Ok" PWild) () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "holdsOtherThanBuilt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "holdsOtherThanBuilt" ((PVar "out")) (EMatch (EApp (EVar "statFile") (EVar "out")) (arm (PCon "Ok" (PTuple (PVar "size") PWild (PCon "True") PWild)) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "size") (ELit (LInt 0))) (EBinOp "/=" (EApp (EVar "isSymlink") (EVar "out")) (EApp (EVar "Ok") (EVar "True")))))) (EMatch (EApp (EApp (EVar "withReader") (EVar "out")) (ELam ((PVar "r")) (EApp (EApp (EVar "read") (EVar "r")) (ELit (LInt 4))))) (arm (PCon "Ok" (PVar "head")) () (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EMethodRef "toList") (EApp (EVar "toArray") (EVar "head")))) (EVar "builtHeads")))) (arm (PCon "Err" PWild) () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "builtHeads" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "builtHeads" () (EListLit (EListLit (ELit (LInt 127)) (ELit (LInt 69)) (ELit (LInt 76)) (ELit (LInt 70))) (EListLit (ELit (LInt 207)) (ELit (LInt 250)) (ELit (LInt 237)) (ELit (LInt 254))) (EListLit (ELit (LInt 202)) (ELit (LInt 254)) (ELit (LInt 186)) (ELit (LInt 190))) (EListLit (ELit (LInt 0)) (ELit (LInt 97)) (ELit (LInt 115)) (ELit (LInt 109))) (EListLit (ELit (LInt 66)) (ELit (LInt 67)) (ELit (LInt 192)) (ELit (LInt 222))) (EListLit (ELit (LInt 222)) (ELit (LInt 192)) (ELit (LInt 23)) (ELit (LInt 11)))))
(DTypeSig false "keptIrFault" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "keptIrFault" ((PVar "target") (PVar "paths") (PVar "keepIr")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "keptIrPath") (EVar "target")) (EFieldAccess (EVar "paths") "bpOut"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "effectiveKeepIr") (EVar "keepIr")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "kept")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "paths") "bpInput")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the kept IR would replace the source `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpInput"))) (ELit (LString "`; name another file with `-o`")))) (EVar "None")))))
(DTypeSig false "keptIrPath" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "keptIrPath" ((PCon "TNative") (PVar "out")) (EBinOp "++" (EVar "out") (ELit (LString ".ll"))))
(DFunDef false "keptIrPath" ((PCon "TWasm") (PVar "out")) (EBinOp "++" (EVar "out") (ELit (LString ".wat"))))
(DTypeSig false "runBuildNative" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNative" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EApp (EApp (EApp (EVar "runBuildNativeIn") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "withBuildScratch" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withBuildScratch" ((PVar "build")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the build: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EVar "build") (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
(DTypeSig false "runBuildNativeIn" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildNativeIn" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "asked") (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EVar "options") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EVar "options") "boQuietEmit")) (fa "boStamp" (EFieldAccess (EVar "options") "boStamp")) (fa "boConfine" (EFieldAccess (EVar "options") "boConfine"))))) (DoLet false false (PVar "builder") (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "builderBuildEnv")) (ELit (LString ""))) (ELit (LString "1"))) (EApp (EApp (EApp (EVar "builderOf") (EVar "paths")) (EVar "asked")) (EApp (EVar "Some") (EFieldAccess (EVar "paths") "bpInput"))) (EVar "None"))) (DoExpr (EMatch (EVar "builder") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "asked")) (EVar "frontGate")) (EVar "None"))) (arm (PCon "Some" (PVar "probe")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "asked")) (EVar "frontGate")) (EApp (EVar "Some") (EVar "probe"))) (arm (PCon "Ok" (PVar "report")) () (EApp (EVar "Ok") (EVar "report"))) (arm (PCon "Err" (PVar "report")) () (EBlock (DoLet false false (PVar "why") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "lines") (EFieldAccess (EVar "report") "status"))))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: the builder did not build ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpInput"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); this compiler's own emitter builds it"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "asked")) (EVar "frontGate")) (EVar "None")))))))))))
(DTypeSig false "probeClang" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeClang" ((PVar "cc")) (EMatch (EApp (EVar "ccVersion") (EVar "cc")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ELit LUnit))) (arm PWild () (EVar "None"))))
(DTypeSig false "clangMissingError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangMissingError" ((PVar "cc")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install the Xcode Command Line Tools with `xcode-select --install`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install it with `apt install clang`")))))
(DTypeSig true "runBuildNativeRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNativeRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EVar "underNoProfile") (ELam (PWild) (EMatch (EApp (EApp (EVar "builderProbe") (EVar "paths")) (EVar "options")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None")) (EVar "None"))) (arm (PCon "Some" (PVar "probe")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None")) (EApp (EVar "Some") (EVar "probe"))) (arm (PCon "Ok" (PVar "report")) () (EApp (EVar "Ok") (EVar "report"))) (arm (PCon "Err" (PVar "report")) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "paths") "bpInput")) (EApp (EVar "probeTarget") (EVar "options")))) (DoLet false false (PVar "why") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "lines") (EFieldAccess (EVar "report") "status"))))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: the builder did not build the probe of ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); this compiler's own emitter builds it"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None")) (EVar "None")))))))))))
(DData Private "BuilderProbe" () ((variant "BuilderProbe" (ConNamed (field "bbEmitter" (TyCon "String")) (field "bbEnv" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "builderEnvFile" (TyCon "String"))
(DFunDef false "builderEnvFile" () (ELit (LString "probe.env")))
(DTypeSig false "builderProbeEnv" (TyCon "String"))
(DFunDef false "builderProbeEnv" () (ELit (LString "MEDAKA_TEST_BUILDER")))
(DTypeSig false "builderBuildEnv" (TyCon "String"))
(DFunDef false "builderBuildEnv" () (ELit (LString "MEDAKA_BUILD_BUILDER")))
(DTypeSig false "builderProbe" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuilderProbe"))))))
(DFunDef false "builderProbe" ((PVar "paths") (PVar "options")) (EApp (EApp (EApp (EVar "builderOf") (EVar "paths")) (EVar "options")) (EApp (EVar "probeTarget") (EVar "options"))))
(DTypeSig false "builderOf" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "BuilderProbe")))))))
(DFunDef false "builderOf" ((PVar "paths") (PVar "options") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString ".medaka")))) (ELit (LString "builder")))) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka_emitter")))) (DoLet false false (PVar "chosen") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (ELit (LString ""))) (ELit (LString ""))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "builderProbeEnv")) (ELit (LString ""))) (ELit (LString "0")))) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "/=" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString "")))) (EFieldAccess (EVar "options") "boKeepIr"))) (DoExpr (EIf (EBinOp "||" (EVar "chosen") (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "emitter")))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EVar "target")) (ELam ((PVar "real")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "findProjectRoot") (EApp (EApp (EVar "entryDirOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (EVar "real")))) (ELam ((PVar "project")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "manifestSiteRoot") (EVar "project")) (arm (PCon "Ok" (PCon "Some" (PVar "rel"))) () (EApp (EVar "Some") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "project")) (EVar "rel"))))) (arm PWild () (EVar "None")))) (ELam ((PVar "base")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "builderEnvFile"))))) (ELam ((PVar "text")) (ELet false (PVar "set") (EApp (EApp (EMethodRef "filter") (EVar "isBuilderSetting")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\n"))) (EVar "text"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "base") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "set")))) (EApp (EVar "Some") (ERecordCreate "BuilderProbe" ((fa "bbEmitter" (EVar "emitter")) (fa "bbEnv" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "-u")) (EVar "targetProfileEnv") (ELit (LString "-u")) (EVar "preludeCompilerEnv") (ELit (LString "MEDAKA_STRICT="))) (EVar "set")) (EListLit (ELit (LString "MEDAKA_UNIT_JOBS=1")))))))) (EVar "None")))))))))))))))
(DTypeSig false "probeTarget" (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "probeTarget" ((PVar "options")) (EMatch (ETuple (EFieldAccess (EVar "options") "boRealTarget") (EFieldAccess (EVar "options") "boStandIns")) (arm (PTuple (PCon "Some" (PVar "real")) PWild) () (EApp (EVar "Some") (EVar "real"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "rowsFile"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "rowsFile")))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "toOption") (EApp (EVar "standInRows") (EVar "text")))) (ELam ((PVar "rows")) (EMatch (EApp (EVar "omKeys") (EVar "rows")) (arm (PCons (PVar "copy") PWild) () (EApp (EApp (EVar "omLookup") (EVar "copy")) (EVar "rows"))) (arm (PList) () (EVar "None")))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "None"))))
(DTypeSig false "isBuilderSetting" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBuilderSetting" ((PVar "line")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PTuple (PVar "name") PWild)) () (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "MEDAKA_"))) (EVar "name")) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "_"))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))))) (EApp (EVar "chars") (EVar "name"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "underNoProfile" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "underNoProfile" ((PVar "build")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "selectedProfile"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PVar "res") (EApp (EVar "build") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "held"))) (DoExpr (EVar "res"))))
(DTypeSig false "runBuildNativeRootsGo" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyApp (TyCon "Option") (TyCon "BuilderProbe")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "runBuildNativeRootsGo" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate") (PVar "builder")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "cc") (EFieldAccess (EVar "paths") "bpCc")) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputHome") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "inputAbs"))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "inputAbs")) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.ll")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "emitter2") (EMatch (EVar "builder") (arm (PCon "Some" (PVar "probe")) () (EFieldAccess (EVar "probe") "bbEmitter")) (arm (PCon "None") () (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EFieldAccess (EVar "paths") "bpMedaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg1") (PVar "emitArgs1")) (EIf (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString ""))) (ETuple (EVar "emitProg0") (EVar "emitArgs0")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "program"))) (EVar "emitProg0")) (EVar "emitArgs0")))) (DoLet false false (PTuple (PVar "emitProg2") (PVar "emitArgs2")) (EIf (EFieldAccess (EVar "options") "boStrictEmit") (EApp (EApp (EVar "withStrictEmit") (EVar "emitProg1")) (EVar "emitArgs1")) (ETuple (EVar "emitProg1") (EVar "emitArgs1")))) (DoLet false false (PTuple (PVar "emitProg3") (PVar "emitArgs3")) (EIf (EBinOp "&&" (EVar "useNative") (EApp (EVar "isNone") (EVar "builder"))) (EApp (EApp (EVar "withPreludeCompiler") (EVar "emitProg2")) (EVar "emitArgs2")) (ETuple (EVar "emitProg2") (EVar "emitArgs2")))) (DoLet false false (PTuple (PVar "emitProg4") (PVar "emitArgs4")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EVar "builder")) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString "")))) (EApp (EApp (EApp (EVar "withUnitEmit") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "units")))) (EVar "emitProg3")) (EVar "emitArgs3")) (ETuple (EVar "emitProg3") (EVar "emitArgs3")))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EMatch (EVar "builder") (arm (PCon "Some" (PVar "probe")) () (ETuple (ELit (LString "env")) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "probe") "bbEnv") (EListLit (EVar "emitProg4"))) (EVar "emitArgs4")))) (arm (PCon "None") () (ETuple (EVar "emitProg4") (EVar "emitArgs4"))))) (DoLet false false (PVar "place") (ERecordCreate "EntryPlace" ((fa "epStdlibDir" (EVar "stdlibDir")) (fa "epInput" (EVar "inputAbs")) (fa "epHome" (EVar "inputHome"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "linkInputsOf") (EVar "frontGate")) (EVar "paths")) (EVar "tmpDir")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "buildErr") (EVar "status"))) (arm (PCon "Ok" (PTuple (PVar "projRoot") (PVar "plan"))) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EIf (EFieldAccess (EVar "options") "boQuietEmit") (EListLit) (EFieldAccess (EVar "plan") "lpNotes")))) (DoLet false false (PVar "planNotes") (EIf (EFieldAccess (EVar "options") "boQuietEmit") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WFfiLibDirUnused")) (EVar "n")) (EVar "None")))) (EFieldAccess (EVar "plan") "lpNotes")) (EListLit))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "tEmit0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitRes") (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (EVar "options")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs"))) (DoLet false false (PVar "tEmit1") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit-ir"))) (EBinOp "-" (EVar "tEmit1") (EVar "tEmit0"))) (EVar "inputAbs"))) (DoExpr (EApp (EApp (EVar "withPlanNotes") (EVar "planNotes")) (EMatch (EVar "emitRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EIf (EApp (EVar "isNone") (EApp (EVar "probeClang") (EVar "cc"))) (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc"))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EBinOp "++" (EVar "programModuleName") (EVar "ir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "clangLink") (ERecordCreate "LinkJob" ((fa "ljCc" (EVar "cc")) (fa "ljRtC" (EVar "rtC")) (fa "ljLlPath" (EVar "llPath")) (fa "ljOut" (EVar "outPath")) (fa "ljInput" (EVar "inputAbs")) (fa "ljTmpDir" (EVar "tmpDir")) (fa "ljProfile" (EFieldAccess (EVar "options") "boProfile")) (fa "ljEmitAgain" (ELam (PWild) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (EVar "options")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (EVar "projRoot")) (EFieldAccess (EVar "plan") "lpLibs")) (EFieldAccess (EVar "options") "boStamp"))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EApp (EApp (EVar "keptIrPath") (EVar "TNative")) (EVar "outPath"))) (EApp (EApp (EVar "labelledIr") (EApp (EVar "nativeIrScope") (ELit LUnit))) (EVar "ir"))) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EVar "withIrScope") (EApp (EVar "nativeIrScope") (ELit LUnit))) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))))))))
(DData Private "EntryPlace" () ((variant "EntryPlace" (ConNamed (field "epStdlibDir" (TyCon "String")) (field "epInput" (TyCon "String")) (field "epHome" (TyCon "String"))))) ())
(DTypeSig false "judgedFirst" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "EntryPlace") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PackageGraph")))))))
(DFunDef false "judgedFirst" ((PCon "None") PWild) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "judgedFirst" ((PCon "Some" (PVar "ask")) (PVar "place")) (EMatch (EApp (EApp (EVar "targetGraph") (EFieldAccess (EVar "place") "epStdlibDir")) (EFieldAccess (EVar "place") "epInput")) (arm (PCon "Err" (PVar "fault")) () (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Err") (EVar "fault")))) (arm (PCon "Ok" (PVar "g")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "g"))))))
(DTypeSig false "targetGraph" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageGraph"))))))
(DFunDef false "targetGraph" ((PVar "stdlibDir") (PVar "input")) (EMatch (EApp (EApp (EVar "packageGraphOfTyped") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "input"))) (EVar "input")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "loadErrorMessage") (EVar "fault")))) (arm (PCon "Ok" (PTuple PWild (PVar "g"))) () (EApp (EVar "Ok") (EVar "g")))))
(DTypeSig true "linkedLibraries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ForeignLib")))))))
(DFunDef false "linkedLibraries" ((PVar "stdlibDir") (PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "targetGraph") (EVar "stdlibDir")) (EVar "input"))) (ELam ((PVar "g")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planOfGraph") (ELit (LString ""))) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "plan")) () (EApp (EVar "Ok") (EFieldAccess (EVar "plan") "lpLibs")))))))))
(DTypeSig false "linkInputsOf" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "EntryPlace") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))))
(DFunDef false "linkInputsOf" ((PCon "None") PWild PWild (PVar "place")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "targetGraph") (EFieldAccess (EVar "place") "epStdlibDir")) (EFieldAccess (EVar "place") "epInput"))) (ELam ((PVar "g")) (EApp (EApp (EVar "planOfGraph") (EFieldAccess (EVar "place") "epHome")) (EVar "g")))))
(DFunDef false "linkInputsOf" ((PVar "frontGate") (PVar "paths") (PVar "tmpDir") (PVar "place")) (EMatch (EApp (EApp (EVar "judgedFirst") (EVar "frontGate")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "Err") (EVar "status"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (ETuple (EFieldAccess (EVar "place") "epHome") (EVar "emptyLinkPlan")))) (arm (PCon "Ok" (PCon "Some" (PVar "g"))) () (EApp (EApp (EVar "judgedPlanOf") (EApp (EApp (EApp (EVar "PlanSite") (EFieldAccess (EVar "paths") "bpCc")) (EVar "tmpDir")) (EFieldAccess (EVar "place") "epHome"))) (EVar "g")))))
(DTypeSig false "planOfGraph" (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "planOfGraph" ((PVar "home") (PVar "g")) (EBlock (DoLet false false (PVar "root") (EMatch (EApp (EVar "graphPackages") (EVar "g")) (arm (PCons (PVar "r") PWild) () (EVar "r")) (arm (PList) () (EVar "home")))) (DoExpr (EMatch (EApp (EVar "linkPlanOf") (EVar "g")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "plan")) () (EApp (EVar "Ok") (ETuple (EVar "root") (EVar "plan"))))))))
(DData Private "PlanSite" () ((variant "PlanSite" (ConNamed (field "psCc" (TyCon "String")) (field "psTmpDir" (TyCon "String")) (field "psHome" (TyCon "String"))))) ())
(DTypeSig false "judgedPlanOf" (TyFun (TyCon "PlanSite") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LinkPlan")))))))
(DFunDef false "judgedPlanOf" ((PVar "site") (PVar "g")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planOfGraph") (EFieldAccess (EVar "site") "psHome")) (EVar "g"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "root") (PVar "plan")) () (ELet false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "plan") "lpLibs"))) (EApp (EVar "isNone") (EApp (EVar "probeClang") (EFieldAccess (EVar "site") "psCc")))) (EApp (EVar "Err") (EApp (EVar "clangMissingError") (EFieldAccess (EVar "site") "psCc"))) (EMatch (EApp (EApp (EApp (EApp (EVar "foreignLibErr") (EFieldAccess (EVar "site") "psCc")) (EFieldAccess (EVar "site") "psTmpDir")) (EVar "manifest")) (EFieldAccess (EVar "plan") "lpLibs")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "Ok") (ETuple (EVar "root") (EVar "plan"))))))))))))
(DTypeSig false "runBuildWasm" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasm" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EApp (EApp (EApp (EVar "runBuildWasmIn") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "frontGate")))))
(DTypeSig false "runBuildWasmIn" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildWasmIn" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EApp (EApp (EApp (EApp (EVar "runBuildWasmRootsGo") (EVar "paths")) (EVar "tmpDir")) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EVar "options") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EVar "options") "boQuietEmit"))))) (EVar "frontGate")))
(DTypeSig true "runBuildWasmRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasmRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EVar "underNoProfile") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "runBuildWasmRootsGo") (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (EVar "None")))))
(DTypeSig false "runBuildWasmRootsGo" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuildWasmRootsGo" ((PVar "paths") (PVar "tmpDir") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "inputAbs")) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "watPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.wat")))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "wasmEmitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "edgeOutErr") (EApp (EVar "edgeOutPathError") (EVar "outPath"))) (DoLet false false (PVar "place") (ERecordCreate "EntryPlace" ((fa "epStdlibDir" (EVar "stdlibDir")) (fa "epInput" (EVar "inputAbs")) (fa "epHome" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "inputAbs")))))) (DoLet false false (PVar "early") (EMatch (EApp (EApp (EVar "judgedFirst") (EVar "frontGate")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "Some") (EVar "status"))) (arm (PCon "Ok" PWild) () (EVar "edgeOutErr")))) (DoExpr (EMatch (EVar "early") (arm (PCon "Some" (PVar "status")) () (EApp (EVar "buildErr") (EVar "status"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "wasmEmitter") (ELit (LString ""))) (EApp (EVar "buildErr") (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "wasmEmitterUnset") (ELit (LString "--target wasm"))))) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "wasmEmitter"))) (EApp (EVar "buildErr") (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "wasmEmitterMissing") (EVar "wasmEmitter")))) (EMatch (EApp (EVar "probeWasmTools") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm-tools not found on PATH; ")) (EApp (EVar "$core.display") (EVar "wasmToolsRemedy"))) (ELit (LString ""))))) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EIf (EFieldAccess (EVar "options") "boStrictEmit") (EApp (EApp (EVar "withStrictEmit") (EVar "wasmEmitter")) (EVar "emitArgsBase")) (ETuple (EVar "wasmEmitter") (EVar "emitArgsBase")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "frontGate")) (EVar "options")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the wasm emitter `")) (EApp (EVar "$core.display") (EVar "wasmEmitter"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "watRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "wat") (EApp (EVar "stripTrailingUnit") (EVar "watRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "wat")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter produced empty WAT for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "watPath")) (EVar "wat")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "WAT"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EMatch (EApp (EApp (EVar "writeEdgeLoader") (EVar "root")) (EVar "outPath")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "r")))))) (EApp (EApp (EApp (EVar "wasmAssemble") (EVar "watPath")) (EVar "outPath")) (EVar "inputAbs")))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EApp (EApp (EVar "keptIrPath") (EVar "TWasm")) (EVar "outPath"))) (EVar "wat")) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))))))))
(DTypeSig false "dropTrailingNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingNewline" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "forwardEmitterStderr" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "forwardEmitterStderr" ((PVar "quiet") (PVar "err")) (EIf (EBinOp "||" (EVar "quiet") (EBinOp "==" (EApp (EVar "stringLength") (EVar "err")) (ELit (LInt 0)))) (ELit LUnit) (EApp (EVar "ePutStr") (EVar "err"))))
(DTypeSig false "probeWasmTools" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeWasmTools" (PWild) (EIf (EApp (EVar "toolReachable") (ELit (LString "wasm-tools"))) (EApp (EVar "Some") (ELit LUnit)) (EVar "None")))
(DTypeSig true "toolReachable" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "toolReachable" ((PVar "tool")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "tool")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "wasmEmitterUnset" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmEmitterUnset" ((PVar "verb")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"))))
(DTypeSig true "wasmEmitterMissing" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmEmitterMissing" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_WASM_EMITTER points to a missing binary: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "; build it with `sh test/wasm/build_wasm_oracle.sh`"))))
(DTypeSig true "wasmToolsRemedy" (TyCon "String"))
(DFunDef false "wasmToolsRemedy" () (ELit (LString "install it with `cargo install wasm-tools`")))
(DTypeSig false "wasmAssemble" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "wasmAssemble" ((PVar "watPath") (PVar "outPath") (PVar "inputAbs")) (EApp (EApp (EApp (EVar "finishedAt") (EApp (EVar "dirOf") (EVar "watPath"))) (EVar "outPath")) (ELam ((PVar "made")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: assembling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "parse")) (EVar "watPath") (ELit (LString "-o")) (EVar "made"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: validating ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "validate")) (ELit (LString "--features=all")) (EVar "made"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: stripping ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "strip")) (ELit (LString "--all")) (EVar "made") (ELit (LString "-o")) (EVar "made"))))) (ELam (PWild) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))
(DTypeSig false "finishedAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "finishedAt" ((PVar "tmpDir") (PVar "outPath") (PVar "make")) (EBlock (DoLet false false (PVar "made") (EIf (EApp (EVar "isSpecial") (EVar "outPath")) (EApp (EVar "Ok") (EVar "outPath")) (EApp (EApp (EVar "stagedName") (EVar "tmpDir")) (EVar "outPath")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "couldNotWrite") (EVar "outPath"))) (EVar "made"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "make") (EVar "path"))) (ELam ((PVar "status")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "path") (EVar "outPath")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "mapErr") (EApp (EVar "couldNotWrite") (EVar "outPath"))) (EApp (EApp (EVar "placeFile") (EVar "path")) (EVar "outPath"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EVar "status"))))))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "Ok" (PVar "status")) () (EApp (EVar "buildOk") (EVar "status")))))))
(DTypeSig false "stagedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "stagedName" ((PVar "tmpDir") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "createDirIn") (EVar "tmpDir")))) (ELam ((PVar "dir")) (EApp (EVar "Ok") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseOf") (EVar "outPath")))))))
(DTypeSig false "isSpecial" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isSpecial" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDirectory") (PVar "isFile") PWild)) () (EApp (EVar "not") (EBinOp "||" (EVar "isDirectory") (EVar "isFile")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "edgeOutPathError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutPathError" ((PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (ELit (LString "")))) (EVar "None") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EVar "edgeOutNameError") (EVar "p")) (EVar "outPath"))) (ELam (PWild) (EApp (EApp (EVar "findMap") (EApp (EVar "edgeTaken") (EVar "p"))) (EApp (EVar "edgeFiles") (EVar "outPath")))))))))
(DTypeSig false "edgeFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "edgeFiles" ((PVar "outPath")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "chopExt") (EVar "outPath"))) (DoExpr (EListLit (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".mjs"))) (EVar "isEdgeLoader")) (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".bytes.mjs"))) (EVar "isEdgeLoader")) (ETuple (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "outPath"))) (ELit (LString "medaka_host.mjs"))) (EApp (EVar "startsWith") (ELit (LString "// medaka_host.mjs "))))))))
(DTypeSig false "edgeTaken" (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "edgeTaken" ((PVar "p") (PTuple (PVar "path") (PVar "written"))) (EBlock (DoLet false false (PVar "own") (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "written") (EVar "text"))) (arm (PCon "Err" PWild) () (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))))) (DoExpr (EIf (EBinOp "||" (EVar "own") (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True")))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader to `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`, which is a file no build wrote; move it, or choose another `-o` name"))))))))
(DTypeSig false "edgeOutNameError" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutNameError" ((PVar "p") (PVar "outPath")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "outPath")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".wasm"))) (EVar "outPath"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader beside the wasm and needs `-o` to end in `.wasm`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "stem") (ELit (LString "medaka_host"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".bytes"))) (EVar "stem"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mjs` and `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".bytes.mjs` beside the wasm, which would collide with the host module copy or the other loader form; choose a `-o` name other than `medaka_host` or one ending in `.bytes`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EVar "None"))))))
(DTypeSig false "writeEdgeLoader" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writeEdgeLoader" ((PVar "root") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeTexts") (EVar "p")) (EApp (EVar "baseOf") (EVar "outPath")))) (ELam ((PVar "texts")) (EApp (EApp (EApp (EApp (EVar "writeEdgeFiles") (EVar "root")) (EVar "outPath")) (EVar "p")) (EVar "texts")))))))
(DTypeSig false "edgeTexts" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "edgeTexts" ((PVar "p") (PVar "wasmFile")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (EVar "wasmFile"))) (ELam ((PVar "sourceForm")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "sourceForm") (EVar "b")))) (EApp (EApp (EVar "edgeBytesLoader") (EVar "p")) (EVar "wasmFile"))))))
(DTypeSig false "writeEdgeFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "writeEdgeFiles" ((PVar "root") (PVar "outPath") (PVar "_p") (PTuple (PVar "sourceForm") (PVar "bytesForm"))) (EBlock (DoLet false false (PVar "hostSrc") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "playground/medaka_host.mjs")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "hostSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the wasm host module at `")) (EApp (EVar "$core.display") (EVar "hostSrc"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "hostSrc")) (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "host")) () (EApp (EVar "firstWriteError") (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "edgeFiles") (EVar "outPath")))) (EListLit (EVar "sourceForm") (EVar "bytesForm") (EVar "host")))))))))
(DTypeSig false "linkFault" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "linkFault" ((PVar "path")) (EMatch (EApp (EVar "isSymlink") (EVar "path")) (arm (PCon "Ok" (PCon "True")) () (EIf (EApp (EVar "keptBySystem") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path")))) (EApp (EVar "Err") (ELit (LString "it is a symbolic link the system keeps, which a build neither writes through nor removes; name a file"))) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "False") PWild)) () (EApp (EVar "Err") (ELit (LString "it is a symbolic link to something other than a file, and a build writes through no link")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "keptBySystem" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "keptBySystem" ((PVar "holder")) (EApp (EApp (EDictApp "any") (ELam ((PVar "root")) (EBinOp "||" (EBinOp "==" (EVar "holder") (EVar "root")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (EVar "holder"))))) (EListLit (ELit (LString "/dev")) (ELit (LString "/proc")))))
(DTypeSig false "writeOutput" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeOutput" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "linkFault") (EVar "path"))) (ELam (PWild) (EIf (EApp (EVar "isSpecial") (EVar "path")) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")) (EApp (EApp (EVar "mapErr") (EVar "snd")) (EApp (EVar "placeTexts") (EListLit (ETuple (EVar "path") (EVar "text")))))))))
(DTypeSig false "couldNotWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "couldNotWrite" ((PVar "what") (PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not write ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "what")) (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "firstWriteError" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstWriteError" ((PList)) (EVar "None"))
(DFunDef false "firstWriteError" ((PCons (PTuple (PVar "path") (PVar "text")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "writeOutput") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "firstWriteError") (EVar "rest")))))
(DTypeSig false "clangOptFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangOptFlag" ((PLit LUnit)) (EBlock (DoLet false false (PVar "optFlagRaw") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_CLANG_OPT"))) (ELit (LString "-O2")))) (DoExpr (EIf (EBinOp "==" (EVar "optFlagRaw") (ELit (LString ""))) (ELit (LString "-O2")) (EVar "optFlagRaw")))))
(DData Public "BuildProfile" () ((variant "BuildNormal" (ConPos)) (variant "BuildProbe" (ConPos))) ())
(DTypeSig false "profileClang" (TyFun (TyCon "BuildProfile") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "profileClang" ((PCon "BuildNormal") (PVar "normalOpt") PWild) (ETuple (EVar "normalOpt") (EVar "True")))
(DFunDef false "profileClang" ((PCon "BuildProbe") PWild (PVar "probeOpt")) (EIf (EBinOp "||" (EBinOp "==" (EVar "probeOpt") (ELit (LString ""))) (EBinOp "==" (EVar "probeOpt") (ELit (LString "-O0")))) (ETuple (ELit (LString "-O0")) (EVar "False")) (ETuple (EVar "probeOpt") (EVar "True"))))
(DTypeSig false "resolveProfile" (TyFun (TyCon "BuildProfile") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool")))))
(DFunDef false "resolveProfile" ((PVar "profile")) (EApp (EApp (EApp (EVar "profileClang") (EVar "profile")) (EApp (EVar "clangOptFlag") (ELit LUnit))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_CLANG_OPT"))) (ELit (LString "")))))
(DData Private "LinkJob" () ((variant "LinkJob" (ConNamed (field "ljCc" (TyCon "String")) (field "ljRtC" (TyCon "String")) (field "ljLlPath" (TyCon "String")) (field "ljOut" (TyCon "String")) (field "ljInput" (TyCon "String")) (field "ljTmpDir" (TyCon "String")) (field "ljProfile" (TyCon "BuildProfile")) (field "ljEmitAgain" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))))) ())
(DTypeSig false "clangLink" (TyFun (TyCon "LinkJob") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "clangLink" ((PVar "job") (PVar "projRoot") (PVar "libs") (PVar "stampBuild")) (EMatch (EApp (EApp (EApp (EApp (EVar "provenanceObject") (EVar "stampBuild")) (EFieldAccess (EVar "job") "ljCc")) (EFieldAccess (EVar "job") "ljTmpDir")) (EVar "projRoot")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "Ok" (PVar "provObj")) () (EApp (EApp (EApp (EVar "clangLinkGo") (EVar "job")) (EApp (EVar "libLinkFlags") (EVar "libs"))) (EVar "provObj")))))
(DTypeSig false "libLinkFlags" (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "libLinkFlags" ((PList)) (EListLit))
(DFunDef false "libLinkFlags" ((PCons (PVar "lib") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flDir"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "-l")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "libLinkFlags") (EVar "rest"))))))
(DTypeSig false "foreignLibErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "foreignLibErr" (PWild PWild PWild (PList)) (EVar "None"))
(DFunDef false "foreignLibErr" ((PVar "cc") (PVar "tmpDir") (PVar "rootManifest") (PVar "libs")) (EBlock (DoLet false false (PVar "probeC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ffi_lib_probe.c")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probeC")) (ELit (LString "int main(void) { return 0; }\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the foreign-library probe source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "foreignLibErrGo") (EVar "cc")) (EVar "tmpDir")) (EVar "rootManifest")) (EVar "probeC")) (EVar "libs")))))))
(DTypeSig false "foreignLibErrGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "foreignLibErrGo" ((PVar "cc") (PVar "tmpDir") (PVar "rootManifest") (PVar "probeC") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "lib") (PVar "rest"))) (EBlock (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ffi_lib_probe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EBinOp "++" (EListLit (EVar "probeC") (ELit (LString "-o")) (EVar "probeOut")) (EApp (EVar "libLinkFlags") (EListLit (EVar "lib"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " to check the foreign library `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EApp (EVar "Some") (EApp (EApp (EVar "missingLibMsg") (EVar "rootManifest")) (EVar "lib")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "missingLibMsg" (TyFun (TyCon "String") (TyFun (TyCon "ForeignLib") (TyCon "String"))))
(DFunDef false "missingLibMsg" ((PVar "rootManifest") (PVar "lib")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "lib") "flName")) (DoLet false false (PVar "searched") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flDir") (ELit (LString ""))) (ELit (LString "the linker's default search path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flDir"))) (ELit (LString " or on the linker's default search path"))))) (DoLet false false (PVar "pointAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "point the key `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "rootManifest"))) (ELit (LString " at the directory holding it, such as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (ELit (LString "vendor/lib"))))) (ELit (LString "`")))) (DoLet false false (PVar "declaredAt") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it is declared at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "flLine")))) (ELit (LString "")))) (DoLet false false (PVar "fix") (EIf (EBinOp "==" (EFieldAccess (EVar "lib") "flManifest") (EVar "rootManifest")) (EVar "pointAt") (EMatch (EFieldAccess (EVar "lib") "flRemedy") (arm (PCon "NoRemedy") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "pointAt"))) (ELit (LString "")))) (arm (PCon "CacheEntry") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString ", a package in the package cache, whose directory is not yours to point into; "))) (EApp (EVar "$core.display") (EVar "pointAt"))) (ELit (LString "")))) (arm (PCon "WriteDir" (PVar "dir")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "declaredAt"))) (ELit (LString ", whose directory is not searched; write `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "keyValueLine") (EVar "name")) (EVar "dir")))) (ELit (LString "` under [foreign-libraries] in "))) (EApp (EVar "$core.display") (EVar "rootManifest"))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error [")) (EApp (EVar "$core.display") (EVar "BFfiLibNotFound"))) (ELit (LString "]: foreign library `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` not found in "))) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "alsoClause")) (EFieldAccess (EVar "lib") "flAlso"))))) (ELit (LString ""))))))
(DTypeSig false "alsoClause" (TyFun (TyCon "OtherLine") (TyCon "String")))
(DFunDef false "alsoClause" ((PVar "o")) (EBlock (DoLet false false (PVar "dir") (EMatch (EFieldAccess (EVar "o") "olDir") (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "d")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (`")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "`)")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; it is also declared at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "o") "olManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "o") "olLine")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))))))
(DTypeSig false "provenanceObject" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "provenanceObject" ((PCon "False") PWild PWild PWild) (EApp (EVar "Ok") (ELit (LString ""))))
(DFunDef false "provenanceObject" ((PCon "True") (PVar "cc") (PVar "tmpDir") (PVar "projRoot")) (EBlock (DoLet false false (PVar "provC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.c")))) (DoLet false false (PVar "provO") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.o")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "provC")) (EApp (EVar "provenanceSource") (EVar "projRoot"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the build-provenance source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "clangOptFlag") (ELit LUnit)) (ELit (LString "-c"))) (EVar "gcSectionsCflags")) (EListLit (EVar "provC") (ELit (LString "-o")) (EVar "provO")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling the build-provenance stamp failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "provO")))))))))))
(DTypeSig false "provenanceSource" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "provenanceSource" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "fingerprint") (EApp (EVar "stampSafe") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (DoLet false false (PVar "commit") (EApp (EVar "stampSafe") (EApp (EVar "stampCommit") (EVar "projRoot")))) (DoLet false false (PVar "date") (EApp (EVar "stampSafe") (EApp (EVar "stampDate") (ELit LUnit)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "const char mdk_build_fingerprint_str[] = \"")) (EVar "fingerprint") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_commit_str[] = \"")) (EVar "commit") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_date_str[] = \"")) (EVar "date") (ELit (LString "\";\n")))))))
(DTypeSig false "stampSafe" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stampSafe" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "s")) (EApp (EApp (EVar "contains") (ELit (LString "\\"))) (EVar "s"))) (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "s"))) (ELit (LString "")) (EVar "s")))
(DTypeSig false "stampCommit" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampCommit" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "rev-parse")) (ELit (LString "--short")) (ELit (LString "HEAD"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "short") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "short") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "short") (EApp (EVar "stampDirtySuffix") (EVar "projRoot"))))))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "stampDirtySuffix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDirtySuffix" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "status")) (ELit (LString "--porcelain"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString ""))) (ELit (LString "")) (ELit (LString "-dirty")))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "stampDate" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDate" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "date"))) (EListLit (ELit (LString "-u")) (ELit (LString "+%Y-%m-%d")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm PWild () (ELit (LString "")))))
(DTypeSig true "objCacheDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "objCacheDir" (PWild) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))))
(DTypeSig false "rtObjCacheKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "rtObjCacheKey" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags")) (EBlock (DoLet false false (PVar "flags") (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "rtCflags"))) (DoLet false false (PVar "version") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "ccVersionText") (EVar "cc")))) (DoExpr (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "runtimeDigest") (EApp (EMethodRef "debug") (ETuple (EVar "cc") (EVar "version") (EVar "flags")))) (EApp (EVar "dirOf") (EVar "rtC"))) (EListLit (EApp (EVar "baseOf") (EVar "rtC"))))))))
(DTypeSig false "cachedRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "cachedRtObj" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "rtObjCacheKey") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "rtCflags"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "objPath") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "rt-")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".o"))))) (DoLet false false (PVar "hit") (EApp (EVar "cachedWhole") (EVar "objPath"))) (DoExpr (EIf (EVar "hit") (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"))) (EApp (EVar "touchEach") (EListLit (EVar "objPath") (EApp (EVar "cachedDigestPath") (EVar "objPath")))))) (DoExpr (EVar "objPath"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "populateRtObj") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EVar "rtCflags")) (EVar "dir")) (EVar "objPath"))))))))))))
(DTypeSig false "populateRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))))
(DFunDef false "populateRtObj" ((PVar "cc") (PVar "rtC") (PVar "optFlag") (PVar "rtCflags") (PVar "dir") (PVar "objPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rtobj_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "tOut") PWild)) () (EBlock (DoLet false false (PVar "tmpObj") (EApp (EVar "trimAscii") (EVar "tOut"))) (DoExpr (EIf (EBinOp "==" (EVar "tmpObj") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "rtCflags")) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "tmpObj")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "tmpObj") (EVar "objPath"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoExpr (EApp (EVar "recordCached") (EVar "objPath"))) (DoExpr (EApp (EVar "sweepStaleObjCacheEntries") (EVar "dir"))) (DoExpr (EVar "objPath")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed mv; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString ""))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed compile; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString "")))))))))))) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "sweepStaleObjCacheEntries" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleObjCacheEntries" ((PVar "dir")) (EBlock (DoLet false false (PVar "findArgs") (EListLit (EVar "dir") (ELit (LString "-maxdepth")) (ELit (LString "1")) (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "(")) (ELit (LString "-name")) (ELit (LString "rt-*.o")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "rt-*.o.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "vm-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "vm-*.a.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "process-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "process-*.a.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "stdio-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "stdio-*.a.sha256")) (ELit (LString ")")) (ELit (LString "-mtime")) (ELit (LString "+30")) (ELit (LString "-delete")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig false "rtObjNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rtObjNote" ((PVar "rtObjEnv") (PVar "rtCached")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EBinOp "==" (EVar "rtCached") (EVar "rtObjEnv"))) (ELit (LString "MEDAKA_RT_OBJ (explicit)")) (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (ELit (LString "inline (no cache)")) (EBinOp "++" (EBinOp "++" (ELit (LString "cache ")) (EApp (EVar "$core.display") (EVar "rtCached"))) (ELit (LString ""))))))
(DTypeSig false "clangLinkGo" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "clangLinkGo" ((PVar "job") (PVar "libFlags") (PVar "provObj")) (EApp (EApp (EApp (EApp (EApp (EVar "clangLinkTimed") (EVar "job")) (EVar "libFlags")) (EVar "provObj")) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "clangLinkTimed" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "clangLinkTimed" ((PVar "job") (PVar "libFlags") (PVar "provObj") (PVar "perfOn") (PVar "tLink0")) (EBlock (DoLet false false (PVar "cc") (EFieldAccess (EVar "job") "ljCc")) (DoLet false false (PVar "rtC") (EFieldAccess (EVar "job") "ljRtC")) (DoLet false false (PVar "llPath") (EFieldAccess (EVar "job") "ljLlPath")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "job") "ljOut")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "job") "ljInput")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "job") "ljTmpDir")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "gcLibs"))) () (EBlock (DoLet false false (PVar "tGcProbe") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "gc-probe"))) (EBinOp "-" (EVar "tGcProbe") (EVar "tLink0"))) (EVar "cc"))) (DoLet false false (PTuple (PVar "optFlag") (PVar "ltoAllowed")) (EApp (EVar "resolveProfile") (EFieldAccess (EVar "job") "ljProfile"))) (DoLet false false (PVar "lto") (EIf (EVar "ltoAllowed") (EApp (EVar "detectLto") (EVar "cc")) (EVar "None"))) (DoLet false false (PVar "rtObjEnv") (EIf (EVar "ltoAllowed") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_RT_OBJ"))) (ELit (LString ""))) (ELit (LString "")))) (DoLet false false (PVar "rtCached") (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "rtObjEnv"))) (EVar "rtObjEnv") (EApp (EApp (EApp (EApp (EVar "cachedRtObj") (EVar "cc")) (EVar "rtC")) (EVar "optFlag")) (EBinOp "++" (EVar "gcCflags") (EApp (EVar "ltoCflags") (EVar "lto")))))) (DoLet false false (PVar "rtInput") (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (EVar "rtC") (EVar "rtCached"))) (DoLet false false (PVar "tRtObj") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "rt-obj"))) (EBinOp "-" (EVar "tRtObj") (EVar "tGcProbe"))) (EApp (EApp (EVar "rtObjNote") (EVar "rtObjEnv")) (EVar "rtCached")))) (DoLet false false (PVar "preludeObj") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoLet false false (PVar "unitFlags") (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags"))) (DoLet false false (PVar "cacheDir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoLet false false (PVar "runtimeInputs") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runtimeUnitArchive") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "process"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runtimeUnitArchive") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "stdio"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "stdio")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "linkVmRuntime") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "vm")) (EApp (EVar "Ok") (EBinOp "++" (EVar "vm") (EListLit (EVar "process") (EVar "stdio"))))))))))) (DoLet false true (PVar "objectsOf") (ELam ((PVar "units")) (EApp (EApp (EApp (EApp (EVar "unitObjects") (EVar "cc")) (EBinOp "++" (EVar "unitFlags") (EApp (EVar "ltoCflags") (EVar "lto")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString "")))) (EVar "units")))) (DoLet false false (PVar "firstMade") (EApp (EVar "objectsOf") (EApp (EVar "unitInputsBeside") (EVar "llPath")))) (DoLet false false (PVar "unitMade") (EIf (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "firstMade") "uoDamaged") (ELit (LInt 0))) (EApp (EFieldAccess (EVar "job") "ljEmitAgain") (ELit LUnit))) (EApp (EVar "objectsOf") (EApp (EVar "unitInputsBeside") (EVar "llPath"))) (EVar "firstMade"))) (DoLet false false (PVar "unitInputs") (EFieldAccess (EVar "unitMade") "uoInputs")) (DoLet false false (PVar "tUnits") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "unitInputs"))) (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "unit-obj"))) (EBinOp "-" (EVar "tUnits") (EVar "tRtObj"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "unitMade") "uoCompiled")))) (ELit (LString " compiled, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "unitMade") "uoReused")))) (ELit (LString " reused")))) (ELit LUnit))) (DoLet false true (PVar "objInputs") (ELam ((PVar "runtimes")) (EIf (EBinOp "==" (EVar "preludeObj") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "llPath")) (EVar "unitInputs")) (EListLit (EVar "rtInput"))) (EVar "runtimes")) (EBinOp "++" (EListLit (EVar "llPath") (EVar "preludeObj") (EVar "rtInput")) (EVar "runtimes"))))) (DoLet false true (PVar "linkInputs") (ELam ((PVar "process")) (EIf (EBinOp "==" (EVar "provObj") (ELit (LString ""))) (EApp (EVar "objInputs") (EVar "process")) (EBinOp "++" (EApp (EVar "objInputs") (EVar "process")) (EListLit (EVar "provObj")))))) (DoLet false false (PVar "sectionsLink") (EApp (EVar "gcSectionsLinkFlag") (ELit LUnit))) (DoLet false false (PVar "plainLd") (EApp (EApp (EVar "plainLinker") (EVar "lto")) (EVar "cc"))) (DoLet false false (PVar "argsWith") (ELam ((PVar "made") (PVar "process") (PVar "libs")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EApp (EVar "ltoLinkFlags") (EVar "lto"))) (EVar "plainLd")) (EApp (EApp (EVar "ltoCacheFlags") (EVar "lto")) (EVar "cacheDir"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "linkInputs") (EVar "process"))) (EVar "libFlags")) (EVar "libs")) (EListLit (EVar "sectionsLink") (ELit (LString "-lm")) (ELit (LString "-o")) (EVar "made"))))) (DoExpr (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outPath")) (ELam ((PVar "made")) (EBlock (DoLet false false (PVar "ccRes") (EApp (EApp (EVar "$core.andThen") (EVar "runtimeInputs")) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "linkWithGcFallback") (EVar "cc")) (EApp (EApp (EVar "argsWith") (EVar "made")) (EVar "process"))) (EVar "gcLibs"))) (ELam (PWild) (EApp (EApp (EApp (EVar "programThere") (EVar "cc")) (EVar "made")) (EVar "outPath"))))))) (DoLet false false (PVar "tClang") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "clang"))) (EBinOp "-" (EVar "tClang") (EVar "tUnits"))) (EVar "inputAbs"))) (DoExpr (EMatch (EVar "ccRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: linking ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))))))
(DTypeSig false "programThere" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "programThere" ((PVar "cc") (PVar "made") (PVar "outPath")) (EMatch (EApp (EVar "statFile") (EVar "made")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " exited 0 and left no program at "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "made")) (EVar "why")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild (PCon "True") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " exited 0 and left "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " empty (0 bytes); if a second run fails the same way, report the command line."))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "linkWithGcFallback" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "linkWithGcFallback" ((PVar "cc") (PVar "argsWith") (PVar "gcLibs")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "gcLibs"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "shared") (EApp (EVar "gcSharedLibs") (EVar "gcLibs"))) (DoExpr (EIf (EBinOp "==" (EVar "shared") (EVar "gcLibs")) (EApp (EVar "Err") (EVar "e")) (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "shared")))))))))
(DTypeSig false "preludeObjOf" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "preludeObjOf" (PWild) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_PRELUDE_OBJ"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "p") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "p"))) (EVar "p") (ELit (LString ""))))))
(DTypeSig false "withEmitHalf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withEmitHalf" ((PVar "half") (PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMIT_HALF=")) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))
(DTypeSig false "withUnitEmit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "withUnitEmit" ((PVar "dir") (PVar "prog") (PVar "args")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a unit build with no directory fails in the emitter"))) (EApp (EVar "makeDir") (EVar "dir")))) (DoExpr (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_EMIT_UNITS=1")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_UNIT_DIR=")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig false "unitInputsBeside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unitInputsBeside" ((PVar "llPath")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "llPath"))) (ELit (LString "units")))) (ELit (LString "manifest")))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\n"))) (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig false "withStrictEmit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withStrictEmit" ((PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_STRICT=1")) (EVar "prog")) (EVar "args"))))
(DTypeSig false "withPreludeCompiler" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withPreludeCompiler" ((PVar "prog") (PVar "args")) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (ETuple (EVar "prog") (EVar "args"))) (arm (PVar "id") () (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "preludeCompilerEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig false "runEmitterFor" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "BuildOptions") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "runEmitterFor" ((PVar "frontGate") (PVar "options") (PVar "diagPath") (PVar "prog") (PVar "args")) (EBlock (DoLet false false (PVar "profileSet") (EMatch (EApp (EApp (EMethodRef "orElse") (EFieldAccess (EVar "options") "boHostProfile")) (EUnOp "!" (EVar "selectedProfile"))) (arm (PCon "Some" (PVar "p")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "targetProfileEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "siblingSet") (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "Some" (PVar "real")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingTargetEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit (ELit (LString "-u")) (EVar "siblingTargetEnv"))))) (DoLet false false (PVar "standInSet") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingStandInsEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "options") "boStandIns")))) (ELit (LString ""))))) (DoLet false false (PVar "confineSet") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "confineEmitEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "options") "boConfine") (ELit (LString "1")) (ELit (LString ""))))) (ELit (LString ""))))) (DoLet false false (PVar "ackPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELit (LString "gate.ack")))) (DoLet false false (PVar "gateSet") (EMatch (EVar "frontGate") (arm (PCon "Some" (PVar "ask")) () (EApp (EApp (EApp (EVar "gateAssignments") (EVar "ask")) (EVar "diagPath")) (EVar "ackPath"))) (arm (PCon "None") () (EVar "noGateAssignments")))) (DoLet false false (PVar "res") (EApp (EApp (EVar "hearingEmitter") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELam ((PVar "stampSet")) (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "siblingSet") (EVar "standInSet")) (EVar "confineSet")) (EVar "profileSet")) (EVar "gateSet")) (EListLit (EVar "stampSet") (EVar "prog"))) (EVar "args")))))) (DoExpr (EMatch (ETuple (EVar "frontGate") (EVar "res")) (arm (PTuple (PCon "Some" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EIf (EApp (EVar "fileExists") (EVar "ackPath")) (EVar "res") (EApp (EVar "Err") (ELit (LString "emitter did not run the front-end gate; rebuild it with `make medaka`"))))) (arm PWild () (EVar "res"))))))
(DTypeSig true "emitPreludeObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "emitPreludeObj" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath")) (EMatch (EApp (EApp (EVar "outputFault") (ELit (LString "--emit-prelude-obj"))) (EVar "outObjPath")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the prelude compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "emitPreludeObjIn") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "outObjPath")) (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))))))
(DTypeSig false "emitPreludeObjIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "emitPreludeObjIn" ((PVar "cc") (PVar "root") (PVar "medaka") (PVar "outObjPath") (PVar "tmpDir")) (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime")))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "stubPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude_entry.mdk")))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "prelude.ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "stubPath")) (ELit (LString "main = ()\n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the prelude-object entry stub"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "emitArgsBase") (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk"))) (EVar "stubPath") (EVar "tmpDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib"))))) (DoLet false false (PVar "emitter2") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EVar "medaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "prelude"))) (EVar "emitProg0")) (EVar "emitArgs0"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoExpr (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed emitting the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for the prelude object\n")) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EVar "ir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "prelude IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "ccArgs") (ELam ((PVar "made")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EListLit (ELit (LString "-c")) (EVar "llPath") (ELit (LString "-o")) (EVar "made"))))) (DoLet false false (PVar "done") (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outObjPath")) (ELam ((PVar "made")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "ccArgs") (EVar "made"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: clang failed compiling the prelude object\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled prelude object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))) (DoExpr (EIf (EApp (EVar "isOk") (EVar "done")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "None")) (EVar "emitErr")) (EListLit)) (EVar "done")) (EVar "done"))))))))))))))))))))))))
(DTypeSig true "emitRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObj" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EApp (EVar "outputFault") (ELit (LString "--emit-rt-obj"))) (EVar "outObjPath")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EIf (EApp (EVar "not") (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "emitRtObjGo") (EVar "cc")) (EVar "root")) (EVar "outObjPath"))))))))
(DTypeSig false "emitRtObjGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObjGo" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the runtime compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime")))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "ccArgs") (ELam ((PVar "made")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "ltoCflags") (EApp (EVar "detectLto") (EVar "cc")))) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "made"))))) (DoExpr (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outObjPath")) (ELam ((PVar "made")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "ccArgs") (EVar "made"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling runtime object failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled runtime object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))))))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
