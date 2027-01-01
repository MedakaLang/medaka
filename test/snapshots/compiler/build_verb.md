# META
source_lines=588
stages=DESUGAR,MARK
# SOURCE
-- `medaka build`: its flags, the target profile it builds for, and its report as text
-- or as the diagnostics envelope.  The build itself is `driver/build_cmd.mdk`.

import support.diag_codes.{DiagCode(..)}
import driver.cli_args.{requireArgs}
import driver.cli_diagnostics.{
  reportDecls, dieMsg, reportChildTrees, cjSourceReadJson
}
import fs.{isDir}
import driver.build_cmd.{runBuild}
import driver.build_report.{ppBuildReport}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import driver.build_request.{
  BuildTarget(..), BuildPaths(..), BuildOptions(..), defaultBuildOptions
}
import driver.clang_flags.{buildCc}
import driver.region_placement.{RegionAsk(..), regionFunctionsFor}
import driver.prelude_object.{emitPreludeObj}
import driver.runtime_object.{emitRtObj}
import driver.interface_files.{
  PreludeInputs(..), SideFile(..), staleLine, checkPreludeElab,
  preludeDeclsVerdict, reportStaleLine
}
import support.util.{envOr, joinWith, contains}
import support.stage_count.{stageExit}
import support.path.{asArgument, baseOf, chopExt}
import support.timer.{perfEnabled, now, emitPhase, emitTotal, perfArm}
import driver.profile_select.{selectProjectProfile}
import types.target_profile.{
  Backend(..), buildableNames, lookupProfile, profileBackend, profileName,
  selectedProfile
}
import args.{
  ArgSpec, Args(..), spec, switch, value, flag, flagValue, lastValue,
  withStrictDash
}
import driver.source_read.{readOnceFault, readTargetE, unreadableLine}
import driver.entry_file.{typedFile}
import driver.front_gate.{GateAsk(..), envelopeWithNotes}
import driver.diagnostic_value.{
  FileDiags(..), Diag(..), Places(..), DiagId(..), Severity(..)
}
import driver.diag_json.{cjAllToJson}
import json.{Json(..), jObject, render, parse as parseJson}

-- ── build ─────────────────────────────────────────────────────────────────
-- Parse `<entry.mdk> [-o <out>]`, then drive build_cmd.runBuild (emit IR via a fresh
-- emitter subprocess → clang + C runtime + Boehm GC → native binary).  Paths
-- come from the environment (MEDAKA_ROOT/MEDAKA/CC) since compiler has no
-- getcwd/executable_name extern.  MEDAKA defaults to "./medaka" so a build with
-- no MEDAKA set re-invokes this binary as the emitter host.
-- `build`'s whole flag vocabulary, as `buildUsage` documents it.  `--release`
-- is deliberately ABSENT — a native build is always optimized, so there is no
-- mode to select, and `runHelpText` must not cross-reference it as if `build`
-- had it: test/diff_compiler_cli_help_conformance.sh property B keeps any help
-- text from citing a `medaka <verb> --flag` that verb does not parse.
-- Declaration ORDER is the `(known: …)` roster order (`rosterOf` renders every
-- name of every flag in declaration order).
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as the input
-- file; it is rejected as an unknown flag, like `--x`.
buildArgSpec : ArgSpec
buildArgSpec =
  withStrictDash
    (spec
      "build"
      [
        switch ["--keep-ir"] "keep the emitted IR beside the output",
        switch
          ["--allow-internal"]
          "permit internal-only externs outside stdlib/",
        switch ["--json"] "emit the structured-diagnostics envelope",
        switch
          ["--stamp-build"]
          "stamp the commit, compiler fingerprint and build date into the binary",
        switch
          ["--no-confine"]
          "build a binary that does not hold itself to its manifest with the kernel",
        switch ["--no-regions"] "make no function a region site",
        value ["-o"] "PATH" "output path for the binary",
        value
          ["--regions"]
          "PATH"
          "placement file whose functions are made region sites",
        -- `value`, not `oneOf`: the rejection sentence for a bad target is
        -- `lookupProfile`'s own `unknown target '…' (known: …)`.
        value ["--target"] "PROFILE" "target profile to build for",
        value ["--emit-rt-obj"] "PATH" "precompile the C runtime to an object",
        value
          ["--emit-prelude-obj"]
          "PATH"
          "precompile the prelude to an object",
      ])

export
runBuildCmd : List String -> <IO> Unit
runBuildCmd argv =
  -- `--help`/`-h` is read off RAW argv, before the parse: neither is a
  -- declared `build` flag, so routing it through `requireArgs` would turn
  -- `medaka build --help` into an unknown-flag rejection.
  if contains "--help" argv || contains "-h" argv then
    buildUsage ()
  else
    -- C1: `-o=out` / `--target=wasm` / `--emit-rt-obj=<p>` would otherwise fall
    -- through as an extra positional ("takes exactly one input file") or be
    -- dropped; `args.mdk` takes both spellings.
    -- C2: REJECT-VAGUE — an unknown flag became a second positional and was
    -- reported as an argument-count error naming neither the flag nor the set.
    runBuildModes (requireArgs buildArgSpec argv)

-- The mode dispatch (--emit-rt-obj / --emit-prelude-obj / --json / plain),
-- split out so the flag floor above is a flat prologue rather than another
-- level of `else` around this whole match.
runBuildModes : Args -> <IO> Unit
runBuildModes a = match flagValue "--emit-rt-obj" a
  -- `medaka build --emit-rt-obj <path>`: precompile runtime/medaka_rt.c to a
  -- reusable object with EXACTLY the flags a normal link would apply, then exit.
  -- No input .mdk is required (or read) in this mode — it compiles only the C
  -- runtime.  A CI gate points MEDAKA_RT_OBJ at the result to skip the redundant
  -- per-build recompile of the identical runtime.
  Some objPath =>
    let root = installedRoot ()
    let cc = buildCc ()
    match emitRtObj cc root objPath
      Ok rep => println (ppBuildReport rep)
      Err rep => dieMsg (ppBuildReport rep)
  None => match flagValue "--emit-prelude-obj" a
    -- `medaka build --emit-prelude-obj <path>`: precompile stdlib/core.mdk to a
    -- reusable object with EXACTLY the flags a normal link would apply, then exit
    -- (issue #118 — the same trick as --emit-rt-obj, one level up: the prelude is
    -- 88% of a small program's IR).  No input .mdk is required (or read) in this
    -- mode.  A CI gate points MEDAKA_PRELUDE_OBJ at the result to skip
    -- re-optimising the identical prelude on every subsequent build.
    Some objPath =>
      let root = installedRoot ()
      let cc = buildCc ()
      let medaka = envOr "MEDAKA" "./medaka"
      match emitPreludeObj cc root medaka objPath
        Ok rep => println (ppBuildReport rep)
        Err rep => dieMsg (ppBuildReport rep)
    -- #1078: `--json` is now a recognized flag (claimed by `buildArgSpec`,
    -- above) rather than a phantom second positional. Dispatch to a
    -- dedicated function per mode rather than inlining the branch here —
    -- `runBuildJsonCmd` prints the envelope `check --json` prints for the
    -- program (written by the emitter child's gate) and wraps a genuine
    -- emit/clang failure in the same `{"files":[...]}` `Diag` envelope, so
    -- one JSON shape covers every failure mode, front-end or backend; the
    -- plain-text arm (`runBuildPlainCmd`) is the pre-#1078 body, unchanged.
    None => if flag "--json" a then runBuildJsonEntry a else runBuildPlainCmd a

-- The plain-text `medaka build` body (parse args -> prelude check ->
-- emit+clang), kept separate from `runBuildJsonEntry` to avoid interleaving
-- argument-parsing dispatch at the same indent level.  This process reads the
-- two prelude files, for `readPreludeSources`'s missing-stdlib and prelude
-- parse-error messages, and does no other front-end work: the emitter
-- child loads, parses, resolves and typechecks the program once, under the
-- front-end gate `runBuild` asks it for (`driver/front_gate.frontGate`), and a
-- refusal reaches this process as the child's diagnostic.
runBuildPlainCmd : Args -> <IO> Unit
runBuildPlainCmd a =
  let perfOn = perfEnabled ()
  let perfT0 = now ()
  match parseBuildArgs a
    Err msg => dieMsg msg
    Ok (BuildRequest { brInput = input, brOutput = outOpt }) =>
      match buildInputFault "build" input
        Some why => dieMsg why
        None =>
          let target = buildTargetOrDie a input
          perfArm perfT0
          let root = installedRoot ()
          let medaka = envOr "MEDAKA" "medaka"
          let cc = buildCc ()
          let inputAbs = input
          let allowInternal = flag "--allow-internal" a
          let keepIrCli = flag "--keep-ir" a
          let stampBuild = flag "--stamp-build" a
          let outPath = asArgument (match outOpt
            Some o => o
            None => defaultOutPath target input)
          match readPreludeSources (root ++ "/stdlib")
            Err msg => dieMsg msg
            Ok prelude =>
              nativeTreesReport target prelude
              match (runBuild
                target
                BuildPaths {
                  bpRoot = root,
                  bpMedaka = medaka,
                  bpCc = cc,
                  bpInput = inputAbs,
                  bpOut = outPath,
                }
                { defaultBuildOptions |
                  boKeepIr = keepIrCli,
                  boStamp = stampBuild,
                  boConfine = not (flag "--no-confine" a),
                  boRegionFunctions = buildRegionFunctions dieMsg target a input,
                }
                (Some GateAsk {
                  askAllowInternal = allowInternal,
                  askDiagJson = False,
                }))
                Ok rep =>
                  let perfTEmit = now ()
                  emitPhase perfOn "emit" (perfTEmit - perfT0) input
                  emitTotal perfOn (perfTEmit - perfT0)
                  println (ppBuildReport rep)
                Err rep => dieMsg (ppBuildReport rep)

-- Why [input] cannot be the program the verb [verb] builds.
export
buildInputFault : String -> String -> <IO> Option String
buildInputFault verb input =
  if not (fileExists input) then
    Some (unreadableLine "error: no such file: \{input}")
  else if isDir input == Ok True then
    Some "medaka \{verb}: \{input}: Is a directory"
  else
    map
      (why => unreadableLine "medaka \{verb}: \{input}: \{why}")
      (readOnceFault input)

-- `build`'s report of the prelude's files: only a native build's emitter child
-- takes the trees, and this process took the declarations.
nativeTreesReport : BuildTarget -> PreludeInputs -> <IO> Unit
nativeTreesReport TNative prelude = reportChildTrees prelude
nativeTreesReport TWasm prelude = reportDecls None dieMsg prelude

-- `medaka build --json`'s own argument-parsing arm: a flag error still goes
-- through `parseBuildArgs`, but a bad-args message is now the JSON envelope
-- (`cjBuildFailedJson`, target "" — genuinely span-less, no input file was
-- even identified) rather than plain text, so a `--json` caller never has to
-- fall back to scraping stderr prose for THIS failure mode either.
runBuildJsonEntry : Args -> <IO> Unit
runBuildJsonEntry a = match parseBuildArgs a
  Err msg =>
    println (cjBuildFailedJson "" msg)
    stageExit 1
  Ok (BuildRequest { brInput = input, brOutput = outOpt }) =>
    match selectBuildProfile a input
      Err msg =>
        println (cjBuildFailedJson "" msg)
        stageExit 1
      Ok target =>
        let root = installedRoot ()
        let stdlibDir = root ++ "/stdlib"
        let allowInternal = flag "--allow-internal" a
        runBuildJsonCmd a allowInternal root stdlibDir input outOpt target

-- `medaka build --help` / `-h`: a subcommand-local usage, since the global
-- `usage()` (only matched when --help/-h is argv[0]) never sees this — dispatch
-- routes "build"::rest to runBuildCmd before the top-level --help arm gets a
-- chance.  Exists specifically so --keep-ir (and the other build-only flags)
-- are discoverable without reading the source.
buildUsage : Unit -> <IO> Unit
buildUsage _ =
  putStrLn
    (stringConcat [
      "usage: medaka build [--target <profile>] <file.mdk> [-o <out>] [--keep-ir] [--allow-internal] [--json] [--stamp-build] [--no-confine] [--regions <file>] [--no-regions]\n",
      "\n",
      "  -o <out>          output path for the binary (default: <file> with its extension dropped)\n",
      "  --target <profile> target profile, one of: \{joinWith ", " buildableNames}\n",
      "                    (default: [target] profile in medaka.toml, else llvm/native-posix).\n",
      "                    The program is checked against the profile before it is lowered;\n",
      "                    its backend picks the emitter (LLVM + clang, or WasmGC + wasm-tools)\n",
      "  --json            emit the {\"files\":[...]} structured-diagnostics envelope (same\n",
      "                    schema as `medaka check --json`) instead of human text; a genuine\n",
      "                    build-stage (emitter/clang) failure carries code R-BUILD-FAILED\n",
      "  --keep-ir         keep the emitted IR (.ll for native, .wat for wasm) at <out>.ll/.wat\n",
      "                    instead of discarding it with the build's scratch directory; the\n",
      "                    kept path is printed. A native build split over several objects\n",
      "                    (MEDAKA_PRELUDE_OBJ, MEDAKA_BUILD_UNITS=1) keeps only the entry's\n",
      "                    part; the printed line and the file say which. Env var\n",
      "                    MEDAKA_KEEP_IR=1 does the same for a build invoked by something\n",
      "                    else (e.g. a test harness)\n",
      "  --allow-internal  permit internal-only externs outside stdlib/\n",
      "  --stamp-build     bake build provenance into the binary: the project's git commit\n",
      "                    (with a -dirty suffix on a modified tree), the fingerprint of\n",
      "                    the compiler that built it, and the UTC build date, read back at\n",
      "                    run time through buildCommit/buildFingerprint/buildDate. Without\n",
      "                    it those three read \"\", which is what every other build path\n",
      "                    links; a field that cannot be derived is stamped empty\n",
      "  --no-confine      build a binary that does not hold itself with the kernel. By\n",
      "                    default a native binary gives the kernel, before `main` runs,\n",
      "                    what its `main` is checked to perform, and the kernel holds the\n",
      "                    program, the programs it starts and the foreign code it calls to that\n",
      "                    (Linux 6.2 or later; elsewhere the binary runs without it).\n",
      "                    MEDAKA_CONFINE=off does the same for one run of a binary, and\n",
      "                    MEDAKA_CONFINE=require makes it refuse to run where the kernel\n",
      "                    cannot hold it. A binary built with this flag reads neither\n",
      "  --regions <file>  make each function the placement file <file> lists a region\n",
      "                    site. Without the flag the placement beside the program is\n",
      "                    read when there is one: <file.mdk> with `.regions.toml` in\n",
      "                    place of `.mdk`, which `medaka regions` writes. A region opens\n",
      "                    at a site when the binary runs under MEDAKA_REGIONS=1. A site\n",
      "                    holds its function's stack frame until the call returns, so\n",
      "                    name no function a loop enters again through a function value\n",
      "                    or a method (`medaka regions` leaves those out). Native builds\n",
      "                    only\n",
      "  --no-regions      make no function a region site, whatever placement is beside\n",
      "                    the program\n",
      "  --emit-rt-obj <p> compile only runtime/medaka_rt.c to a reusable object at <p> (with\n",
      "                    the same flags a normal link uses, including ThinLTO bitcode by\n",
      "                    default) and exit; point MEDAKA_RT_OBJ at it to skip recompiling\n",
      "                    the runtime on every subsequent build. MEDAKA_RT_OBJ must be paired\n",
      "                    with the matching link mode (MEDAKA_NO_LTO set for both, or for\n",
      "                    neither) — a mismatch either fails to link or silently loses\n",
      "                    ThinLTO's inlining\n",
      "  --emit-prelude-obj <p>\n",
      "                    compile only stdlib/core.mdk to a reusable object at <p> (with the\n",
      "                    same flags a normal link uses) and exit; point MEDAKA_PRELUDE_OBJ at\n",
      "                    it to skip re-optimising the prelude on every subsequent build.\n",
      "                    Opt-in: separate objects cannot inline the prelude into user code\n",
      "\n",
      "runtime object cache (ON by default):\n",
      "  Every native build links a compiled runtime/medaka_rt.c. Rather than recompile\n",
      "  it each time (~0.76s), build caches the object, keyed on a hash of the .c\n",
      "  source, the C compiler and its version, and the exact compile flags, so a\n",
      "  changed runtime or compiler never reuses a stale object.\n",
      "  Location (first that applies): $MEDAKA_CACHE_DIR, else\n",
      "  $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka.\n",
      "  MEDAKA_NO_OBJ_CACHE=1  disable the cache; compile medaka_rt.c inline every build\n",
      "  MEDAKA_CACHE_DIR=<d>   put the cache somewhere else (e.g. a per-CI-job scratch dir)\n",
      "  An explicit MEDAKA_RT_OBJ still wins over the cache. Every cache failure is\n",
      "  fail-open: build falls back to the inline compile, never to an error.\n",
      "  The same directory's `pkg/` holds the git dependencies `medaka fetch` fills; build only reads it.\n",
      "\n",
      "MEDAKA_NO_LTO=1 (any non-empty value): force the plain link instead of the\n",
      "  default ThinLTO link. For a consumer that needs a NATIVE runtime object\n",
      "  (which `ld -r` can merge and ThinLTO bitcode cannot), e.g.\n",
      "  test/diff_compiler_llvm_ffi.sh and the memcheck probe in\n",
      "  pds/test/constant_time_signing.sh. Set it for both the build that emits\n",
      "  the object and the build that links it.\n",
      "\n",
      "MEDAKA_NO_LLD=1 (any non-empty value): a link that is not ThinLTO's is the\n",
      "  system linker's. Without it such a link takes the lld that stands beside\n",
      "  clang, when one does (not on macOS).\n",
    ])

-- Default output path per target: native drops the extension (a bare exe name);
-- wasm appends `.wasm` to the entry's base.
defaultOutPath : BuildTarget -> String -> String
defaultOutPath TNative input = chopExt (baseOf input)
defaultOutPath TWasm input = chopExt (baseOf input) ++ ".wasm"

-- Read `[-o <out>] [--target <native|wasm>]` off the parsed argv; the
-- positionals are the input.  Default target is TNative (the LLVM/clang path).
--
-- BOTH flags are LAST-WINS, as `check` and `run` read `--target`: an earlier
-- `--target` is overridden, not validated.  `--keep-ir`/`--allow-internal`/
-- `--json` are read separately by their own call sites and are simply not
-- positionals any more, which is what the old "strip it here so it doesn't
-- fall through to finishBuildArgs" arms existed to arrange (#1078).
parseBuildArgs : Args -> Result String BuildRequest
parseBuildArgs a = do
  target <- buildTargetOf (lastValue "--target" a)
  finishBuildArgs a.positionals (lastValue "-o" a) target

buildTargetOf : Option String -> Result String BuildTarget
buildTargetOf None = Ok TNative
buildTargetOf (Some v) = parseTarget v

-- Through the profile table: an alias or profile name resolves, its backend
-- picks the `BuildTarget`, and the interpreter's profile is not buildable.
parseTarget : String -> Result String BuildTarget
parseTarget name = match lookupProfile name
  Err m => Err ("error: " ++ m)
  Ok p => match profileBackend p
    BackendLlvm => Ok TNative
    BackendWasmgc => Ok TWasm
    BackendEval =>
      Err
        "error: `\{name}` is not buildable (buildable: \{joinWith ", " buildableNames})"

-- `build`'s profile: `--target`, else the manifest's `[target] profile`, else
-- `llvm/native-posix`.  Its backend picks the emitter, and it is carried to the
-- emitter child, which checks the program against it before lowering.
export
selectBuildProfile : Args -> String -> <IO> Result String BuildTarget
selectBuildProfile a input = do
  let flag = lastValue "--target" a
  selected <- selectProjectProfile flag (buildStdlibDir ()) input
  let name = optionOr "llvm/native-posix" (map profileName selected)
  p <- mapErr ("error: " ++ _) (lookupProfile name)
  target <- parseTarget name
  let _ = selectedProfile := Some p
  Ok target

buildStdlibDir : Unit -> <IO> String
buildStdlibDir () = installedRoot () ++ "/stdlib"

-- What `build`'s flags ask of region sites, as the switch its emitter reads
-- (`driver.region_placement.regionFunctionsFor`).  [refuse] is given why
-- not, and ends the verb.  A WasmGC build has no regions: it reads no
-- placement, and is refused one it is given by name.
buildRegionFunctions : (String -> <IO> Unit) ->
  BuildTarget ->
  Args ->
  String ->
  <IO> Option String
buildRegionFunctions refuse target a input =
  let asked = match (target, flag "--no-regions" a, lastValue "--regions" a)
    (_, True, Some _) => Err "--regions and --no-regions cannot both be given"
    (TWasm, _, Some _) =>
      Err
        "--regions places region sites in a native build, and this build's target is WasmGC, which has no regions"
    (TWasm, _, None) => Ok RegionsNone
    (TNative, True, None) => Ok RegionsNone
    (TNative, False, Some path) => Ok (RegionsFrom path)
    (TNative, False, None) => Ok RegionsByDefault
  let names = do
    ask <- asked
    regionFunctionsFor ask input
  match names
    Ok switch => switch
    Err why =>
      refuse "medaka build: \{why}"
      None

-- `build --json`'s refusal of its own arguments: the envelope, and exit 1.
refuseBuildJson : String -> String -> <IO> Unit
refuseBuildJson input why =
  println (cjBuildFailedJson input why)
  stageExit 1

buildTargetOrDie : Args -> String -> <IO> BuildTarget
buildTargetOrDie a input = match selectBuildProfile a input
  Ok target => target
  Err msg =>
    dieMsg msg
    TNative

-- The one file a build compiles, the `-o` it was given and the backend.
data BuildRequest = BuildRequest {
  brInput : String,
  brOutput : Option String,
  brTarget : BuildTarget,
}

finishBuildArgs : List String ->
  Option String ->
  BuildTarget ->
  Result String BuildRequest
finishBuildArgs [] _ _ =
  Err "usage: medaka build [--target <profile>] <file.mdk> [-o <out>]"
finishBuildArgs [input] out target = Ok BuildRequest {
  brInput = typedFile input,
  brOutput = out,
  brTarget = target,
}
finishBuildArgs _ _ _ = Err "error: medaka build takes exactly one input file"

-- #1078: `medaka build --json`'s envelope for a build-STAGE failure — the
-- emitter/clang step itself, AFTER the front-end gate has already passed.
-- Same `{"files":[...]}` shape as every other `--json` path (`cjAllToJson`),
-- one span-less `Diag` carrying the emitter's
-- own message verbatim, so a caller keying off `code` (AGENTS.md) can
-- distinguish this from a front-end R-*/T-* diagnostic. Registered in
-- compiler/DIAGNOSTIC-CODES-DESIGN.md.
cjBuildFailedJson : String -> String -> String
cjBuildFailedJson target msg = cjAllToJson [
  FileDiags {
    path = target,
    source = "",
    diags = [Diag SevError (Coded RBuildFailed) msg None None None Alone],
  },
]

-- `medaka build --json`: one typecheck, in the emitter child, whose front-end
-- gate writes the envelope `check --json` prints for the program (the same
-- builders, so the bytes are the same): a refusal ends the build with it, and
-- a clean build prints it as its success marker, with the build's own notes
-- folded in — no separate "built X -> Y" prose on this channel, so a machine
-- consumer sees exactly one shape regardless of outcome.  A build-stage
-- failure (emitter/clang) becomes a `cjBuildFailedJson` envelope instead of the
-- plain rendered error text.
runBuildJsonCmd : Args ->
  Bool ->
  String ->
  String ->
  String ->
  Option String ->
  BuildTarget ->
  <IO> Unit
runBuildJsonCmd a allowInternal root stdlibDir input outOpt target =
  match readTargetE input
    Err e =>
      println (cjSourceReadJson input e)
      stageExit 1
    Ok entrySrc => match readPreludeSources stdlibDir
      Err msg =>
        println (cjBuildFailedJson input msg)
        stageExit 1
      Ok prelude =>
        let notices = jsonPreludeNotices target prelude
        let medaka = envOr "MEDAKA" "medaka"
        let cc = buildCc ()
        let keepIrCli = flag "--keep-ir" a
        let stampBuild = flag "--stamp-build" a
        let outPath = asArgument (match outOpt
          Some o => o
          None => defaultOutPath target input)
        let ask =
          GateAsk { askAllowInternal = allowInternal, askDiagJson = True }
        -- `boQuietEmit = True`: the child's verdict arrives as the
        -- envelope (`diagEnvelope`), so its human copy is not forwarded.
        match (runBuild
          target
          BuildPaths {
            bpRoot = root,
            bpMedaka = medaka,
            bpCc = cc,
            bpInput = input,
            bpOut = outPath,
          }
          { defaultBuildOptions |
            boKeepIr = keepIrCli,
            boQuietEmit = True,
            boStamp = stampBuild,
            boConfine = not (flag "--no-confine" a),
            boRegionFunctions =
              buildRegionFunctions (refuseBuildJson input) target a input,
          }
          (Some ask))
          -- #2243: the build's own notes (a failed `--keep-ir` copy) join
          -- the entry file's `diagnostics` array rather than vanishing
          -- with the status line this channel never prints.
          Ok rep => match rep.diagEnvelope
            Some (entry, envelope) =>
              println
                (withPreludeFields
                  notices
                  (envelopeWithNotes entry rep.notes envelope))
            None =>
              println
                (withPreludeFields
                  notices
                  (cjBuildFailedJson
                    input
                    "error: the emitter wrote no diagnostics envelope; an emitter built from an older medaka does not write one"))
              stageExit 1
          Err rep => match rep.diagEnvelope
            -- The front end refused the program.
            Some (entry, envelope) =>
              println
                (withPreludeFields
                  notices
                  (envelopeWithNotes entry rep.notes envelope))
              stageExit 1
            -- A build-stage failure is one R-BUILD-FAILED diagnostic with the
            -- build's notes after it, each a diagnostic of its own severity.
            None =>
              let failure =
                cjBuildFailedJson input (ppBuildReport { rep | notes = [] })
              println
                (withPreludeFields
                  notices
                  (envelopeWithNotes input rep.notes failure))
              stageExit 1

-- `build --json`'s stale lines, carried in its envelope as the field each
-- names rather than as prose; under MEDAKA_STRICT a line stops the verb, as a
-- stale binary does, before any envelope exists.  Only a native build's emitter
-- child takes the trees; this process took the declarations.
jsonPreludeNotices : BuildTarget -> PreludeInputs -> <IO> List (String, String)
jsonPreludeNotices target prelude =
  let staged = Ref []
  let stage = field => Some (msg => staged := staged.value ++ [(field, msg)])
  let trees = match target
    TNative => staleLine TreesFile (checkPreludeElab prelude)
    TWasm => None
  reportStaleLine dieMsg (stage "stalePreludeTrees") trees
  reportStaleLine
    dieMsg
    (stage "stalePreludeDecls")
    (staleLine DeclsFile (preludeDeclsVerdict prelude))
  staged.value

-- [envelope] with each of [notices] appended as its field.
withPreludeFields : List (String, String) -> String -> String
withPreludeFields [] envelope = envelope
withPreludeFields notices envelope = match parseJson envelope
  Ok (JObject pairs) =>
    render
      (jObject
        (toList pairs ++ map ((field, msg) => (field, JString msg)) notices))
  _ => envelope
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "reportDecls" false) (mem "dieMsg" false) (mem "reportChildTrees" false) (mem "cjSourceReadJson" false))))
(DUse false (UseGroup ("fs") ((mem "isDir" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "runBuild" false))))
(DUse false (UseGroup ("driver" "build_report") ((mem "ppBuildReport" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildTarget" true) (mem "BuildPaths" true) (mem "BuildOptions" true) (mem "defaultBuildOptions" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false))))
(DUse false (UseGroup ("driver" "region_placement") ((mem "RegionAsk" true) (mem "regionFunctionsFor" false))))
(DUse false (UseGroup ("driver" "prelude_object") ((mem "emitPreludeObj" false))))
(DUse false (UseGroup ("driver" "runtime_object") ((mem "emitRtObj" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "SideFile" true) (mem "staleLine" false) (mem "checkPreludeElab" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinWith" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "asArgument" false) (mem "baseOf" false) (mem "chopExt" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false) (mem "emitTotal" false) (mem "perfArm" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "selectProjectProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "Backend" true) (mem "buildableNames" false) (mem "lookupProfile" false) (mem "profileBackend" false) (mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "flag" false) (mem "flagValue" false) (mem "lastValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readOnceFault" false) (mem "readTargetE" false) (mem "unreadableLine" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "typedFile" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" true) (mem "envelopeWithNotes" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false) (mem "parse" false "parseJson"))))
(DTypeSig false "buildArgSpec" (TyCon "ArgSpec"))
(DFunDef false "buildArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "build"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--keep-ir")))) (ELit (LString "keep the emitted IR beside the output"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stamp-build")))) (ELit (LString "stamp the commit, compiler fingerprint and build date into the binary"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-confine")))) (ELit (LString "build a binary that does not hold itself to its manifest with the kernel"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-regions")))) (ELit (LString "make no function a region site"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "output path for the binary"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--regions")))) (ELit (LString "PATH"))) (ELit (LString "placement file whose functions are made region sites"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "PROFILE"))) (ELit (LString "target profile to build for"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--emit-rt-obj")))) (ELit (LString "PATH"))) (ELit (LString "precompile the C runtime to an object"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--emit-prelude-obj")))) (ELit (LString "PATH"))) (ELit (LString "precompile the prelude to an object")))))))
(DTypeSig true "runBuildCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildCmd" ((PVar "argv")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "--help"))) (EVar "argv")) (EApp (EApp (EVar "contains") (ELit (LString "-h"))) (EVar "argv"))) (EApp (EVar "buildUsage") (ELit LUnit)) (EApp (EVar "runBuildModes") (EApp (EApp (EVar "requireArgs") (EVar "buildArgSpec")) (EVar "argv")))))
(DTypeSig false "runBuildModes" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildModes" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--emit-rt-obj"))) (EVar "a")) (arm (PCon "Some" (PVar "objPath")) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "cc") (EApp (EVar "buildCc") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "emitRtObj") (EVar "cc")) (EVar "root")) (EVar "objPath")) (arm (PCon "Ok" (PVar "rep")) () (EApp (EVar "println") (EApp (EVar "ppBuildReport") (EVar "rep")))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--emit-prelude-obj"))) (EVar "a")) (arm (PCon "Some" (PVar "objPath")) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "cc") (EApp (EVar "buildCc") (ELit LUnit))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "./medaka")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "emitPreludeObj") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "objPath")) (arm (PCon "Ok" (PVar "rep")) () (EApp (EVar "println") (EApp (EVar "ppBuildReport") (EVar "rep")))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a")) (EApp (EVar "runBuildJsonEntry") (EVar "a")) (EApp (EVar "runBuildPlainCmd") (EVar "a"))))))))
(DTypeSig false "runBuildPlainCmd" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildPlainCmd" ((PVar "a")) (EBlock (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "parseBuildArgs") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PRec "BuildRequest" ((rf "brInput" (PVar "input")) (rf "brOutput" (PVar "outOpt"))) false)) () (EMatch (EApp (EApp (EVar "buildInputFault") (ELit (LString "build"))) (EVar "input")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "dieMsg") (EVar "why"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "buildTargetOrDie") (EVar "a")) (EVar "input"))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (DoLet false false (PVar "cc") (EApp (EVar "buildCc") (ELit LUnit))) (DoLet false false (PVar "inputAbs") (EVar "input")) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoLet false false (PVar "keepIrCli") (EApp (EApp (EVar "flag") (ELit (LString "--keep-ir"))) (EVar "a"))) (DoLet false false (PVar "stampBuild") (EApp (EApp (EVar "flag") (ELit (LString "--stamp-build"))) (EVar "a"))) (DoLet false false (PVar "outPath") (EApp (EVar "asArgument") (EMatch (EVar "outOpt") (arm (PCon "Some" (PVar "o")) () (EVar "o")) (arm (PCon "None") () (EApp (EApp (EVar "defaultOutPath") (EVar "target")) (EVar "input")))))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoExpr (EApp (EApp (EVar "nativeTreesReport") (EVar "target")) (EVar "prelude"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "target")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EVar "medaka")) (fa "bpCc" (EVar "cc")) (fa "bpInput" (EVar "inputAbs")) (fa "bpOut" (EVar "outPath"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EVar "keepIrCli")) (fa "boStamp" (EVar "stampBuild")) (fa "boConfine" (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--no-confine"))) (EVar "a")))) (fa "boRegionFunctions" (EApp (EApp (EApp (EApp (EVar "buildRegionFunctions") (EVar "dieMsg")) (EVar "target")) (EVar "a")) (EVar "input")))))) (EApp (EVar "Some") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EVar "allowInternal")) (fa "askDiagJson" (EVar "False")))))) (arm (PCon "Ok" (PVar "rep")) () (EBlock (DoLet false false (PVar "perfTEmit") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit"))) (EBinOp "-" (EVar "perfTEmit") (EVar "perfT0"))) (EVar "input"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTEmit") (EVar "perfT0")))) (DoExpr (EApp (EVar "println") (EApp (EVar "ppBuildReport") (EVar "rep")))))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep"))))))))))))))))))
(DTypeSig true "buildInputFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "buildInputFault" ((PVar "verb") (PVar "input")) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "input"))) (EApp (EVar "Some") (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (ELit (LString "error: no such file: ")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ""))))) (EIf (EBinOp "==" (EApp (EVar "isDir") (EVar "input")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": Is a directory")))) (EApp (EApp (EVar "map") (ELam ((PVar "why")) (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EVar "readOnceFault") (EVar "input"))))))
(DTypeSig false "nativeTreesReport" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "nativeTreesReport" ((PCon "TNative") (PVar "prelude")) (EApp (EVar "reportChildTrees") (EVar "prelude")))
(DFunDef false "nativeTreesReport" ((PCon "TWasm") (PVar "prelude")) (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))
(DTypeSig false "runBuildJsonEntry" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildJsonEntry" ((PVar "a")) (EMatch (EApp (EVar "parseBuildArgs") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjBuildFailedJson") (ELit (LString ""))) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PRec "BuildRequest" ((rf "brInput" (PVar "input")) (rf "brOutput" (PVar "outOpt"))) false)) () (EMatch (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjBuildFailedJson") (ELit (LString ""))) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "target")) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runBuildJsonCmd") (EVar "a")) (EVar "allowInternal")) (EVar "root")) (EVar "stdlibDir")) (EVar "input")) (EVar "outOpt")) (EVar "target")))))))))
(DTypeSig false "buildUsage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildUsage" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "usage: medaka build [--target <profile>] <file.mdk> [-o <out>] [--keep-ir] [--allow-internal] [--json] [--stamp-build] [--no-confine] [--regions <file>] [--no-regions]\n")) (ELit (LString "\n")) (ELit (LString "  -o <out>          output path for the binary (default: <file> with its extension dropped)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  --target <profile> target profile, one of: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "buildableNames")))) (ELit (LString "\n"))) (ELit (LString "                    (default: [target] profile in medaka.toml, else llvm/native-posix).\n")) (ELit (LString "                    The program is checked against the profile before it is lowered;\n")) (ELit (LString "                    its backend picks the emitter (LLVM + clang, or WasmGC + wasm-tools)\n")) (ELit (LString "  --json            emit the {\"files\":[...]} structured-diagnostics envelope (same\n")) (ELit (LString "                    schema as `medaka check --json`) instead of human text; a genuine\n")) (ELit (LString "                    build-stage (emitter/clang) failure carries code R-BUILD-FAILED\n")) (ELit (LString "  --keep-ir         keep the emitted IR (.ll for native, .wat for wasm) at <out>.ll/.wat\n")) (ELit (LString "                    instead of discarding it with the build's scratch directory; the\n")) (ELit (LString "                    kept path is printed. A native build split over several objects\n")) (ELit (LString "                    (MEDAKA_PRELUDE_OBJ, MEDAKA_BUILD_UNITS=1) keeps only the entry's\n")) (ELit (LString "                    part; the printed line and the file say which. Env var\n")) (ELit (LString "                    MEDAKA_KEEP_IR=1 does the same for a build invoked by something\n")) (ELit (LString "                    else (e.g. a test harness)\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --stamp-build     bake build provenance into the binary: the project's git commit\n")) (ELit (LString "                    (with a -dirty suffix on a modified tree), the fingerprint of\n")) (ELit (LString "                    the compiler that built it, and the UTC build date, read back at\n")) (ELit (LString "                    run time through buildCommit/buildFingerprint/buildDate. Without\n")) (ELit (LString "                    it those three read \"\", which is what every other build path\n")) (ELit (LString "                    links; a field that cannot be derived is stamped empty\n")) (ELit (LString "  --no-confine      build a binary that does not hold itself with the kernel. By\n")) (ELit (LString "                    default a native binary gives the kernel, before `main` runs,\n")) (ELit (LString "                    what its `main` is checked to perform, and the kernel holds the\n")) (ELit (LString "                    program, the programs it starts and the foreign code it calls to that\n")) (ELit (LString "                    (Linux 6.2 or later; elsewhere the binary runs without it).\n")) (ELit (LString "                    MEDAKA_CONFINE=off does the same for one run of a binary, and\n")) (ELit (LString "                    MEDAKA_CONFINE=require makes it refuse to run where the kernel\n")) (ELit (LString "                    cannot hold it. A binary built with this flag reads neither\n")) (ELit (LString "  --regions <file>  make each function the placement file <file> lists a region\n")) (ELit (LString "                    site. Without the flag the placement beside the program is\n")) (ELit (LString "                    read when there is one: <file.mdk> with `.regions.toml` in\n")) (ELit (LString "                    place of `.mdk`, which `medaka regions` writes. A region opens\n")) (ELit (LString "                    at a site when the binary runs under MEDAKA_REGIONS=1. A site\n")) (ELit (LString "                    holds its function's stack frame until the call returns, so\n")) (ELit (LString "                    name no function a loop enters again through a function value\n")) (ELit (LString "                    or a method (`medaka regions` leaves those out). Native builds\n")) (ELit (LString "                    only\n")) (ELit (LString "  --no-regions      make no function a region site, whatever placement is beside\n")) (ELit (LString "                    the program\n")) (ELit (LString "  --emit-rt-obj <p> compile only runtime/medaka_rt.c to a reusable object at <p> (with\n")) (ELit (LString "                    the same flags a normal link uses, including ThinLTO bitcode by\n")) (ELit (LString "                    default) and exit; point MEDAKA_RT_OBJ at it to skip recompiling\n")) (ELit (LString "                    the runtime on every subsequent build. MEDAKA_RT_OBJ must be paired\n")) (ELit (LString "                    with the matching link mode (MEDAKA_NO_LTO set for both, or for\n")) (ELit (LString "                    neither) — a mismatch either fails to link or silently loses\n")) (ELit (LString "                    ThinLTO's inlining\n")) (ELit (LString "  --emit-prelude-obj <p>\n")) (ELit (LString "                    compile only stdlib/core.mdk to a reusable object at <p> (with the\n")) (ELit (LString "                    same flags a normal link uses) and exit; point MEDAKA_PRELUDE_OBJ at\n")) (ELit (LString "                    it to skip re-optimising the prelude on every subsequent build.\n")) (ELit (LString "                    Opt-in: separate objects cannot inline the prelude into user code\n")) (ELit (LString "\n")) (ELit (LString "runtime object cache (ON by default):\n")) (ELit (LString "  Every native build links a compiled runtime/medaka_rt.c. Rather than recompile\n")) (ELit (LString "  it each time (~0.76s), build caches the object, keyed on a hash of the .c\n")) (ELit (LString "  source, the C compiler and its version, and the exact compile flags, so a\n")) (ELit (LString "  changed runtime or compiler never reuses a stale object.\n")) (ELit (LString "  Location (first that applies): $MEDAKA_CACHE_DIR, else\n")) (ELit (LString "  $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka.\n")) (ELit (LString "  MEDAKA_NO_OBJ_CACHE=1  disable the cache; compile medaka_rt.c inline every build\n")) (ELit (LString "  MEDAKA_CACHE_DIR=<d>   put the cache somewhere else (e.g. a per-CI-job scratch dir)\n")) (ELit (LString "  An explicit MEDAKA_RT_OBJ still wins over the cache. Every cache failure is\n")) (ELit (LString "  fail-open: build falls back to the inline compile, never to an error.\n")) (ELit (LString "  The same directory's `pkg/` holds the git dependencies `medaka fetch` fills; build only reads it.\n")) (ELit (LString "\n")) (ELit (LString "MEDAKA_NO_LTO=1 (any non-empty value): force the plain link instead of the\n")) (ELit (LString "  default ThinLTO link. For a consumer that needs a NATIVE runtime object\n")) (ELit (LString "  (which `ld -r` can merge and ThinLTO bitcode cannot), e.g.\n")) (ELit (LString "  test/diff_compiler_llvm_ffi.sh and the memcheck probe in\n")) (ELit (LString "  pds/test/constant_time_signing.sh. Set it for both the build that emits\n")) (ELit (LString "  the object and the build that links it.\n")) (ELit (LString "\n")) (ELit (LString "MEDAKA_NO_LLD=1 (any non-empty value): a link that is not ThinLTO's is the\n")) (ELit (LString "  system linker's. Without it such a link takes the lld that stands beside\n")) (ELit (LString "  clang, when one does (not on macOS).\n"))))))
(DTypeSig false "defaultOutPath" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defaultOutPath" ((PCon "TNative") (PVar "input")) (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "input"))))
(DFunDef false "defaultOutPath" ((PCon "TWasm") (PVar "input")) (EBinOp "++" (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "input"))) (ELit (LString ".wasm"))))
(DTypeSig false "parseBuildArgs" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildRequest"))))
(DFunDef false "parseBuildArgs" ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "buildTargetOf") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "finishBuildArgs") (EFieldAccess (EVar "a") "positionals")) (EApp (EApp (EVar "lastValue") (ELit (LString "-o"))) (EVar "a"))) (EVar "target")))))
(DTypeSig false "buildTargetOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))
(DFunDef false "buildTargetOf" ((PCon "None")) (EApp (EVar "Ok") (EVar "TNative")))
(DFunDef false "buildTargetOf" ((PCon "Some" (PVar "v"))) (EApp (EVar "parseTarget") (EVar "v")))
(DTypeSig false "parseTarget" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))
(DFunDef false "parseTarget" ((PVar "name")) (EMatch (EApp (EVar "lookupProfile") (EVar "name")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "error: ")) (EVar "m")))) (arm (PCon "Ok" (PVar "p")) () (EMatch (EApp (EVar "profileBackend") (EVar "p")) (arm (PCon "BackendLlvm") () (EApp (EVar "Ok") (EVar "TNative"))) (arm (PCon "BackendWasmgc") () (EApp (EVar "Ok") (EVar "TWasm"))) (arm (PCon "BackendEval") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is not buildable (buildable: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "buildableNames")))) (ELit (LString ")")))))))))
(DTypeSig true "selectBuildProfile" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))))
(DFunDef false "selectBuildProfile" ((PVar "a") (PVar "input")) (ELet false (PVar "flag") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flag")) (EApp (EVar "buildStdlibDir") (ELit LUnit))) (EVar "input"))) (ELam ((PVar "selected")) (ELet false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString "llvm/native-posix"))) (EApp (EApp (EVar "map") (EVar "profileName")) (EVar "selected"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "error: ")) (EVar "$sec$s")))) (EApp (EVar "lookupProfile") (EVar "name")))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTarget") (EVar "name"))) (ELam ((PVar "target")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EApp (EVar "Some") (EVar "p"))) (EApp (EVar "Ok") (EVar "target"))))))))))))
(DTypeSig false "buildStdlibDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "buildStdlibDir" ((PLit LUnit)) (EBinOp "++" (EApp (EVar "installedRoot") (ELit LUnit)) (ELit (LString "/stdlib"))))
(DTypeSig false "buildRegionFunctions" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "BuildTarget") (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "buildRegionFunctions" ((PVar "refuse") (PVar "target") (PVar "a") (PVar "input")) (EBlock (DoLet false false (PVar "asked") (EMatch (ETuple (EVar "target") (EApp (EApp (EVar "flag") (ELit (LString "--no-regions"))) (EVar "a")) (EApp (EApp (EVar "lastValue") (ELit (LString "--regions"))) (EVar "a"))) (arm (PTuple PWild (PCon "True") (PCon "Some" PWild)) () (EApp (EVar "Err") (ELit (LString "--regions and --no-regions cannot both be given")))) (arm (PTuple (PCon "TWasm") PWild (PCon "Some" PWild)) () (EApp (EVar "Err") (ELit (LString "--regions places region sites in a native build, and this build's target is WasmGC, which has no regions")))) (arm (PTuple (PCon "TWasm") PWild (PCon "None")) () (EApp (EVar "Ok") (EVar "RegionsNone"))) (arm (PTuple (PCon "TNative") (PCon "True") (PCon "None")) () (EApp (EVar "Ok") (EVar "RegionsNone"))) (arm (PTuple (PCon "TNative") (PCon "False") (PCon "Some" (PVar "path"))) () (EApp (EVar "Ok") (EApp (EVar "RegionsFrom") (EVar "path")))) (arm (PTuple (PCon "TNative") (PCon "False") (PCon "None")) () (EApp (EVar "Ok") (EVar "RegionsByDefault"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "$core.andThen") (EVar "asked")) (ELam ((PVar "ask")) (EApp (EApp (EVar "regionFunctionsFor") (EVar "ask")) (EVar "input"))))) (DoExpr (EMatch (EVar "names") (arm (PCon "Ok" (PVar "switch")) () (EVar "switch")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "None"))))))))
(DTypeSig false "refuseBuildJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "refuseBuildJson" ((PVar "input") (PVar "why")) (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EVar "why")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "buildTargetOrDie" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildTarget")))))
(DFunDef false "buildTargetOrDie" ((PVar "a") (PVar "input")) (EMatch (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input")) (arm (PCon "Ok" (PVar "target")) () (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EVar "msg"))) (DoExpr (EVar "TNative"))))))
(DData Private "BuildRequest" () ((variant "BuildRequest" (ConNamed (field "brInput" (TyCon "String")) (field "brOutput" (TyApp (TyCon "Option") (TyCon "String"))) (field "brTarget" (TyCon "BuildTarget"))))) ())
(DTypeSig false "finishBuildArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "BuildTarget") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildRequest"))))))
(DFunDef false "finishBuildArgs" ((PList) PWild PWild) (EApp (EVar "Err") (ELit (LString "usage: medaka build [--target <profile>] <file.mdk> [-o <out>]"))))
(DFunDef false "finishBuildArgs" ((PList (PVar "input")) (PVar "out") (PVar "target")) (EApp (EVar "Ok") (ERecordCreate "BuildRequest" ((fa "brInput" (EApp (EVar "typedFile") (EVar "input"))) (fa "brOutput" (EVar "out")) (fa "brTarget" (EVar "target"))))))
(DFunDef false "finishBuildArgs" (PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "error: medaka build takes exactly one input file"))))
(DTypeSig false "cjBuildFailedJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "cjBuildFailedJson" ((PVar "target") (PVar "msg")) (EApp (EVar "cjAllToJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "RBuildFailed"))) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "None")) (EVar "Alone")))))))))
(DTypeSig false "runBuildJsonCmd" (TyFun (TyCon "Args") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "BuildTarget") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runBuildJsonCmd" ((PVar "a") (PVar "allowInternal") (PVar "root") (PVar "stdlibDir") (PVar "input") (PVar "outOpt") (PVar "target")) (EMatch (EApp (EVar "readTargetE") (EVar "input")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjSourceReadJson") (EVar "input")) (EVar "e")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "entrySrc")) () (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoLet false false (PVar "notices") (EApp (EApp (EVar "jsonPreludeNotices") (EVar "target")) (EVar "prelude"))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (DoLet false false (PVar "cc") (EApp (EVar "buildCc") (ELit LUnit))) (DoLet false false (PVar "keepIrCli") (EApp (EApp (EVar "flag") (ELit (LString "--keep-ir"))) (EVar "a"))) (DoLet false false (PVar "stampBuild") (EApp (EApp (EVar "flag") (ELit (LString "--stamp-build"))) (EVar "a"))) (DoLet false false (PVar "outPath") (EApp (EVar "asArgument") (EMatch (EVar "outOpt") (arm (PCon "Some" (PVar "o")) () (EVar "o")) (arm (PCon "None") () (EApp (EApp (EVar "defaultOutPath") (EVar "target")) (EVar "input")))))) (DoLet false false (PVar "ask") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EVar "allowInternal")) (fa "askDiagJson" (EVar "True"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "target")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EVar "medaka")) (fa "bpCc" (EVar "cc")) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "outPath"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EVar "keepIrCli")) (fa "boQuietEmit" (EVar "True")) (fa "boStamp" (EVar "stampBuild")) (fa "boConfine" (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--no-confine"))) (EVar "a")))) (fa "boRegionFunctions" (EApp (EApp (EApp (EApp (EVar "buildRegionFunctions") (EApp (EVar "refuseBuildJson") (EVar "input"))) (EVar "target")) (EVar "a")) (EVar "input")))))) (EApp (EVar "Some") (EVar "ask"))) (arm (PCon "Ok" (PVar "rep")) () (EMatch (EFieldAccess (EVar "rep") "diagEnvelope") (arm (PCon "Some" (PTuple (PVar "entry") (PVar "envelope"))) () (EApp (EVar "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "entry")) (EFieldAccess (EVar "rep") "notes")) (EVar "envelope"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (ELit (LString "error: the emitter wrote no diagnostics envelope; an emitter built from an older medaka does not write one")))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (arm (PCon "Err" (PVar "rep")) () (EMatch (EFieldAccess (EVar "rep") "diagEnvelope") (arm (PCon "Some" (PTuple (PVar "entry") (PVar "envelope"))) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "entry")) (EFieldAccess (EVar "rep") "notes")) (EVar "envelope"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "failure") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EApp (EVar "ppBuildReport") (ERecordUpdate (EVar "rep") ((fa "notes" (EListLit))))))) (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "input")) (EFieldAccess (EVar "rep") "notes")) (EVar "failure"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))))))))
(DTypeSig false "jsonPreludeNotices" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "jsonPreludeNotices" ((PVar "target") (PVar "prelude")) (EBlock (DoLet false false (PVar "staged") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stage") (ELam ((PVar "field")) (EApp (EVar "Some") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "staged")) (EBinOp "++" (EFieldAccess (EVar "staged") "value") (EListLit (ETuple (EVar "field") (EVar "msg"))))))))) (DoLet false false (PVar "trees") (EMatch (EVar "target") (arm (PCon "TNative") () (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (arm (PCon "TWasm") () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EApp (EVar "stage") (ELit (LString "stalePreludeTrees")))) (EVar "trees"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EApp (EVar "stage") (ELit (LString "stalePreludeDecls")))) (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "prelude"))))) (DoExpr (EFieldAccess (EVar "staged") "value"))))
(DTypeSig false "withPreludeFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withPreludeFields" ((PList) (PVar "envelope")) (EVar "envelope"))
(DFunDef false "withPreludeFields" ((PVar "notices") (PVar "envelope")) (EMatch (EApp (EVar "parseJson") (EVar "envelope")) (arm (PCon "Ok" (PCon "JObject" (PVar "pairs"))) () (EApp (EVar "render") (EApp (EVar "jObject") (EBinOp "++" (EApp (EVar "toList") (EVar "pairs")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "field") (PVar "msg"))) (ETuple (EVar "field") (EApp (EVar "JString") (EVar "msg"))))) (EVar "notices")))))) (arm PWild () (EVar "envelope"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "reportDecls" false) (mem "dieMsg" false) (mem "reportChildTrees" false) (mem "cjSourceReadJson" false))))
(DUse false (UseGroup ("fs") ((mem "isDir" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "runBuild" false))))
(DUse false (UseGroup ("driver" "build_report") ((mem "ppBuildReport" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildTarget" true) (mem "BuildPaths" true) (mem "BuildOptions" true) (mem "defaultBuildOptions" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false))))
(DUse false (UseGroup ("driver" "region_placement") ((mem "RegionAsk" true) (mem "regionFunctionsFor" false))))
(DUse false (UseGroup ("driver" "prelude_object") ((mem "emitPreludeObj" false))))
(DUse false (UseGroup ("driver" "runtime_object") ((mem "emitRtObj" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "SideFile" true) (mem "staleLine" false) (mem "checkPreludeElab" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinWith" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "asArgument" false) (mem "baseOf" false) (mem "chopExt" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false) (mem "emitTotal" false) (mem "perfArm" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "selectProjectProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "Backend" true) (mem "buildableNames" false) (mem "lookupProfile" false) (mem "profileBackend" false) (mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "flag" false) (mem "flagValue" false) (mem "lastValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readOnceFault" false) (mem "readTargetE" false) (mem "unreadableLine" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "typedFile" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" true) (mem "envelopeWithNotes" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false) (mem "parse" false "parseJson"))))
(DTypeSig false "buildArgSpec" (TyCon "ArgSpec"))
(DFunDef false "buildArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "build"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--keep-ir")))) (ELit (LString "keep the emitted IR beside the output"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stamp-build")))) (ELit (LString "stamp the commit, compiler fingerprint and build date into the binary"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-confine")))) (ELit (LString "build a binary that does not hold itself to its manifest with the kernel"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-regions")))) (ELit (LString "make no function a region site"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "output path for the binary"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--regions")))) (ELit (LString "PATH"))) (ELit (LString "placement file whose functions are made region sites"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "PROFILE"))) (ELit (LString "target profile to build for"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--emit-rt-obj")))) (ELit (LString "PATH"))) (ELit (LString "precompile the C runtime to an object"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--emit-prelude-obj")))) (ELit (LString "PATH"))) (ELit (LString "precompile the prelude to an object")))))))
(DTypeSig true "runBuildCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildCmd" ((PVar "argv")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "--help"))) (EVar "argv")) (EApp (EApp (EVar "contains") (ELit (LString "-h"))) (EVar "argv"))) (EApp (EVar "buildUsage") (ELit LUnit)) (EApp (EVar "runBuildModes") (EApp (EApp (EVar "requireArgs") (EVar "buildArgSpec")) (EVar "argv")))))
(DTypeSig false "runBuildModes" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildModes" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--emit-rt-obj"))) (EVar "a")) (arm (PCon "Some" (PVar "objPath")) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "cc") (EApp (EVar "buildCc") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "emitRtObj") (EVar "cc")) (EVar "root")) (EVar "objPath")) (arm (PCon "Ok" (PVar "rep")) () (EApp (EDictApp "println") (EApp (EVar "ppBuildReport") (EVar "rep")))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--emit-prelude-obj"))) (EVar "a")) (arm (PCon "Some" (PVar "objPath")) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "cc") (EApp (EVar "buildCc") (ELit LUnit))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "./medaka")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "emitPreludeObj") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "objPath")) (arm (PCon "Ok" (PVar "rep")) () (EApp (EDictApp "println") (EApp (EVar "ppBuildReport") (EVar "rep")))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a")) (EApp (EVar "runBuildJsonEntry") (EVar "a")) (EApp (EVar "runBuildPlainCmd") (EVar "a"))))))))
(DTypeSig false "runBuildPlainCmd" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildPlainCmd" ((PVar "a")) (EBlock (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "parseBuildArgs") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PRec "BuildRequest" ((rf "brInput" (PVar "input")) (rf "brOutput" (PVar "outOpt"))) false)) () (EMatch (EApp (EApp (EVar "buildInputFault") (ELit (LString "build"))) (EVar "input")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "dieMsg") (EVar "why"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "buildTargetOrDie") (EVar "a")) (EVar "input"))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (DoLet false false (PVar "cc") (EApp (EVar "buildCc") (ELit LUnit))) (DoLet false false (PVar "inputAbs") (EVar "input")) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoLet false false (PVar "keepIrCli") (EApp (EApp (EVar "flag") (ELit (LString "--keep-ir"))) (EVar "a"))) (DoLet false false (PVar "stampBuild") (EApp (EApp (EVar "flag") (ELit (LString "--stamp-build"))) (EVar "a"))) (DoLet false false (PVar "outPath") (EApp (EVar "asArgument") (EMatch (EVar "outOpt") (arm (PCon "Some" (PVar "o")) () (EVar "o")) (arm (PCon "None") () (EApp (EApp (EVar "defaultOutPath") (EVar "target")) (EVar "input")))))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoExpr (EApp (EApp (EVar "nativeTreesReport") (EVar "target")) (EVar "prelude"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "target")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EVar "medaka")) (fa "bpCc" (EVar "cc")) (fa "bpInput" (EVar "inputAbs")) (fa "bpOut" (EVar "outPath"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EVar "keepIrCli")) (fa "boStamp" (EVar "stampBuild")) (fa "boConfine" (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--no-confine"))) (EVar "a")))) (fa "boRegionFunctions" (EApp (EApp (EApp (EApp (EVar "buildRegionFunctions") (EVar "dieMsg")) (EVar "target")) (EVar "a")) (EVar "input")))))) (EApp (EVar "Some") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EVar "allowInternal")) (fa "askDiagJson" (EVar "False")))))) (arm (PCon "Ok" (PVar "rep")) () (EBlock (DoLet false false (PVar "perfTEmit") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit"))) (EBinOp "-" (EVar "perfTEmit") (EVar "perfT0"))) (EVar "input"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTEmit") (EVar "perfT0")))) (DoExpr (EApp (EDictApp "println") (EApp (EVar "ppBuildReport") (EVar "rep")))))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep"))))))))))))))))))
(DTypeSig true "buildInputFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "buildInputFault" ((PVar "verb") (PVar "input")) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "input"))) (EApp (EVar "Some") (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (ELit (LString "error: no such file: ")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ""))))) (EIf (EBinOp "==" (EApp (EVar "isDir") (EVar "input")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": Is a directory")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EVar "readOnceFault") (EVar "input"))))))
(DTypeSig false "nativeTreesReport" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "nativeTreesReport" ((PCon "TNative") (PVar "prelude")) (EApp (EVar "reportChildTrees") (EVar "prelude")))
(DFunDef false "nativeTreesReport" ((PCon "TWasm") (PVar "prelude")) (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))
(DTypeSig false "runBuildJsonEntry" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildJsonEntry" ((PVar "a")) (EMatch (EApp (EVar "parseBuildArgs") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjBuildFailedJson") (ELit (LString ""))) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PRec "BuildRequest" ((rf "brInput" (PVar "input")) (rf "brOutput" (PVar "outOpt"))) false)) () (EMatch (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjBuildFailedJson") (ELit (LString ""))) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "target")) () (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runBuildJsonCmd") (EVar "a")) (EVar "allowInternal")) (EVar "root")) (EVar "stdlibDir")) (EVar "input")) (EVar "outOpt")) (EVar "target")))))))))
(DTypeSig false "buildUsage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildUsage" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "usage: medaka build [--target <profile>] <file.mdk> [-o <out>] [--keep-ir] [--allow-internal] [--json] [--stamp-build] [--no-confine] [--regions <file>] [--no-regions]\n")) (ELit (LString "\n")) (ELit (LString "  -o <out>          output path for the binary (default: <file> with its extension dropped)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  --target <profile> target profile, one of: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "buildableNames")))) (ELit (LString "\n"))) (ELit (LString "                    (default: [target] profile in medaka.toml, else llvm/native-posix).\n")) (ELit (LString "                    The program is checked against the profile before it is lowered;\n")) (ELit (LString "                    its backend picks the emitter (LLVM + clang, or WasmGC + wasm-tools)\n")) (ELit (LString "  --json            emit the {\"files\":[...]} structured-diagnostics envelope (same\n")) (ELit (LString "                    schema as `medaka check --json`) instead of human text; a genuine\n")) (ELit (LString "                    build-stage (emitter/clang) failure carries code R-BUILD-FAILED\n")) (ELit (LString "  --keep-ir         keep the emitted IR (.ll for native, .wat for wasm) at <out>.ll/.wat\n")) (ELit (LString "                    instead of discarding it with the build's scratch directory; the\n")) (ELit (LString "                    kept path is printed. A native build split over several objects\n")) (ELit (LString "                    (MEDAKA_PRELUDE_OBJ, MEDAKA_BUILD_UNITS=1) keeps only the entry's\n")) (ELit (LString "                    part; the printed line and the file say which. Env var\n")) (ELit (LString "                    MEDAKA_KEEP_IR=1 does the same for a build invoked by something\n")) (ELit (LString "                    else (e.g. a test harness)\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --stamp-build     bake build provenance into the binary: the project's git commit\n")) (ELit (LString "                    (with a -dirty suffix on a modified tree), the fingerprint of\n")) (ELit (LString "                    the compiler that built it, and the UTC build date, read back at\n")) (ELit (LString "                    run time through buildCommit/buildFingerprint/buildDate. Without\n")) (ELit (LString "                    it those three read \"\", which is what every other build path\n")) (ELit (LString "                    links; a field that cannot be derived is stamped empty\n")) (ELit (LString "  --no-confine      build a binary that does not hold itself with the kernel. By\n")) (ELit (LString "                    default a native binary gives the kernel, before `main` runs,\n")) (ELit (LString "                    what its `main` is checked to perform, and the kernel holds the\n")) (ELit (LString "                    program, the programs it starts and the foreign code it calls to that\n")) (ELit (LString "                    (Linux 6.2 or later; elsewhere the binary runs without it).\n")) (ELit (LString "                    MEDAKA_CONFINE=off does the same for one run of a binary, and\n")) (ELit (LString "                    MEDAKA_CONFINE=require makes it refuse to run where the kernel\n")) (ELit (LString "                    cannot hold it. A binary built with this flag reads neither\n")) (ELit (LString "  --regions <file>  make each function the placement file <file> lists a region\n")) (ELit (LString "                    site. Without the flag the placement beside the program is\n")) (ELit (LString "                    read when there is one: <file.mdk> with `.regions.toml` in\n")) (ELit (LString "                    place of `.mdk`, which `medaka regions` writes. A region opens\n")) (ELit (LString "                    at a site when the binary runs under MEDAKA_REGIONS=1. A site\n")) (ELit (LString "                    holds its function's stack frame until the call returns, so\n")) (ELit (LString "                    name no function a loop enters again through a function value\n")) (ELit (LString "                    or a method (`medaka regions` leaves those out). Native builds\n")) (ELit (LString "                    only\n")) (ELit (LString "  --no-regions      make no function a region site, whatever placement is beside\n")) (ELit (LString "                    the program\n")) (ELit (LString "  --emit-rt-obj <p> compile only runtime/medaka_rt.c to a reusable object at <p> (with\n")) (ELit (LString "                    the same flags a normal link uses, including ThinLTO bitcode by\n")) (ELit (LString "                    default) and exit; point MEDAKA_RT_OBJ at it to skip recompiling\n")) (ELit (LString "                    the runtime on every subsequent build. MEDAKA_RT_OBJ must be paired\n")) (ELit (LString "                    with the matching link mode (MEDAKA_NO_LTO set for both, or for\n")) (ELit (LString "                    neither) — a mismatch either fails to link or silently loses\n")) (ELit (LString "                    ThinLTO's inlining\n")) (ELit (LString "  --emit-prelude-obj <p>\n")) (ELit (LString "                    compile only stdlib/core.mdk to a reusable object at <p> (with the\n")) (ELit (LString "                    same flags a normal link uses) and exit; point MEDAKA_PRELUDE_OBJ at\n")) (ELit (LString "                    it to skip re-optimising the prelude on every subsequent build.\n")) (ELit (LString "                    Opt-in: separate objects cannot inline the prelude into user code\n")) (ELit (LString "\n")) (ELit (LString "runtime object cache (ON by default):\n")) (ELit (LString "  Every native build links a compiled runtime/medaka_rt.c. Rather than recompile\n")) (ELit (LString "  it each time (~0.76s), build caches the object, keyed on a hash of the .c\n")) (ELit (LString "  source, the C compiler and its version, and the exact compile flags, so a\n")) (ELit (LString "  changed runtime or compiler never reuses a stale object.\n")) (ELit (LString "  Location (first that applies): $MEDAKA_CACHE_DIR, else\n")) (ELit (LString "  $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka.\n")) (ELit (LString "  MEDAKA_NO_OBJ_CACHE=1  disable the cache; compile medaka_rt.c inline every build\n")) (ELit (LString "  MEDAKA_CACHE_DIR=<d>   put the cache somewhere else (e.g. a per-CI-job scratch dir)\n")) (ELit (LString "  An explicit MEDAKA_RT_OBJ still wins over the cache. Every cache failure is\n")) (ELit (LString "  fail-open: build falls back to the inline compile, never to an error.\n")) (ELit (LString "  The same directory's `pkg/` holds the git dependencies `medaka fetch` fills; build only reads it.\n")) (ELit (LString "\n")) (ELit (LString "MEDAKA_NO_LTO=1 (any non-empty value): force the plain link instead of the\n")) (ELit (LString "  default ThinLTO link. For a consumer that needs a NATIVE runtime object\n")) (ELit (LString "  (which `ld -r` can merge and ThinLTO bitcode cannot), e.g.\n")) (ELit (LString "  test/diff_compiler_llvm_ffi.sh and the memcheck probe in\n")) (ELit (LString "  pds/test/constant_time_signing.sh. Set it for both the build that emits\n")) (ELit (LString "  the object and the build that links it.\n")) (ELit (LString "\n")) (ELit (LString "MEDAKA_NO_LLD=1 (any non-empty value): a link that is not ThinLTO's is the\n")) (ELit (LString "  system linker's. Without it such a link takes the lld that stands beside\n")) (ELit (LString "  clang, when one does (not on macOS).\n"))))))
(DTypeSig false "defaultOutPath" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defaultOutPath" ((PCon "TNative") (PVar "input")) (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "input"))))
(DFunDef false "defaultOutPath" ((PCon "TWasm") (PVar "input")) (EBinOp "++" (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "input"))) (ELit (LString ".wasm"))))
(DTypeSig false "parseBuildArgs" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildRequest"))))
(DFunDef false "parseBuildArgs" ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "buildTargetOf") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "finishBuildArgs") (EFieldAccess (EVar "a") "positionals")) (EApp (EApp (EVar "lastValue") (ELit (LString "-o"))) (EVar "a"))) (EVar "target")))))
(DTypeSig false "buildTargetOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))
(DFunDef false "buildTargetOf" ((PCon "None")) (EApp (EVar "Ok") (EVar "TNative")))
(DFunDef false "buildTargetOf" ((PCon "Some" (PVar "v"))) (EApp (EVar "parseTarget") (EVar "v")))
(DTypeSig false "parseTarget" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))
(DFunDef false "parseTarget" ((PVar "name")) (EMatch (EApp (EVar "lookupProfile") (EVar "name")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "error: ")) (EVar "m")))) (arm (PCon "Ok" (PVar "p")) () (EMatch (EApp (EVar "profileBackend") (EVar "p")) (arm (PCon "BackendLlvm") () (EApp (EVar "Ok") (EVar "TNative"))) (arm (PCon "BackendWasmgc") () (EApp (EVar "Ok") (EVar "TWasm"))) (arm (PCon "BackendEval") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is not buildable (buildable: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "buildableNames")))) (ELit (LString ")")))))))))
(DTypeSig true "selectBuildProfile" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))))
(DFunDef false "selectBuildProfile" ((PVar "a") (PVar "input")) (ELet false (PVar "flag") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flag")) (EApp (EVar "buildStdlibDir") (ELit LUnit))) (EVar "input"))) (ELam ((PVar "selected")) (ELet false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString "llvm/native-posix"))) (EApp (EApp (EMethodRef "map") (EVar "profileName")) (EVar "selected"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "error: ")) (EVar "$sec$s")))) (EApp (EVar "lookupProfile") (EVar "name")))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTarget") (EVar "name"))) (ELam ((PVar "target")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EApp (EVar "Some") (EVar "p"))) (EApp (EVar "Ok") (EVar "target"))))))))))))
(DTypeSig false "buildStdlibDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "buildStdlibDir" ((PLit LUnit)) (EBinOp "++" (EApp (EVar "installedRoot") (ELit LUnit)) (ELit (LString "/stdlib"))))
(DTypeSig false "buildRegionFunctions" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "BuildTarget") (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "buildRegionFunctions" ((PVar "refuse") (PVar "target") (PVar "a") (PVar "input")) (EBlock (DoLet false false (PVar "asked") (EMatch (ETuple (EVar "target") (EApp (EApp (EVar "flag") (ELit (LString "--no-regions"))) (EVar "a")) (EApp (EApp (EVar "lastValue") (ELit (LString "--regions"))) (EVar "a"))) (arm (PTuple PWild (PCon "True") (PCon "Some" PWild)) () (EApp (EVar "Err") (ELit (LString "--regions and --no-regions cannot both be given")))) (arm (PTuple (PCon "TWasm") PWild (PCon "Some" PWild)) () (EApp (EVar "Err") (ELit (LString "--regions places region sites in a native build, and this build's target is WasmGC, which has no regions")))) (arm (PTuple (PCon "TWasm") PWild (PCon "None")) () (EApp (EVar "Ok") (EVar "RegionsNone"))) (arm (PTuple (PCon "TNative") (PCon "True") (PCon "None")) () (EApp (EVar "Ok") (EVar "RegionsNone"))) (arm (PTuple (PCon "TNative") (PCon "False") (PCon "Some" (PVar "path"))) () (EApp (EVar "Ok") (EApp (EVar "RegionsFrom") (EVar "path")))) (arm (PTuple (PCon "TNative") (PCon "False") (PCon "None")) () (EApp (EVar "Ok") (EVar "RegionsByDefault"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "$core.andThen") (EVar "asked")) (ELam ((PVar "ask")) (EApp (EApp (EVar "regionFunctionsFor") (EVar "ask")) (EVar "input"))))) (DoExpr (EMatch (EVar "names") (arm (PCon "Ok" (PVar "switch")) () (EVar "switch")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "None"))))))))
(DTypeSig false "refuseBuildJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "refuseBuildJson" ((PVar "input") (PVar "why")) (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EVar "why")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "buildTargetOrDie" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildTarget")))))
(DFunDef false "buildTargetOrDie" ((PVar "a") (PVar "input")) (EMatch (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input")) (arm (PCon "Ok" (PVar "target")) () (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EVar "msg"))) (DoExpr (EVar "TNative"))))))
(DData Private "BuildRequest" () ((variant "BuildRequest" (ConNamed (field "brInput" (TyCon "String")) (field "brOutput" (TyApp (TyCon "Option") (TyCon "String"))) (field "brTarget" (TyCon "BuildTarget"))))) ())
(DTypeSig false "finishBuildArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "BuildTarget") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildRequest"))))))
(DFunDef false "finishBuildArgs" ((PList) PWild PWild) (EApp (EVar "Err") (ELit (LString "usage: medaka build [--target <profile>] <file.mdk> [-o <out>]"))))
(DFunDef false "finishBuildArgs" ((PList (PVar "input")) (PVar "out") (PVar "target")) (EApp (EVar "Ok") (ERecordCreate "BuildRequest" ((fa "brInput" (EApp (EVar "typedFile") (EVar "input"))) (fa "brOutput" (EVar "out")) (fa "brTarget" (EVar "target"))))))
(DFunDef false "finishBuildArgs" (PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "error: medaka build takes exactly one input file"))))
(DTypeSig false "cjBuildFailedJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "cjBuildFailedJson" ((PVar "target") (PVar "msg")) (EApp (EVar "cjAllToJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "RBuildFailed"))) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "None")) (EVar "Alone")))))))))
(DTypeSig false "runBuildJsonCmd" (TyFun (TyCon "Args") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "BuildTarget") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runBuildJsonCmd" ((PVar "a") (PVar "allowInternal") (PVar "root") (PVar "stdlibDir") (PVar "input") (PVar "outOpt") (PVar "target")) (EMatch (EApp (EVar "readTargetE") (EVar "input")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjSourceReadJson") (EVar "input")) (EVar "e")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "entrySrc")) () (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoLet false false (PVar "notices") (EApp (EApp (EVar "jsonPreludeNotices") (EVar "target")) (EVar "prelude"))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (DoLet false false (PVar "cc") (EApp (EVar "buildCc") (ELit LUnit))) (DoLet false false (PVar "keepIrCli") (EApp (EApp (EVar "flag") (ELit (LString "--keep-ir"))) (EVar "a"))) (DoLet false false (PVar "stampBuild") (EApp (EApp (EVar "flag") (ELit (LString "--stamp-build"))) (EVar "a"))) (DoLet false false (PVar "outPath") (EApp (EVar "asArgument") (EMatch (EVar "outOpt") (arm (PCon "Some" (PVar "o")) () (EVar "o")) (arm (PCon "None") () (EApp (EApp (EVar "defaultOutPath") (EVar "target")) (EVar "input")))))) (DoLet false false (PVar "ask") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EVar "allowInternal")) (fa "askDiagJson" (EVar "True"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "target")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EVar "medaka")) (fa "bpCc" (EVar "cc")) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "outPath"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EVar "keepIrCli")) (fa "boQuietEmit" (EVar "True")) (fa "boStamp" (EVar "stampBuild")) (fa "boConfine" (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--no-confine"))) (EVar "a")))) (fa "boRegionFunctions" (EApp (EApp (EApp (EApp (EVar "buildRegionFunctions") (EApp (EVar "refuseBuildJson") (EVar "input"))) (EVar "target")) (EVar "a")) (EVar "input")))))) (EApp (EVar "Some") (EVar "ask"))) (arm (PCon "Ok" (PVar "rep")) () (EMatch (EFieldAccess (EVar "rep") "diagEnvelope") (arm (PCon "Some" (PTuple (PVar "entry") (PVar "envelope"))) () (EApp (EDictApp "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "entry")) (EFieldAccess (EVar "rep") "notes")) (EVar "envelope"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (ELit (LString "error: the emitter wrote no diagnostics envelope; an emitter built from an older medaka does not write one")))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (arm (PCon "Err" (PVar "rep")) () (EMatch (EFieldAccess (EVar "rep") "diagEnvelope") (arm (PCon "Some" (PTuple (PVar "entry") (PVar "envelope"))) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "entry")) (EFieldAccess (EVar "rep") "notes")) (EVar "envelope"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "failure") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EApp (EVar "ppBuildReport") (ERecordUpdate (EVar "rep") ((fa "notes" (EListLit))))))) (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "input")) (EFieldAccess (EVar "rep") "notes")) (EVar "failure"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))))))))
(DTypeSig false "jsonPreludeNotices" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "jsonPreludeNotices" ((PVar "target") (PVar "prelude")) (EBlock (DoLet false false (PVar "staged") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stage") (ELam ((PVar "field")) (EApp (EVar "Some") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "staged")) (EBinOp "++" (EFieldAccess (EVar "staged") "value") (EListLit (ETuple (EVar "field") (EVar "msg"))))))))) (DoLet false false (PVar "trees") (EMatch (EVar "target") (arm (PCon "TNative") () (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (arm (PCon "TWasm") () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EApp (EVar "stage") (ELit (LString "stalePreludeTrees")))) (EVar "trees"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EApp (EVar "stage") (ELit (LString "stalePreludeDecls")))) (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "prelude"))))) (DoExpr (EFieldAccess (EVar "staged") "value"))))
(DTypeSig false "withPreludeFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withPreludeFields" ((PList) (PVar "envelope")) (EVar "envelope"))
(DFunDef false "withPreludeFields" ((PVar "notices") (PVar "envelope")) (EMatch (EApp (EVar "parseJson") (EVar "envelope")) (arm (PCon "Ok" (PCon "JObject" (PVar "pairs"))) () (EApp (EVar "render") (EApp (EVar "jObject") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "pairs")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "field") (PVar "msg"))) (ETuple (EVar "field") (EApp (EVar "JString") (EVar "msg"))))) (EVar "notices")))))) (arm PWild () (EVar "envelope"))))
