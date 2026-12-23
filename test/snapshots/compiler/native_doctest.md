# META
source_lines=722
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/native_doctest.mdk — the NATIVE doctest execution engine
-- (Stage 2 of "make `medaka test` run natively", issue #81).
--
-- This native engine compiles the module under test — with its doctest bindings
-- appended — to a real native binary, runs it, and reports one rendered actual
-- per example. `test_doctests.mdk` selects it when native doctest execution is
-- requested.  It builds the probe for either backend (`tools/probe_backend.mdk`).
--
-- ── the contract ────────────────────────────────────────────────────────────
-- This is an ENGINE behind `doctest.mdk`'s `buildDetailsFrom` seam (Stage 1),
-- exactly like the interpreter arm in `test_doctests.mdk`.  Its whole obligation is
-- "one rendered actual per example, or one whole-file error".  It does NOT
-- decide pass/fail: `buildDetailsFrom` compares actual against expected.
--
-- ⚠️ THAT SPLIT IS LOAD-BEARING.  A compiled program that printed its own
-- `ok`/`FAIL` lines would let a miscompiled `String ==` mark its own homework
-- green — the precise class of bug this engine exists to catch.  The compiled
-- probe therefore only ever PRINTS VALUES; the driver judges them.
--
-- ── one build per FILE, not per example ─────────────────────────────────────
-- `medaka build` is clang-bound (seconds), and `stdlib/string.mdk` alone has 64
-- examples.  So the whole file becomes ONE program: the target's verbatim source
-- ++ every `__dt_i__` synth binding ++ a synthesized `main` that prints each
-- one, separated by sentinel lines the driver splits on.
--
-- VERBATIM source, not a printer round-trip: a round-trip would test the
-- printer as much as the backend, and any formatting divergence would land as a
-- doctest failure in a module that is fine.
--
-- APPENDED INTO THE TARGET'S OWN MODULE, not an importing entry module: doctests
-- routinely exercise module-PRIVATE names (`stdlib/string.mdk`'s do), which an
-- importer cannot see.  This mirrors what the interpreter arm already does with
-- `injectIntoLast` / the `__user__` decl list.
--
-- `tools/doctest.mdk` makes both forms of an example's binding, the source a
-- probe holds (`synthSrcNamed`) and the declarations the interpreter evaluates
-- (`buildSynthResults`), so that the two engines run one program.
--
-- ── the abort rule ──────────────────────────────────────────────────────────
-- If the probe binary dies partway (a panic in example 9 of 64), every example
-- after the last COMPLETE sentinel is reported `Errored` naming the abort — never
-- dropped, never counted as passing.  "This didn't run" must never look like
-- "this passed"; that is the failure mode the whole suite exists to prevent.
--
import support.path.{hostText, joinPath, baseOf}
import frontend.ast.{Decl(..)}
import driver.build_cmd.{
  makeTempDir,
  ScratchManifestError(..),
  ScratchProbe(..),
  scratchProbeManifest,
  cleanupTempDir,
  probeBuildPaths,
  BuildOptions(..),
  BuildReport,
  ppBuildReport,
  probeBuildOptions,
}
import driver.loader.{targetEntryRoots}
import support.util.{joinNl, splitNl}
import tools.probe_backend.{
  ProbeBackend(..),
  buildProbe,
  probeBuildFailure,
  probeBuiltHow,
  probeLabel,
  probeLineIn,
  probeLinksLibraries,
  probeNamed,
  runProbe,
}
import list.{dropWhile, mapWithIndex, span}
import string.{indexOf, startsWith, take}
import map as M
import tools.probe_transcript.{
  Chunk(..),
  Region(..),
  Section(..),
  Splice,
  chunksOf,
  coreAlias,
  declsStart,
  decodeValue,
  endTag,
  freshProbeNonce,
  firstNonEmptyLine,
  linesIn,
  lookupChunk,
  mintNonce,
  noSplice,
  noncedPrefix,
  probeNameNonce,
  runtimeAlias,
  runtimeDependencyName,
  runtimeDependencyPrefix,
  runtimeShimModule,
  sentinelLine,
  spliceAfter,
  tagsInOrder,
  valuePrintExprWith,
  withRegions,
  withTarget,
}
import tools.doctest.{
  Example,
  RunResult,
  DoctestBatch(..),
  buildDetailsFrom,
  exampleExpected,
  exampleLine,
  synthSrcNamed,
}

-- ── sentinels ───────────────────────────────────────────────────────────────
-- The transcript format itself — how a sentinel delimits a value and what makes
-- one complete — lives in `tools/probe_transcript.mdk`, shared with the
-- `test "…"` engine.  What is per-engine is the PREFIX, so neither engine can
-- read the other's transcript.

-- The per-run nonce `mintNonce` draws in `nativeRendered` — the target's
-- spliced-in source is fixed before that draw happens, so it cannot spell the
-- resulting prefix. See `probe_transcript.mdk`'s "the nonce".
sentinelBase : String
sentinelBase = "@@__mdk_native_doctest__@@"

-- Every tag this engine's probe prints, in the order it prints them — two per
-- example whose synth result is `Ok` (mirroring `mainLines`), its own and its
-- value's, then the terminator.
expectedTags : Int ->
  List Example ->
  List (Result String (List Decl)) ->
  List String
expectedTags _ [] _ = [endTag]
expectedTags _ (_ :: _) [] = [endTag]
expectedTags i (_ :: rest) ((Err _) :: srRest) =
  expectedTags (i + 1) rest srRest
expectedTags i (_ :: rest) ((Ok _) :: srRest) =
  intToString i :: valueTag i :: expectedTags (i + 1) rest srRest

-- The tag of example `i`'s value.  Its own tag, `i`, opens what the example
-- printed as it ran.
valueTag : Int -> String
valueTag i = "\{intToString i}.value"

-- A transcript carrying a sentinel line this engine did not write.  Rendered
-- values are printed quoted so a value cannot spell one; a module's own
-- top-level or doctest-expression output still can, and reaching here means one
-- did.  The whole file errors: no chunk in such a transcript is known to belong
-- to the example whose tag it wears.
forgedTranscript : ProbeBackend -> String
forgedTranscript backend =
  "\{probeLabel backend} doctest runner: the probe printed a sentinel line this engine did not write, so the transcript no longer says which example each value belongs to. No example was judged from it."

-- ── skips that must be LOUD ─────────────────────────────────────────────────
-- The prelude cannot run natively.  It is a whole-file error, so every
-- example is reported `Errored` with the reason and the file's summary line
-- reads `0/N passed (0 failed, N errors)`.  A silent skip would read exactly
-- like a pass, which is the one outcome this engine may never produce.
--
-- Ledger: `test/NATIVE-DOCTEST-EXCEPTIONS.txt`.
nativeSkipReason : ProbeBackend -> String -> List Decl -> Option String
nativeSkipReason backend target userDecls
  | dtProgramIsCore userDecls =
    Some
      "\{probeLabel backend} doctest runner: SKIPPED \{target} — it is the prelude itself, and `medaka build` cannot build stdlib/core.mdk as a program (issue #1334). No example was executed \{skippedHow backend}."
  | otherwise = None

-- Where the examples would have run, for the skip text.
skippedHow : ProbeBackend -> String
skippedHow NativeProbe = "natively"
skippedHow WasmProbe = "on wasm"
skippedHow VmProbe = "on the VM"

-- The prelude is the unique program declaring BOTH the `Ordering` data type and
-- the `Foldable` interface (same discriminator as `resolve.mdk`'s private copy).
dtProgramIsCore : List Decl -> Bool
dtProgramIsCore prog = dtHasOrdering prog && dtHasFoldable prog

dtHasOrdering : List Decl -> Bool
dtHasOrdering [] = False
dtHasOrdering ((DData { dataName = "Ordering" }) :: _) = True
dtHasOrdering (_ :: rest) = dtHasOrdering rest

dtHasFoldable : List Decl -> Bool
dtHasFoldable [] = False
dtHasFoldable ((DInterface { name = "Foldable", ... }) :: _) = True
dtHasFoldable (_ :: rest) = dtHasFoldable rest

-- ── entry point ─────────────────────────────────────────────────────────────
-- `target`/`tsrc` are the module under test and its verbatim source;
-- `userDecls` its desugared decls (only for the skip checks); `batch` is the
-- one the interpreter arm gets, so both engines judge the same example list
-- with the same indices.
--
-- The build environment (repo root, `medaka`, `CC`) is read here rather than
-- taken as parameters, mirroring `medaka build`'s own `runBuildPlainCmd`.
export
runNativeDoctests : ProbeBackend ->
  String ->
  String ->
  List Decl ->
  DoctestBatch ->
  <IO> RunResult
runNativeDoctests backend target tsrc userDecls batch =
  let DoctestBatch { examples, bindings } = batch
  let rendered = nativeRendered backend target tsrc userDecls examples bindings
  buildDetailsFrom rendered batch

-- The engine's obligation as data: Err = one whole-file failure, Ok = one
-- rendered actual per example (positionally aligned with `examples`).
nativeRendered : ProbeBackend ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> Result String (List (Result String String))
nativeRendered backend target tsrc userDecls examples synthResults =
  match nativeSkipReason backend target userDecls
    Some reason => Err reason
    None => match makeTempDir ()
      Err e =>
        Err
          "\{probeLabel backend} doctest runner: could not create a scratch directory: \{e}"
      Ok tmpDir =>
        -- The nonce is drawn HERE, before the probe source is written, so it
        -- reaches `runInTmp` in time to land in the generated code the target's
        -- own (already-fixed) source cannot see or influence.
        let nonce = freshProbeNonce (mintNonce ()) doctestProbePrefixes tsrc
        -- `rendered` is bound (and so fully forced — Medaka is strict) BEFORE the
        -- teardown, so the probe binary still exists while it runs.  Same shape as
        -- `build_cmd.mdk`'s `runBuildNative`.
        let rendered =
          runInTmp backend target tsrc examples synthResults tmpDir nonce
        cleanupTempDir tmpDir
        rendered

-- ── the scratch project ─────────────────────────────────────────────────────
-- The copy's internal externs are not judged here.  `medaka test` judged them
-- at the target's real path, as `medaka check` does, before this probe is
-- built.  The copy lives outside `stdlib/`, in a project whose manifest grants
-- nothing, so judging the copy would refuse every stdlib doctest; the emit path
-- this module uses (`runBuildNativeRoots`, then the emitter binary) applies no
-- internal-extern guard.
--
-- The manifest carries the TARGET project's own `[dependencies]`, without
-- which the probe cannot resolve a cross-project import the interpreter arm
-- resolves fine — see `scratchProbeManifest`.

-- The copy is named `dt_<basename>` rather than `<basename>`.  A module id
-- collision is otherwise reachable: a copy of `stdlib/string.mdk` in the scratch
-- dir and the real `stdlib/string.mdk` would both claim the module id `string`,
-- and the loader would have to pick one.
scratchEntryName : String -> String
scratchEntryName target = "dt_" ++ baseOf target

runInTmp : ProbeBackend ->
  String ->
  String ->
  List Example ->
  List (Result String (List Decl)) ->
  String ->
  String ->
  <IO> Result String (List (Result String String))
runInTmp backend target tsrc examples synthResults tmpDir nonce =
  let probe = DoctestProbe {
    dpBackend = backend,
    dpTarget = target,
    dpSource = tsrc,
    dpEntry = joinPath tmpDir (scratchEntryName target),
    dpOut = joinPath tmpDir "dt_probe",
    dpTmp = tmpDir,
    dpExamples = examples,
    dpNonce = nonce,
    dpSplice = noSplice,
  }
  match scratchProbeManifest ScratchProbe {
    spName = "medaka_native_doctest",
    spTarget = target,
    spRuntimeDep = runtimeDependencyName nonce,
    spTmpDir = tmpDir,
    spLinks = probeLinksLibraries backend,
  }
    Err (TargetPackages fault) => Err fault
    Err (ScratchFailure e) =>
      Err
        "\{probeLabel backend} doctest runner: could not create the scratch manifest: \{e}"
    Ok manifest => match writeFile (joinPath tmpDir "medaka.toml") manifest
      Err e =>
        Err
          "\{probeLabel backend} doctest runner: could not write the scratch manifest: \{hostText e}"
      Ok _ => writeAndRun probe True synthResults

-- One file's doctest probe: what it is a probe of, where it is written and
-- built, and where the written probe holds the target's source.
data DoctestProbe = DoctestProbe {
  dpBackend : ProbeBackend,
  dpTarget : String,
  dpSource : String,
  dpEntry : String,
  dpOut : String,
  dpTmp : String,
  dpExamples : List Example,
  dpNonce : String,
  dpSplice : Splice,
}

-- Write the probe that holds the examples [synthResults] keeps, and run it.
-- [mayRetry] lets a failed build be laid at the examples it names
-- (`runWithout`), once.
writeAndRun : DoctestProbe ->
  Bool ->
  List (Result String (List Decl)) ->
  <IO> Result String (List (Result String String))
writeAndRun probe mayRetry synthResults =
  let section = doctestSection probe.dpNonce probe.dpExamples synthResults
  let source = probeSource probe.dpSource section
  let splice = spliceAfter section.secImports probe.dpSource
  let regions =
    doctestRegions
      probe.dpNonce
      probe.dpExamples
      synthResults
      (declsStart splice)
  let written = { probe | dpSplice = withRegions splice regions }
  match writeFile probe.dpEntry source
    Err e =>
      Err
        "\{probeLabel probe.dpBackend} doctest runner: could not write the probe source: \{hostText e}"
    Ok _ => buildAndRun written source mayRetry synthResults

buildAndRun : DoctestProbe ->
  String ->
  Bool ->
  List (Result String (List Decl)) ->
  <IO> Result String (List (Result String String))
buildAndRun probe source mayRetry synthResults =
  let backend = probe.dpBackend
  let target = probe.dpTarget
  let entryPath = probe.dpEntry
  let paths = probeBuildPaths entryPath probe.dpOut
  -- The scratch entry's OWN search roots resolve nothing useful (it sits in a
  -- `mktemp -d`), so the target's real roots are passed as extraRoots — the
  -- exact case Stage 0 added that parameter for.  The compiler and stdlib roots are
  -- appended by `runBuildNativeRoots` itself.
  let extraRoots = targetEntryRoots (joinPath paths.bpRoot "stdlib") target
  -- boStrictEmit = True: same reason as the `test` probe's, same seam (#2679) —
  -- see runBuildNativeRoots.
  let options = { probeBuildOptions |
    boExtraRoots = extraRoots,
    boRealTarget = Some target,
  }
  match buildProbe backend paths probe.dpTmp options
    Err rep =>
      let whole =
        "\{probeLabel backend} doctest runner: \{probeBuildFailure backend paths probe.dpSplice target rep}"
      match blamedExamples probe source mayRetry rep
        Some blames => runWithout probe blames whole synthResults
        None => Err whole
    -- The report's notes are deliberately dropped on SUCCESS even though
    -- MEDAKA_KEEP_IR=1 can still force this runner to keep IR
    -- (effectiveKeepIr ORs the env var in regardless of the False passed
    -- here) — the probe's own stdout is the doctest transcript, and emitter
    -- chatter spliced into it would be read as test output, so any note must
    -- not surface either way.
    Ok _ => match runProbe backend paths []
      Err e =>
        Err
          "\{probeLabel backend} doctest runner: could not run the compiled probe: \{e}"
      Ok (code, out, errOut) =>
        doctestRendered
          backend
          probe.dpNonce
          probe.dpExamples
          synthResults
          code
          out
          (probeNamed entryPath probe.dpSplice target errOut)

-- ── a build failure that is one example's ───────────────────────────────────
-- The probe holds every example of the file, so an example whose own line does
-- not build (`debug` of a type with no `Debug`, an ill-typed call) fails the
-- build for all of them.  When each error of the build report stands inside an
-- example's binding, those examples take their errors and the probe is built
-- once more without them, so the others are still judged.  An error that
-- stands anywhere else leaves the failure the whole file's.

blamedExamples : DoctestProbe ->
  String ->
  Bool ->
  BuildReport ->
  Option (M.Map Int String)
blamedExamples _ _ False _ = None
blamedExamples probe source True rep =
  exampleBlames
    (bindingLines probe.dpNonce (length probe.dpExamples) (splitNl source))
    probe.dpEntry
    (ppBuildReport rep)

-- The blamed examples error with their own part of the report; the others run
-- in a probe built without them.  That build is not retried: if it fails too,
-- the file's failure is the first report, [whole].
runWithout : DoctestProbe ->
  M.Map Int String ->
  String ->
  List (Result String (List Decl)) ->
  <IO> Result String (List (Result String String))
runWithout probe blames whole synthResults =
  let kept = mapWithIndex (unlessBlamed blames) synthResults
  let others =
    if any isBuilt kept then
      writeAndRun probe False kept
    else
      Ok (map (_ => Err "not built") kept)
  match others
    Err _ => Err whole
    Ok rendered => Ok (mapWithIndex (blameAt probe blames) rendered)

unlessBlamed : M.Map Int String ->
  Int ->
  Result String (List Decl) ->
  Result String (List Decl)
unlessBlamed blames i synth = match M.get i blames
  Some _ => Err "not built"
  None => synth

isBuilt : Result String (List Decl) -> Bool
isBuilt (Ok _) = True
isBuilt (Err _) = False

blameAt : DoctestProbe ->
  M.Map Int String ->
  Int ->
  Result String String ->
  Result String String
blameAt probe blames i rendered = match M.get i blames
  Some text =>
    Err
      "\{probeLabel probe.dpBackend} doctest runner: could not build this example \{probeBuiltHow probe.dpBackend}\n\{probeNamed probe.dpEntry probe.dpSplice probe.dpTarget text}"
  None => rendered

-- The example each line of a probe belongs to, by line number from 1: the
-- lines from an example's binding up to the next binding or the probe's
-- `main`.  [count] is the number of examples.
export
bindingLines : String -> Int -> List String -> M.Map Int Int
bindingLines nonce count lines =
  let names =
    M.fromList (map (i => (probeBindingName nonce i, i)) [0..=count - 1])
  go names 1 None lines (M.fromList [])
  where
    go _ _ _ [] out = out
    go names n owner (line :: rest) out =
      let now = lineOwner names owner line
      let marked = match now
        Some i => M.insert n i out
        None => out
      go names (n + 1) now rest marked

lineOwner : M.Map String Int -> Option Int -> String -> Option Int
lineOwner names owner line =
  if line == "main =" then
    None
  else match M.get (firstWord line) names
    Some i => Some i
    None => owner

firstWord : String -> String
firstWord line = match indexOf " " line
  Some at => take at line
  None => line

-- The examples a failed build's [report] blames, each with its errors:
-- [owners] is `bindingLines` of the probe written at [entry].  `None` when the
-- report has no error, or one that does not stand in an example's binding.
export
exampleBlames : M.Map Int Int -> String -> String -> Option (M.Map Int String)
exampleBlames owners entry report = match errorBlocks (splitNl report)
  [] => None
  blocks => go blocks (M.fromList [])
  where
    go [] out = Some out
    go (block :: rest) out = do
      line <- blockLine entry block
      example <- M.get line owners
      let text = match M.get example out
        Some before => "\{before}\n\{joinNl block}"
        None => joinNl block
      go rest (M.insert example text out)

blockLine : String -> List String -> Option Int
blockLine _ [] = None
blockLine entry (first :: _) = probeLineIn entry first

-- A report's errors: each `error` line with the lines after it, up to the next.
errorBlocks : List String -> List (List String)
errorBlocks lines = match dropWhile insideError lines
  [] => []
  first :: rest =>
    let (body, others) = span insideError rest
    (first :: body) :: errorBlocks others

insideError : String -> Bool
insideError line = not (startsWith "error" line)

-- One probe run's exit code, stdout and stderr, read back as one rendered
-- actual per example, or the whole-file error a forged transcript is.
export
doctestRendered : ProbeBackend ->
  String ->
  List Example ->
  List (Result String (List Decl)) ->
  Int ->
  String ->
  String ->
  Result String (List (Result String String))
doctestRendered backend nonce examples synthResults code out errOut =
  let chunks = chunksOf (noncedPrefix sentinelBase nonce) (splitNl out)
  if tagsInOrder (expectedTags 0 examples synthResults) chunks then
    let notes = abortNotes backend code errOut (isEmptyChunks chunks)
    Ok (renderAll chunks notes 0 examples synthResults)
  else
    Err (forgedTranscript backend)

-- ── the probe program ───────────────────────────────────────────────────────
-- target source (verbatim, its own `main` renamed by `renameUserMain`) ++ the
-- `__dt_i__` bindings ++ a synthesized `main`.
--
-- ⚠️ `main` MUST be a zero-arg VALUE.  `medaka run`/the runtime evaluate
-- top-level bindings and never APPLY `main`, so `main () = …` is a silent no-op
-- (exit 0, no output) — which here would present as every example aborting.
--
-- Calling every `__dt_i__` from `main` is also what keeps `dceFilter` from
-- dropping them: an unreferenced top-level binding is dead code, and a dropped
-- binding is an example that never ran.
probeSource : String -> Section -> String
probeSource tsrc section =
  joinNl
    (withTarget section.secImports tsrc
      ++ section.secDecls
      ++ ["", "main ="]
      ++ section.secEntry
      ++ [""])

-- This engine's part of a probe, as `tools/native_probe.mdk` merges it with
-- the other native arms of the same file: the sentinel prefix its transcript
-- is read under, its import lines, its top-level bindings, and the body that
-- prints the transcript.  `probeSource` places the same four around the target
-- alone.
export
doctestSection : String ->
  List Example ->
  List (Result String (List Decl)) ->
  Section
doctestSection nonce examples synthResults = Section {
  secPrefix = noncedPrefix sentinelBase nonce,
  secImports = [
    "import core as \{coreAlias nonce}",
    "import \{runtimeShimModule nonce} as \{runtimeAlias nonce}",
  ],
  secDecls = synthLines nonce 0 examples synthResults,
  secEntry =
    mainLines nonce 0 examples synthResults
      ++ [
        "  \{runtimeAlias nonce}.putStrLn \"\{sentinelLine (noncedPrefix sentinelBase nonce) endTag}\"",
      ],
}

-- The generated names this engine's probe uses, which a nonce must avoid.
export
doctestProbePrefixes : List String
doctestProbePrefixes =
  ["__ndt_", "NpCore_", "NpRuntime_", runtimeDependencyPrefix]

-- Example [i]'s binding as the probe holds it.
bindingSource : String -> Int -> Example -> String
bindingSource nonce i =
  synthSrcNamed "\{coreAlias nonce}.debug" (probeBindingName nonce i)

probeBindingName : String -> Int -> String
probeBindingName nonce i = "__ndt_\{probeNameNonce nonce}_\{intToString i}__"

-- One synth binding per example whose synth result is `Ok`.  An example whose
-- synth result is `Err` (it failed to parse, or resolve rejected it) contributes
-- no binding (mirroring `buildSynthDecls`) — its outcome is reported from
-- its binding by `buildDetailsFrom` and never consults the rendered value.
synthLines : String ->
  Int ->
  List Example ->
  List (Result String (List Decl)) ->
  List String
synthLines _ _ [] _ = []
synthLines _ _ (_ :: _) [] = []
synthLines nonce i (ex :: rest) ((Ok _) :: srRest) =
  bindingSource nonce i ex :: synthLines nonce (i + 1) rest srRest
synthLines nonce i (_ :: rest) ((Err _) :: srRest) =
  synthLines nonce (i + 1) rest srRest

-- Where, in a probe whose doctest section's declarations start on probe line
-- [start], each example's binding is: the regions `probeNamed` names a position
-- in by the example's own line.
export
doctestRegions : String ->
  List Example ->
  List (Result String (List Decl)) ->
  Int ->
  List Region
doctestRegions nonce examples synthResults start = go 0 start examples synthResults
  where
    go i at (ex :: rest) ((Ok _) :: srRest) =
      let count = linesIn [bindingSource nonce i ex]
      Region at count (exampleLine ex) "doctest"
        :: go (i + 1) (at + count) rest srRest
    go i at (_ :: rest) ((Err _) :: srRest) = go (i + 1) at rest srRest
    go _ _ _ _ = []

-- Per example: the sentinel, the example run, the value's sentinel, then the
-- value.  The example runs before the value's sentinel, so whatever it prints
-- on its own account lands in its own chunk and not beside its value.  The
-- value's sentinel follows a line break, so an example that left a line open
-- does not take the sentinel onto it.
--
-- An example WITH an expected block synthesizes `__dt_i__ () = debug (expr)`, whose call
-- is a String, printed directly.  A SMOKE example (no expected block) synthesizes the raw
-- expression, whose type is arbitrary and need not be printable, so its call is only
-- forced and contributes an empty value; `buildDetailsFrom` passes it as long as it
-- evaluated.  (There are currently zero smoke examples in the tree, so this arm is
-- correctness, not machinery.)
mainLines : String ->
  Int ->
  List Example ->
  List (Result String (List Decl)) ->
  List String
mainLines _ _ [] _ = []
mainLines _ _ (_ :: _) [] = []
mainLines nonce i (_ :: rest) ((Err _) :: srRest) =
  mainLines nonce (i + 1) rest srRest
mainLines nonce i (ex :: rest) ((Ok _) :: srRest) =
  let print = "\{runtimeAlias nonce}.putStrLn"
  let sentinel = sentinelLine (noncedPrefix sentinelBase nonce)
  [
      "  let _ = \{print} \"\{sentinel (intToString i)}\"",
      "  let \{resultName nonce i} = \{probeBindingName nonce i} ()",
      "  let _ = \{print} \"\\n\{sentinel (valueTag i)}\"",
    ]
    ++ valueLines nonce i ex
    ++ mainLines nonce (i + 1) rest srRest

-- The local name `main` holds example `i`'s result under.
resultName : String -> Int -> String
resultName nonce i = "\{probeBindingName nonce i}r"

valueLines : String -> Int -> Example -> List String
valueLines nonce i ex = match exampleExpected ex
  Some _ => [
    "  let _ = \{valuePrintExprWith (runtimeAlias nonce ++ ".putStrLn") (runtimeAlias nonce ++ ".debugStringLit") (resultName nonce i)}",
  ]
  None => []

-- ── reading the probe's stdout back ─────────────────────────────────────────

-- ⚠️ THE ABORT RULE.  An example whose chunk is missing, or present but not
-- closed by a following sentinel, is `Errored` NAMING the abort.  It is never
-- dropped and never treated as a pass: a mid-run panic leaving later examples
-- unjudged is exactly the "didn't run looks like passed" failure this engine
-- exists to prevent.  A value that WAS fully printed before the abort is still
-- judged normally — the run is truncated, not invalidated.
abortNote : ProbeBackend -> Int -> String -> String
abortNote backend code errOut =
  "\{probeLabel backend} doctest run ended (probe exit \{intToString code}) before this example was reported\{abortDetail errOut}"

-- The probe's first line of stderr, the panic that stopped it, when it has one.
abortDetail : String -> String
abortDetail errOut =
  let detail = firstNonEmptyLine (splitNl errOut)
  if detail == "" then "" else " — " ++ detail

-- The note for the first example the probe did not report, and the one for
-- each after it.  A probe that printed no sentinel at all stopped before its
-- `main` began, so a top-level value of the module failed as it was
-- initialised: no example ran, and the failure is told once.
abortNotes : ProbeBackend -> Int -> String -> Bool -> (String, String)
abortNotes backend code errOut False =
  let note = abortNote backend code errOut
  (note, note)
abortNotes backend code errOut True = (
  "\{probeLabel backend} doctest run ended (probe exit \{intToString code}) before its first example: a top-level value failed as the module was initialised, so no example ran\{abortDetail errOut}",
  "not run: the module failed as it was initialised (told at the first example)",
)

isEmptyChunks : List Chunk -> Bool
isEmptyChunks [] = True
isEmptyChunks _ = False

renderAll : List Chunk ->
  (String, String) ->
  Int ->
  List Example ->
  List (Result String (List Decl)) ->
  List (Result String String)
renderAll _ _ _ [] _ = []
renderAll _ _ _ (_ :: _) [] = []
renderAll chunks (note, later) i (_ :: rest) (sr :: srRest) =
  let r = renderOne chunks note i sr
  let next = if r == Err note then (later, later) else (note, later)
  r :: renderAll chunks next (i + 1) rest srRest

-- The `Err _` synth arm's payload is never read: `judgeExample` reports that
-- example's own synth error (a parse or name error) and ignores the rendered
-- entry.  It exists to keep the list positionally aligned with `examples`.
renderOne : List Chunk ->
  String ->
  Int ->
  Result String (List Decl) ->
  Result String String
renderOne _ _ _ (Err _) = Err "example did not parse"
renderOne chunks note i (Ok _) = match lookupChunk (valueTag i) chunks
  Some (Chunk _ ls True) => match decodeValue ls
    Some v => Ok v
    None => Err note
  Some (Chunk _ _ False) => Err note
  None => Err note
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false) (mem "baseOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "makeTempDir" false) (mem "ScratchManifestError" true) (mem "ScratchProbe" true) (mem "scratchProbeManifest" false) (mem "cleanupTempDir" false) (mem "probeBuildPaths" false) (mem "BuildOptions" true) (mem "BuildReport" false) (mem "ppBuildReport" false) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "buildProbe" false) (mem "probeBuildFailure" false) (mem "probeBuiltHow" false) (mem "probeLabel" false) (mem "probeLineIn" false) (mem "probeLinksLibraries" false) (mem "probeNamed" false) (mem "runProbe" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "mapWithIndex" false) (mem "span" false))))
(DUse false (UseGroup ("string") ((mem "indexOf" false) (mem "startsWith" false) (mem "take" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Chunk" true) (mem "Region" true) (mem "Section" true) (mem "Splice" false) (mem "chunksOf" false) (mem "coreAlias" false) (mem "declsStart" false) (mem "decodeValue" false) (mem "endTag" false) (mem "freshProbeNonce" false) (mem "firstNonEmptyLine" false) (mem "linesIn" false) (mem "lookupChunk" false) (mem "mintNonce" false) (mem "noSplice" false) (mem "noncedPrefix" false) (mem "probeNameNonce" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeDependencyPrefix" false) (mem "runtimeShimModule" false) (mem "sentinelLine" false) (mem "spliceAfter" false) (mem "tagsInOrder" false) (mem "valuePrintExprWith" false) (mem "withRegions" false) (mem "withTarget" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "RunResult" false) (mem "DoctestBatch" true) (mem "buildDetailsFrom" false) (mem "exampleExpected" false) (mem "exampleLine" false) (mem "synthSrcNamed" false))))
(DTypeSig false "sentinelBase" (TyCon "String"))
(DFunDef false "sentinelBase" () (ELit (LString "@@__mdk_native_doctest__@@")))
(DTypeSig false "expectedTags" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "expectedTags" (PWild (PList) PWild) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" (PWild (PCons PWild PWild) (PList)) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "::" (EApp (EVar "intToString") (EVar "i")) (EBinOp "::" (EApp (EVar "valueTag") (EVar "i")) (EApp (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))))
(DTypeSig false "valueTag" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "valueTag" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ".value"))))
(DTypeSig false "forgedTranscript" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "forgedTranscript" ((PVar "backend")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: the probe printed a sentinel line this engine did not write, so the transcript no longer says which example each value belongs to. No example was judged from it."))))
(DTypeSig false "nativeSkipReason" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nativeSkipReason" ((PVar "backend") (PVar "target") (PVar "userDecls")) (EIf (EApp (EVar "dtProgramIsCore") (EVar "userDecls")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: SKIPPED "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " — it is the prelude itself, and `medaka build` cannot build stdlib/core.mdk as a program (issue #1334). No example was executed "))) (EApp (EVar "$core.display") (EApp (EVar "skippedHow") (EVar "backend")))) (ELit (LString ".")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skippedHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "skippedHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "skippedHow" ((PCon "WasmProbe")) (ELit (LString "on wasm")))
(DFunDef false "skippedHow" ((PCon "VmProbe")) (ELit (LString "on the VM")))
(DTypeSig false "dtProgramIsCore" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "dtProgramIsCore" ((PVar "prog")) (EBinOp "&&" (EApp (EVar "dtHasOrdering") (EVar "prog")) (EApp (EVar "dtHasFoldable") (EVar "prog"))))
(DTypeSig false "dtHasOrdering" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "dtHasOrdering" ((PList)) (EVar "False"))
(DFunDef false "dtHasOrdering" ((PCons (PRec "DData" ((rf "dataName" (PLit (LString "Ordering")))) false) PWild)) (EVar "True"))
(DFunDef false "dtHasOrdering" ((PCons PWild (PVar "rest"))) (EApp (EVar "dtHasOrdering") (EVar "rest")))
(DTypeSig false "dtHasFoldable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "dtHasFoldable" ((PList)) (EVar "False"))
(DFunDef false "dtHasFoldable" ((PCons (PRec "DInterface" ((rf "name" (PLit (LString "Foldable")))) true) PWild)) (EVar "True"))
(DFunDef false "dtHasFoldable" ((PCons PWild (PVar "rest"))) (EApp (EVar "dtHasFoldable") (EVar "rest")))
(DTypeSig true "runNativeDoctests" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "runNativeDoctests" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "batch")) (EBlock (DoLet false false (PRec "DoctestBatch" ((rf "examples" None) (rf "bindings" None)) false) (EVar "batch")) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRendered") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "bindings"))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EVar "rendered")) (EVar "batch")))))
(DTypeSig false "nativeRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))
(DFunDef false "nativeRendered" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EMatch (EApp (EApp (EApp (EVar "nativeSkipReason") (EVar "backend")) (EVar "target")) (EVar "userDecls")) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "Err") (EVar "reason"))) (arm (PCon "None") () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not create a scratch directory: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "doctestProbePrefixes")) (EVar "tsrc"))) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runInTmp") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "examples")) (EVar "synthResults")) (EVar "tmpDir")) (EVar "nonce"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "rendered"))))))))
(DTypeSig false "scratchEntryName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scratchEntryName" ((PVar "target")) (EBinOp "++" (ELit (LString "dt_")) (EApp (EVar "baseOf") (EVar "target"))))
(DTypeSig false "runInTmp" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))))))
(DFunDef false "runInTmp" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "examples") (PVar "synthResults") (PVar "tmpDir") (PVar "nonce")) (EBlock (DoLet false false (PVar "probe") (ERecordCreate "DoctestProbe" ((fa "dpBackend" (EVar "backend")) (fa "dpTarget" (EVar "target")) (fa "dpSource" (EVar "tsrc")) (fa "dpEntry" (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EApp (EVar "scratchEntryName") (EVar "target")))) (fa "dpOut" (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "dt_probe")))) (fa "dpTmp" (EVar "tmpDir")) (fa "dpExamples" (EVar "examples")) (fa "dpNonce" (EVar "nonce")) (fa "dpSplice" (EVar "noSplice"))))) (DoExpr (EMatch (EApp (EVar "scratchProbeManifest") (ERecordCreate "ScratchProbe" ((fa "spName" (ELit (LString "medaka_native_doctest"))) (fa "spTarget" (EVar "target")) (fa "spRuntimeDep" (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (fa "spTmpDir" (EVar "tmpDir")) (fa "spLinks" (EApp (EVar "probeLinksLibraries") (EVar "backend")))))) (arm (PCon "Err" (PCon "TargetPackages" (PVar "fault"))) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Err" (PCon "ScratchFailure" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not create the scratch manifest: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "manifest")) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "medaka.toml")))) (EVar "manifest")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not write the scratch manifest: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "writeAndRun") (EVar "probe")) (EVar "True")) (EVar "synthResults")))))))))
(DData Private "DoctestProbe" () ((variant "DoctestProbe" (ConNamed (field "dpBackend" (TyCon "ProbeBackend")) (field "dpTarget" (TyCon "String")) (field "dpSource" (TyCon "String")) (field "dpEntry" (TyCon "String")) (field "dpOut" (TyCon "String")) (field "dpTmp" (TyCon "String")) (field "dpExamples" (TyApp (TyCon "List") (TyCon "Example"))) (field "dpNonce" (TyCon "String")) (field "dpSplice" (TyCon "Splice"))))) ())
(DTypeSig false "writeAndRun" (TyFun (TyCon "DoctestProbe") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "writeAndRun" ((PVar "probe") (PVar "mayRetry") (PVar "synthResults")) (EBlock (DoLet false false (PVar "section") (EApp (EApp (EApp (EVar "doctestSection") (EFieldAccess (EVar "probe") "dpNonce")) (EFieldAccess (EVar "probe") "dpExamples")) (EVar "synthResults"))) (DoLet false false (PVar "source") (EApp (EApp (EVar "probeSource") (EFieldAccess (EVar "probe") "dpSource")) (EVar "section"))) (DoLet false false (PVar "splice") (EApp (EApp (EVar "spliceAfter") (EFieldAccess (EVar "section") "secImports")) (EFieldAccess (EVar "probe") "dpSource"))) (DoLet false false (PVar "regions") (EApp (EApp (EApp (EApp (EVar "doctestRegions") (EFieldAccess (EVar "probe") "dpNonce")) (EFieldAccess (EVar "probe") "dpExamples")) (EVar "synthResults")) (EApp (EVar "declsStart") (EVar "splice")))) (DoLet false false (PVar "written") (ERecordUpdate (EVar "probe") ((fa "dpSplice" (EApp (EApp (EVar "withRegions") (EVar "splice")) (EVar "regions")))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "probe") "dpEntry")) (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EFieldAccess (EVar "probe") "dpBackend")))) (ELit (LString " doctest runner: could not write the probe source: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "buildAndRun") (EVar "written")) (EVar "source")) (EVar "mayRetry")) (EVar "synthResults")))))))
(DTypeSig false "buildAndRun" (TyFun (TyCon "DoctestProbe") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "buildAndRun" ((PVar "probe") (PVar "source") (PVar "mayRetry") (PVar "synthResults")) (EBlock (DoLet false false (PVar "backend") (EFieldAccess (EVar "probe") "dpBackend")) (DoLet false false (PVar "target") (EFieldAccess (EVar "probe") "dpTarget")) (DoLet false false (PVar "entryPath") (EFieldAccess (EVar "probe") "dpEntry")) (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "entryPath")) (EFieldAccess (EVar "probe") "dpOut"))) (DoLet false false (PVar "extraRoots") (EApp (EApp (EVar "targetEntryRoots") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib")))) (EVar "target"))) (DoLet false false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EVar "extraRoots")) (fa "boRealTarget" (EApp (EVar "Some") (EVar "target")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "backend")) (EVar "paths")) (EFieldAccess (EVar "probe") "dpTmp")) (EVar "options")) (arm (PCon "Err" (PVar "rep")) () (EBlock (DoLet false false (PVar "whole") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "probeBuildFailure") (EVar "backend")) (EVar "paths")) (EFieldAccess (EVar "probe") "dpSplice")) (EVar "target")) (EVar "rep")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "blamedExamples") (EVar "probe")) (EVar "source")) (EVar "mayRetry")) (EVar "rep")) (arm (PCon "Some" (PVar "blames")) () (EApp (EApp (EApp (EApp (EVar "runWithout") (EVar "probe")) (EVar "blames")) (EVar "whole")) (EVar "synthResults"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "whole"))))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EApp (EVar "runProbe") (EVar "backend")) (EVar "paths")) (EListLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not run the compiled probe: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "errOut"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestRendered") (EVar "backend")) (EFieldAccess (EVar "probe") "dpNonce")) (EFieldAccess (EVar "probe") "dpExamples")) (EVar "synthResults")) (EVar "code")) (EVar "out")) (EApp (EApp (EApp (EApp (EVar "probeNamed") (EVar "entryPath")) (EFieldAccess (EVar "probe") "dpSplice")) (EVar "target")) (EVar "errOut"))))))))))
(DTypeSig false "blamedExamples" (TyFun (TyCon "DoctestProbe") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "BuildReport") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String"))))))))
(DFunDef false "blamedExamples" (PWild PWild (PCon "False") PWild) (EVar "None"))
(DFunDef false "blamedExamples" ((PVar "probe") (PVar "source") (PCon "True") (PVar "rep")) (EApp (EApp (EApp (EVar "exampleBlames") (EApp (EApp (EApp (EVar "bindingLines") (EFieldAccess (EVar "probe") "dpNonce")) (EApp (EVar "length") (EFieldAccess (EVar "probe") "dpExamples"))) (EApp (EVar "splitNl") (EVar "source")))) (EFieldAccess (EVar "probe") "dpEntry")) (EApp (EVar "ppBuildReport") (EVar "rep"))))
(DTypeSig false "runWithout" (TyFun (TyCon "DoctestProbe") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "runWithout" ((PVar "probe") (PVar "blames") (PVar "whole") (PVar "synthResults")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "mapWithIndex") (EApp (EVar "unlessBlamed") (EVar "blames"))) (EVar "synthResults"))) (DoLet false false (PVar "others") (EIf (EApp (EApp (EVar "any") (EVar "isBuilt")) (EVar "kept")) (EApp (EApp (EApp (EVar "writeAndRun") (EVar "probe")) (EVar "False")) (EVar "kept")) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "Err") (ELit (LString "not built"))))) (EVar "kept"))))) (DoExpr (EMatch (EVar "others") (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EVar "whole"))) (arm (PCon "Ok" (PVar "rendered")) () (EApp (EVar "Ok") (EApp (EApp (EVar "mapWithIndex") (EApp (EApp (EVar "blameAt") (EVar "probe")) (EVar "blames"))) (EVar "rendered"))))))))
(DTypeSig false "unlessBlamed" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "unlessBlamed" ((PVar "blames") (PVar "i") (PVar "synth")) (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EVar "blames")) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "not built")))) (arm (PCon "None") () (EVar "synth"))))
(DTypeSig false "isBuilt" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "Bool")))
(DFunDef false "isBuilt" ((PCon "Ok" PWild)) (EVar "True"))
(DFunDef false "isBuilt" ((PCon "Err" PWild)) (EVar "False"))
(DTypeSig false "blameAt" (TyFun (TyCon "DoctestProbe") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "blameAt" ((PVar "probe") (PVar "blames") (PVar "i") (PVar "rendered")) (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EVar "blames")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EFieldAccess (EVar "probe") "dpBackend")))) (ELit (LString " doctest runner: could not build this example "))) (EApp (EVar "$core.display") (EApp (EVar "probeBuiltHow") (EFieldAccess (EVar "probe") "dpBackend")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "probeNamed") (EFieldAccess (EVar "probe") "dpEntry")) (EFieldAccess (EVar "probe") "dpSplice")) (EFieldAccess (EVar "probe") "dpTarget")) (EVar "text")))) (ELit (LString ""))))) (arm (PCon "None") () (EVar "rendered"))))
(DTypeSig true "bindingLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "bindingLines" ((PVar "nonce") (PVar "count") (PVar "lines")) (ELetGroup ((lgb "go" (clause (PWild PWild PWild (PList) (PVar "out")) (EVar "out")) (clause ((PVar "names") (PVar "n") (PVar "owner") (PCons (PVar "line") (PVar "rest")) (PVar "out")) (EBlock (DoLet false false (PVar "now") (EApp (EApp (EApp (EVar "lineOwner") (EVar "names")) (EVar "owner")) (EVar "line"))) (DoLet false false (PVar "marked") (EMatch (EVar "now") (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "M.insert") (EVar "n")) (EVar "i")) (EVar "out"))) (arm (PCon "None") () (EVar "out")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "names")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "now")) (EVar "rest")) (EVar "marked"))))))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i")) (EVar "i")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "count") (ELit (LInt 1))) true)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "names")) (ELit (LInt 1))) (EVar "None")) (EVar "lines")) (EApp (EVar "M.fromList") (EListLit)))))))
(DTypeSig false "lineOwner" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "lineOwner" ((PVar "names") (PVar "owner") (PVar "line")) (EIf (EBinOp "==" (EVar "line") (ELit (LString "main ="))) (EVar "None") (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "firstWord") (EVar "line"))) (EVar "names")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Some") (EVar "i"))) (arm (PCon "None") () (EVar "owner")))))
(DTypeSig false "firstWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstWord" ((PVar "line")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString " "))) (EVar "line")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "take") (EVar "at")) (EVar "line"))) (arm (PCon "None") () (EVar "line"))))
(DTypeSig true "exampleBlames" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")))))))
(DFunDef false "exampleBlames" ((PVar "owners") (PVar "entry") (PVar "report")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "out")) (EApp (EVar "Some") (EVar "out"))) (clause ((PCons (PVar "block") (PVar "rest")) (PVar "out")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "blockLine") (EVar "entry")) (EVar "block"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "line")) (EVar "owners"))) (ELam ((PVar "example")) (ELet false (PVar "text") (EMatch (EApp (EApp (EVar "M.get") (EVar "example")) (EVar "out")) (arm (PCon "Some" (PVar "before")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "joinNl") (EVar "block")))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "joinNl") (EVar "block")))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "example")) (EVar "text")) (EVar "out"))))))))))) (EMatch (EApp (EVar "errorBlocks") (EApp (EVar "splitNl") (EVar "report"))) (arm (PList) () (EVar "None")) (arm (PVar "blocks") () (EApp (EApp (EVar "go") (EVar "blocks")) (EApp (EVar "M.fromList") (EListLit)))))))
(DTypeSig false "blockLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "blockLine" (PWild (PList)) (EVar "None"))
(DFunDef false "blockLine" ((PVar "entry") (PCons (PVar "first") PWild)) (EApp (EApp (EVar "probeLineIn") (EVar "entry")) (EVar "first")))
(DTypeSig false "errorBlocks" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "errorBlocks" ((PVar "lines")) (EMatch (EApp (EApp (EVar "dropWhile") (EVar "insideError")) (EVar "lines")) (arm (PList) () (EListLit)) (arm (PCons (PVar "first") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "body") (PVar "others")) (EApp (EApp (EVar "span") (EVar "insideError")) (EVar "rest"))) (DoExpr (EBinOp "::" (EBinOp "::" (EVar "first") (EVar "body")) (EApp (EVar "errorBlocks") (EVar "others"))))))))
(DTypeSig false "insideError" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "insideError" ((PVar "line")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "error"))) (EVar "line"))))
(DTypeSig true "doctestRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))
(DFunDef false "doctestRendered" ((PVar "backend") (PVar "nonce") (PVar "examples") (PVar "synthResults") (PVar "code") (PVar "out") (PVar "errOut")) (EBlock (DoLet false false (PVar "chunks") (EApp (EApp (EVar "chunksOf") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EApp (EApp (EVar "tagsInOrder") (EApp (EApp (EApp (EVar "expectedTags") (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (EVar "chunks")) (EBlock (DoLet false false (PVar "notes") (EApp (EApp (EApp (EApp (EVar "abortNotes") (EVar "backend")) (EVar "code")) (EVar "errOut")) (EApp (EVar "isEmptyChunks") (EVar "chunks")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "chunks")) (EVar "notes")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))))) (EApp (EVar "Err") (EApp (EVar "forgedTranscript") (EVar "backend")))))))
(DTypeSig false "probeSource" (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyCon "String"))))
(DFunDef false "probeSource" ((PVar "tsrc") (PVar "section")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "withTarget") (EFieldAccess (EVar "section") "secImports")) (EVar "tsrc")) (EFieldAccess (EVar "section") "secDecls")) (EListLit (ELit (LString "")) (ELit (LString "main =")))) (EFieldAccess (EVar "section") "secEntry")) (EListLit (ELit (LString ""))))))
(DTypeSig true "doctestSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Section")))))
(DFunDef false "doctestSection" ((PVar "nonce") (PVar "examples") (PVar "synthResults")) (ERecordCreate "Section" ((fa "secPrefix" (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (fa "secImports" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "import core as ")) (EApp (EVar "$core.display") (EApp (EVar "coreAlias") (EVar "nonce")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ""))))) (fa "secDecls" (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (fa "secEntry" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "endTag")))) (ELit (LString "\"")))))))))
(DTypeSig true "doctestProbePrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "doctestProbePrefixes" () (EListLit (ELit (LString "__ndt_")) (ELit (LString "NpCore_")) (ELit (LString "NpRuntime_")) (EVar "runtimeDependencyPrefix")))
(DTypeSig false "bindingSource" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyCon "String")))))
(DFunDef false "bindingSource" ((PVar "nonce") (PVar "i")) (EApp (EApp (EVar "synthSrcNamed") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "coreAlias") (EVar "nonce")))) (ELit (LString ".debug")))) (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i"))))
(DTypeSig false "probeBindingName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "probeBindingName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__ndt_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "synthLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "synthLines" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "synthLines" (PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "synthLines" ((PVar "nonce") (PVar "i") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "bindingSource") (EVar "nonce")) (EVar "i")) (EVar "ex")) (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DFunDef false "synthLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DTypeSig true "doctestRegions" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Region")))))))
(DFunDef false "doctestRegions" ((PVar "nonce") (PVar "examples") (PVar "synthResults") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "at") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBlock (DoLet false false (PVar "count") (EApp (EVar "linesIn") (EListLit (EApp (EApp (EApp (EVar "bindingSource") (EVar "nonce")) (EVar "i")) (EVar "ex"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "Region") (EVar "at")) (EVar "count")) (EApp (EVar "exampleLine") (EVar "ex"))) (ELit (LString "doctest"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "at") (EVar "count"))) (EVar "rest")) (EVar "srRest")))))) (clause ((PVar "i") (PVar "at") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "at")) (EVar "rest")) (EVar "srRest"))) (clause (PWild PWild PWild PWild) (EListLit)))) (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "start")) (EVar "examples")) (EVar "synthResults"))))
(DTypeSig false "mainLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "mainLines" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "mainLines" (PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBlock (DoLet false false (PVar "print") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn")))) (DoLet false false (PVar "sentinel") (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce")))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EVar "print"))) (ELit (LString " \""))) (EApp (EVar "$core.display") (EApp (EVar "sentinel") (EApp (EVar "intToString") (EVar "i"))))) (ELit (LString "\""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "resultName") (EVar "nonce")) (EVar "i")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i")))) (ELit (LString " ()"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EVar "print"))) (ELit (LString " \"\\n"))) (EApp (EVar "$core.display") (EApp (EVar "sentinel") (EApp (EVar "valueTag") (EVar "i"))))) (ELit (LString "\"")))) (EApp (EApp (EApp (EVar "valueLines") (EVar "nonce")) (EVar "i")) (EVar "ex"))) (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))))
(DTypeSig false "resultName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "resultName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i")))) (ELit (LString "r"))))
(DTypeSig false "valueLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "valueLines" ((PVar "nonce") (PVar "i") (PVar "ex")) (EMatch (EApp (EVar "exampleExpected") (EVar "ex")) (arm (PCon "Some" PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "valuePrintExprWith") (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".putStrLn")))) (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".debugStringLit")))) (EApp (EApp (EVar "resultName") (EVar "nonce")) (EVar "i"))))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "abortNote" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "abortNote" ((PVar "backend") (PVar "code") (PVar "errOut")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest run ended (probe exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ") before this example was reported"))) (EApp (EVar "$core.display") (EApp (EVar "abortDetail") (EVar "errOut")))) (ELit (LString ""))))
(DTypeSig false "abortDetail" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "abortDetail" ((PVar "errOut")) (EBlock (DoLet false false (PVar "detail") (EApp (EVar "firstNonEmptyLine") (EApp (EVar "splitNl") (EVar "errOut")))) (DoExpr (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString " — ")) (EVar "detail"))))))
(DTypeSig false "abortNotes" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "abortNotes" ((PVar "backend") (PVar "code") (PVar "errOut") (PCon "False")) (EBlock (DoLet false false (PVar "note") (EApp (EApp (EApp (EVar "abortNote") (EVar "backend")) (EVar "code")) (EVar "errOut"))) (DoExpr (ETuple (EVar "note") (EVar "note")))))
(DFunDef false "abortNotes" ((PVar "backend") (PVar "code") (PVar "errOut") (PCon "True")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest run ended (probe exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ") before its first example: a top-level value failed as the module was initialised, so no example ran"))) (EApp (EVar "$core.display") (EApp (EVar "abortDetail") (EVar "errOut")))) (ELit (LString ""))) (ELit (LString "not run: the module failed as it was initialised (told at the first example)"))))
(DTypeSig false "isEmptyChunks" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyCon "Bool")))
(DFunDef false "isEmptyChunks" ((PList)) (EVar "True"))
(DFunDef false "isEmptyChunks" (PWild) (EVar "False"))
(DTypeSig false "renderAll" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderAll" (PWild PWild PWild (PList) PWild) (EListLit))
(DFunDef false "renderAll" (PWild PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "renderAll" ((PVar "chunks") (PTuple (PVar "note") (PVar "later")) (PVar "i") (PCons PWild (PVar "rest")) (PCons (PVar "sr") (PVar "srRest"))) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "renderOne") (EVar "chunks")) (EVar "note")) (EVar "i")) (EVar "sr"))) (DoLet false false (PVar "next") (EIf (EBinOp "==" (EVar "r") (EApp (EVar "Err") (EVar "note"))) (ETuple (EVar "later") (EVar "later")) (ETuple (EVar "note") (EVar "later")))) (DoExpr (EBinOp "::" (EVar "r") (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "chunks")) (EVar "next")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))))
(DTypeSig false "renderOne" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "renderOne" (PWild PWild PWild (PCon "Err" PWild)) (EApp (EVar "Err") (ELit (LString "example did not parse"))))
(DFunDef false "renderOne" ((PVar "chunks") (PVar "note") (PVar "i") (PCon "Ok" PWild)) (EMatch (EApp (EApp (EVar "lookupChunk") (EApp (EVar "valueTag") (EVar "i"))) (EVar "chunks")) (arm (PCon "Some" (PCon "Chunk" PWild (PVar "ls") (PCon "True"))) () (EMatch (EApp (EVar "decodeValue") (EVar "ls")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EVar "v"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "note"))))) (arm (PCon "Some" (PCon "Chunk" PWild PWild (PCon "False"))) () (EApp (EVar "Err") (EVar "note"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "note")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false) (mem "baseOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "makeTempDir" false) (mem "ScratchManifestError" true) (mem "ScratchProbe" true) (mem "scratchProbeManifest" false) (mem "cleanupTempDir" false) (mem "probeBuildPaths" false) (mem "BuildOptions" true) (mem "BuildReport" false) (mem "ppBuildReport" false) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "buildProbe" false) (mem "probeBuildFailure" false) (mem "probeBuiltHow" false) (mem "probeLabel" false) (mem "probeLineIn" false) (mem "probeLinksLibraries" false) (mem "probeNamed" false) (mem "runProbe" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "mapWithIndex" false) (mem "span" false))))
(DUse false (UseGroup ("string") ((mem "indexOf" false) (mem "startsWith" false) (mem "take" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Chunk" true) (mem "Region" true) (mem "Section" true) (mem "Splice" false) (mem "chunksOf" false) (mem "coreAlias" false) (mem "declsStart" false) (mem "decodeValue" false) (mem "endTag" false) (mem "freshProbeNonce" false) (mem "firstNonEmptyLine" false) (mem "linesIn" false) (mem "lookupChunk" false) (mem "mintNonce" false) (mem "noSplice" false) (mem "noncedPrefix" false) (mem "probeNameNonce" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeDependencyPrefix" false) (mem "runtimeShimModule" false) (mem "sentinelLine" false) (mem "spliceAfter" false) (mem "tagsInOrder" false) (mem "valuePrintExprWith" false) (mem "withRegions" false) (mem "withTarget" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "RunResult" false) (mem "DoctestBatch" true) (mem "buildDetailsFrom" false) (mem "exampleExpected" false) (mem "exampleLine" false) (mem "synthSrcNamed" false))))
(DTypeSig false "sentinelBase" (TyCon "String"))
(DFunDef false "sentinelBase" () (ELit (LString "@@__mdk_native_doctest__@@")))
(DTypeSig false "expectedTags" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "expectedTags" (PWild (PList) PWild) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" (PWild (PCons PWild PWild) (PList)) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "::" (EApp (EVar "intToString") (EVar "i")) (EBinOp "::" (EApp (EVar "valueTag") (EVar "i")) (EApp (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))))
(DTypeSig false "valueTag" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "valueTag" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ".value"))))
(DTypeSig false "forgedTranscript" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "forgedTranscript" ((PVar "backend")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: the probe printed a sentinel line this engine did not write, so the transcript no longer says which example each value belongs to. No example was judged from it."))))
(DTypeSig false "nativeSkipReason" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nativeSkipReason" ((PVar "backend") (PVar "target") (PVar "userDecls")) (EIf (EApp (EVar "dtProgramIsCore") (EVar "userDecls")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: SKIPPED "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " — it is the prelude itself, and `medaka build` cannot build stdlib/core.mdk as a program (issue #1334). No example was executed "))) (EApp (EVar "$core.display") (EApp (EVar "skippedHow") (EVar "backend")))) (ELit (LString ".")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skippedHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "skippedHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "skippedHow" ((PCon "WasmProbe")) (ELit (LString "on wasm")))
(DFunDef false "skippedHow" ((PCon "VmProbe")) (ELit (LString "on the VM")))
(DTypeSig false "dtProgramIsCore" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "dtProgramIsCore" ((PVar "prog")) (EBinOp "&&" (EApp (EVar "dtHasOrdering") (EVar "prog")) (EApp (EVar "dtHasFoldable") (EVar "prog"))))
(DTypeSig false "dtHasOrdering" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "dtHasOrdering" ((PList)) (EVar "False"))
(DFunDef false "dtHasOrdering" ((PCons (PRec "DData" ((rf "dataName" (PLit (LString "Ordering")))) false) PWild)) (EVar "True"))
(DFunDef false "dtHasOrdering" ((PCons PWild (PVar "rest"))) (EApp (EVar "dtHasOrdering") (EVar "rest")))
(DTypeSig false "dtHasFoldable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "dtHasFoldable" ((PList)) (EVar "False"))
(DFunDef false "dtHasFoldable" ((PCons (PRec "DInterface" ((rf "name" (PLit (LString "Foldable")))) true) PWild)) (EVar "True"))
(DFunDef false "dtHasFoldable" ((PCons PWild (PVar "rest"))) (EApp (EVar "dtHasFoldable") (EVar "rest")))
(DTypeSig true "runNativeDoctests" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "runNativeDoctests" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "batch")) (EBlock (DoLet false false (PRec "DoctestBatch" ((rf "examples" None) (rf "bindings" None)) false) (EVar "batch")) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRendered") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "bindings"))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EVar "rendered")) (EVar "batch")))))
(DTypeSig false "nativeRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))
(DFunDef false "nativeRendered" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EMatch (EApp (EApp (EApp (EVar "nativeSkipReason") (EVar "backend")) (EVar "target")) (EVar "userDecls")) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "Err") (EVar "reason"))) (arm (PCon "None") () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not create a scratch directory: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "doctestProbePrefixes")) (EVar "tsrc"))) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runInTmp") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "examples")) (EVar "synthResults")) (EVar "tmpDir")) (EVar "nonce"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "rendered"))))))))
(DTypeSig false "scratchEntryName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scratchEntryName" ((PVar "target")) (EBinOp "++" (ELit (LString "dt_")) (EApp (EVar "baseOf") (EVar "target"))))
(DTypeSig false "runInTmp" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))))))
(DFunDef false "runInTmp" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "examples") (PVar "synthResults") (PVar "tmpDir") (PVar "nonce")) (EBlock (DoLet false false (PVar "probe") (ERecordCreate "DoctestProbe" ((fa "dpBackend" (EVar "backend")) (fa "dpTarget" (EVar "target")) (fa "dpSource" (EVar "tsrc")) (fa "dpEntry" (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EApp (EVar "scratchEntryName") (EVar "target")))) (fa "dpOut" (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "dt_probe")))) (fa "dpTmp" (EVar "tmpDir")) (fa "dpExamples" (EVar "examples")) (fa "dpNonce" (EVar "nonce")) (fa "dpSplice" (EVar "noSplice"))))) (DoExpr (EMatch (EApp (EVar "scratchProbeManifest") (ERecordCreate "ScratchProbe" ((fa "spName" (ELit (LString "medaka_native_doctest"))) (fa "spTarget" (EVar "target")) (fa "spRuntimeDep" (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (fa "spTmpDir" (EVar "tmpDir")) (fa "spLinks" (EApp (EVar "probeLinksLibraries") (EVar "backend")))))) (arm (PCon "Err" (PCon "TargetPackages" (PVar "fault"))) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Err" (PCon "ScratchFailure" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not create the scratch manifest: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "manifest")) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "medaka.toml")))) (EVar "manifest")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not write the scratch manifest: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "writeAndRun") (EVar "probe")) (EVar "True")) (EVar "synthResults")))))))))
(DData Private "DoctestProbe" () ((variant "DoctestProbe" (ConNamed (field "dpBackend" (TyCon "ProbeBackend")) (field "dpTarget" (TyCon "String")) (field "dpSource" (TyCon "String")) (field "dpEntry" (TyCon "String")) (field "dpOut" (TyCon "String")) (field "dpTmp" (TyCon "String")) (field "dpExamples" (TyApp (TyCon "List") (TyCon "Example"))) (field "dpNonce" (TyCon "String")) (field "dpSplice" (TyCon "Splice"))))) ())
(DTypeSig false "writeAndRun" (TyFun (TyCon "DoctestProbe") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "writeAndRun" ((PVar "probe") (PVar "mayRetry") (PVar "synthResults")) (EBlock (DoLet false false (PVar "section") (EApp (EApp (EApp (EVar "doctestSection") (EFieldAccess (EVar "probe") "dpNonce")) (EFieldAccess (EVar "probe") "dpExamples")) (EVar "synthResults"))) (DoLet false false (PVar "source") (EApp (EApp (EVar "probeSource") (EFieldAccess (EVar "probe") "dpSource")) (EVar "section"))) (DoLet false false (PVar "splice") (EApp (EApp (EVar "spliceAfter") (EFieldAccess (EVar "section") "secImports")) (EFieldAccess (EVar "probe") "dpSource"))) (DoLet false false (PVar "regions") (EApp (EApp (EApp (EApp (EVar "doctestRegions") (EFieldAccess (EVar "probe") "dpNonce")) (EFieldAccess (EVar "probe") "dpExamples")) (EVar "synthResults")) (EApp (EVar "declsStart") (EVar "splice")))) (DoLet false false (PVar "written") (ERecordUpdate (EVar "probe") ((fa "dpSplice" (EApp (EApp (EVar "withRegions") (EVar "splice")) (EVar "regions")))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "probe") "dpEntry")) (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EFieldAccess (EVar "probe") "dpBackend")))) (ELit (LString " doctest runner: could not write the probe source: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "buildAndRun") (EVar "written")) (EVar "source")) (EVar "mayRetry")) (EVar "synthResults")))))))
(DTypeSig false "buildAndRun" (TyFun (TyCon "DoctestProbe") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "buildAndRun" ((PVar "probe") (PVar "source") (PVar "mayRetry") (PVar "synthResults")) (EBlock (DoLet false false (PVar "backend") (EFieldAccess (EVar "probe") "dpBackend")) (DoLet false false (PVar "target") (EFieldAccess (EVar "probe") "dpTarget")) (DoLet false false (PVar "entryPath") (EFieldAccess (EVar "probe") "dpEntry")) (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "entryPath")) (EFieldAccess (EVar "probe") "dpOut"))) (DoLet false false (PVar "extraRoots") (EApp (EApp (EVar "targetEntryRoots") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib")))) (EVar "target"))) (DoLet false false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EVar "extraRoots")) (fa "boRealTarget" (EApp (EVar "Some") (EVar "target")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "backend")) (EVar "paths")) (EFieldAccess (EVar "probe") "dpTmp")) (EVar "options")) (arm (PCon "Err" (PVar "rep")) () (EBlock (DoLet false false (PVar "whole") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "probeBuildFailure") (EVar "backend")) (EVar "paths")) (EFieldAccess (EVar "probe") "dpSplice")) (EVar "target")) (EVar "rep")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "blamedExamples") (EVar "probe")) (EVar "source")) (EVar "mayRetry")) (EVar "rep")) (arm (PCon "Some" (PVar "blames")) () (EApp (EApp (EApp (EApp (EVar "runWithout") (EVar "probe")) (EVar "blames")) (EVar "whole")) (EVar "synthResults"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "whole"))))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EApp (EVar "runProbe") (EVar "backend")) (EVar "paths")) (EListLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not run the compiled probe: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "errOut"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestRendered") (EVar "backend")) (EFieldAccess (EVar "probe") "dpNonce")) (EFieldAccess (EVar "probe") "dpExamples")) (EVar "synthResults")) (EVar "code")) (EVar "out")) (EApp (EApp (EApp (EApp (EVar "probeNamed") (EVar "entryPath")) (EFieldAccess (EVar "probe") "dpSplice")) (EVar "target")) (EVar "errOut"))))))))))
(DTypeSig false "blamedExamples" (TyFun (TyCon "DoctestProbe") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "BuildReport") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String"))))))))
(DFunDef false "blamedExamples" (PWild PWild (PCon "False") PWild) (EVar "None"))
(DFunDef false "blamedExamples" ((PVar "probe") (PVar "source") (PCon "True") (PVar "rep")) (EApp (EApp (EApp (EVar "exampleBlames") (EApp (EApp (EApp (EVar "bindingLines") (EFieldAccess (EVar "probe") "dpNonce")) (EApp (EMethodRef "length") (EFieldAccess (EVar "probe") "dpExamples"))) (EApp (EVar "splitNl") (EVar "source")))) (EFieldAccess (EVar "probe") "dpEntry")) (EApp (EVar "ppBuildReport") (EVar "rep"))))
(DTypeSig false "runWithout" (TyFun (TyCon "DoctestProbe") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "runWithout" ((PVar "probe") (PVar "blames") (PVar "whole") (PVar "synthResults")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "mapWithIndex") (EApp (EVar "unlessBlamed") (EVar "blames"))) (EVar "synthResults"))) (DoLet false false (PVar "others") (EIf (EApp (EApp (EDictApp "any") (EVar "isBuilt")) (EVar "kept")) (EApp (EApp (EApp (EVar "writeAndRun") (EVar "probe")) (EVar "False")) (EVar "kept")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "Err") (ELit (LString "not built"))))) (EVar "kept"))))) (DoExpr (EMatch (EVar "others") (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EVar "whole"))) (arm (PCon "Ok" (PVar "rendered")) () (EApp (EVar "Ok") (EApp (EApp (EVar "mapWithIndex") (EApp (EApp (EVar "blameAt") (EVar "probe")) (EVar "blames"))) (EVar "rendered"))))))))
(DTypeSig false "unlessBlamed" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "unlessBlamed" ((PVar "blames") (PVar "i") (PVar "synth")) (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EVar "blames")) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "not built")))) (arm (PCon "None") () (EVar "synth"))))
(DTypeSig false "isBuilt" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyCon "Bool")))
(DFunDef false "isBuilt" ((PCon "Ok" PWild)) (EVar "True"))
(DFunDef false "isBuilt" ((PCon "Err" PWild)) (EVar "False"))
(DTypeSig false "blameAt" (TyFun (TyCon "DoctestProbe") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "blameAt" ((PVar "probe") (PVar "blames") (PVar "i") (PVar "rendered")) (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EVar "blames")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EFieldAccess (EVar "probe") "dpBackend")))) (ELit (LString " doctest runner: could not build this example "))) (EApp (EVar "$core.display") (EApp (EVar "probeBuiltHow") (EFieldAccess (EVar "probe") "dpBackend")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "probeNamed") (EFieldAccess (EVar "probe") "dpEntry")) (EFieldAccess (EVar "probe") "dpSplice")) (EFieldAccess (EVar "probe") "dpTarget")) (EVar "text")))) (ELit (LString ""))))) (arm (PCon "None") () (EVar "rendered"))))
(DTypeSig true "bindingLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "bindingLines" ((PVar "nonce") (PVar "count") (PVar "lines")) (ELetGroup ((lgb "go" (clause (PWild PWild PWild (PList) (PVar "out")) (EVar "out")) (clause ((PVar "names") (PVar "n") (PVar "owner") (PCons (PVar "line") (PVar "rest")) (PVar "out")) (EBlock (DoLet false false (PVar "now") (EApp (EApp (EApp (EVar "lineOwner") (EVar "names")) (EVar "owner")) (EVar "line"))) (DoLet false false (PVar "marked") (EMatch (EVar "now") (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "M.insert") (EVar "n")) (EVar "i")) (EVar "out"))) (arm (PCon "None") () (EVar "out")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "names")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "now")) (EVar "rest")) (EVar "marked"))))))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i")) (EVar "i")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EDictApp "count") (ELit (LInt 1))) true)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "names")) (ELit (LInt 1))) (EVar "None")) (EVar "lines")) (EApp (EVar "M.fromList") (EListLit)))))))
(DTypeSig false "lineOwner" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "lineOwner" ((PVar "names") (PVar "owner") (PVar "line")) (EIf (EBinOp "==" (EVar "line") (ELit (LString "main ="))) (EVar "None") (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "firstWord") (EVar "line"))) (EVar "names")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Some") (EVar "i"))) (arm (PCon "None") () (EVar "owner")))))
(DTypeSig false "firstWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstWord" ((PVar "line")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString " "))) (EVar "line")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "take") (EVar "at")) (EVar "line"))) (arm (PCon "None") () (EVar "line"))))
(DTypeSig true "exampleBlames" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")))))))
(DFunDef false "exampleBlames" ((PVar "owners") (PVar "entry") (PVar "report")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "out")) (EApp (EVar "Some") (EVar "out"))) (clause ((PCons (PVar "block") (PVar "rest")) (PVar "out")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "blockLine") (EVar "entry")) (EVar "block"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "line")) (EVar "owners"))) (ELam ((PVar "example")) (ELet false (PVar "text") (EMatch (EApp (EApp (EVar "M.get") (EVar "example")) (EVar "out")) (arm (PCon "Some" (PVar "before")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "joinNl") (EVar "block")))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "joinNl") (EVar "block")))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "example")) (EVar "text")) (EVar "out"))))))))))) (EMatch (EApp (EVar "errorBlocks") (EApp (EVar "splitNl") (EVar "report"))) (arm (PList) () (EVar "None")) (arm (PVar "blocks") () (EApp (EApp (EVar "go") (EVar "blocks")) (EApp (EVar "M.fromList") (EListLit)))))))
(DTypeSig false "blockLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "blockLine" (PWild (PList)) (EVar "None"))
(DFunDef false "blockLine" ((PVar "entry") (PCons (PVar "first") PWild)) (EApp (EApp (EVar "probeLineIn") (EVar "entry")) (EVar "first")))
(DTypeSig false "errorBlocks" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "errorBlocks" ((PVar "lines")) (EMatch (EApp (EApp (EVar "dropWhile") (EVar "insideError")) (EVar "lines")) (arm (PList) () (EListLit)) (arm (PCons (PVar "first") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "body") (PVar "others")) (EApp (EApp (EVar "span") (EVar "insideError")) (EVar "rest"))) (DoExpr (EBinOp "::" (EBinOp "::" (EVar "first") (EVar "body")) (EApp (EVar "errorBlocks") (EVar "others"))))))))
(DTypeSig false "insideError" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "insideError" ((PVar "line")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "error"))) (EVar "line"))))
(DTypeSig true "doctestRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))
(DFunDef false "doctestRendered" ((PVar "backend") (PVar "nonce") (PVar "examples") (PVar "synthResults") (PVar "code") (PVar "out") (PVar "errOut")) (EBlock (DoLet false false (PVar "chunks") (EApp (EApp (EVar "chunksOf") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EApp (EApp (EVar "tagsInOrder") (EApp (EApp (EApp (EVar "expectedTags") (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (EVar "chunks")) (EBlock (DoLet false false (PVar "notes") (EApp (EApp (EApp (EApp (EVar "abortNotes") (EVar "backend")) (EVar "code")) (EVar "errOut")) (EApp (EVar "isEmptyChunks") (EVar "chunks")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "chunks")) (EVar "notes")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))))) (EApp (EVar "Err") (EApp (EVar "forgedTranscript") (EVar "backend")))))))
(DTypeSig false "probeSource" (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyCon "String"))))
(DFunDef false "probeSource" ((PVar "tsrc") (PVar "section")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "withTarget") (EFieldAccess (EVar "section") "secImports")) (EVar "tsrc")) (EFieldAccess (EVar "section") "secDecls")) (EListLit (ELit (LString "")) (ELit (LString "main =")))) (EFieldAccess (EVar "section") "secEntry")) (EListLit (ELit (LString ""))))))
(DTypeSig true "doctestSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Section")))))
(DFunDef false "doctestSection" ((PVar "nonce") (PVar "examples") (PVar "synthResults")) (ERecordCreate "Section" ((fa "secPrefix" (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (fa "secImports" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "import core as ")) (EApp (EVar "$core.display") (EApp (EVar "coreAlias") (EVar "nonce")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ""))))) (fa "secDecls" (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (fa "secEntry" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "endTag")))) (ELit (LString "\"")))))))))
(DTypeSig true "doctestProbePrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "doctestProbePrefixes" () (EListLit (ELit (LString "__ndt_")) (ELit (LString "NpCore_")) (ELit (LString "NpRuntime_")) (EVar "runtimeDependencyPrefix")))
(DTypeSig false "bindingSource" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyCon "String")))))
(DFunDef false "bindingSource" ((PVar "nonce") (PVar "i")) (EApp (EApp (EVar "synthSrcNamed") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "coreAlias") (EVar "nonce")))) (ELit (LString ".debug")))) (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i"))))
(DTypeSig false "probeBindingName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "probeBindingName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__ndt_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "synthLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "synthLines" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "synthLines" (PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "synthLines" ((PVar "nonce") (PVar "i") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "bindingSource") (EVar "nonce")) (EVar "i")) (EVar "ex")) (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DFunDef false "synthLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DTypeSig true "doctestRegions" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Region")))))))
(DFunDef false "doctestRegions" ((PVar "nonce") (PVar "examples") (PVar "synthResults") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "at") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBlock (DoLet false false (PVar "count") (EApp (EVar "linesIn") (EListLit (EApp (EApp (EApp (EVar "bindingSource") (EVar "nonce")) (EVar "i")) (EVar "ex"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "Region") (EVar "at")) (EDictApp "count")) (EApp (EVar "exampleLine") (EVar "ex"))) (ELit (LString "doctest"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "at") (EDictApp "count"))) (EVar "rest")) (EVar "srRest")))))) (clause ((PVar "i") (PVar "at") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "at")) (EVar "rest")) (EVar "srRest"))) (clause (PWild PWild PWild PWild) (EListLit)))) (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "start")) (EVar "examples")) (EVar "synthResults"))))
(DTypeSig false "mainLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "mainLines" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "mainLines" (PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBlock (DoLet false false (PVar "print") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn")))) (DoLet false false (PVar "sentinel") (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce")))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EDictApp "print"))) (ELit (LString " \""))) (EApp (EVar "$core.display") (EApp (EVar "sentinel") (EApp (EVar "intToString") (EVar "i"))))) (ELit (LString "\""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "resultName") (EVar "nonce")) (EVar "i")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i")))) (ELit (LString " ()"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EDictApp "print"))) (ELit (LString " \"\\n"))) (EApp (EVar "$core.display") (EApp (EVar "sentinel") (EApp (EVar "valueTag") (EVar "i"))))) (ELit (LString "\"")))) (EApp (EApp (EApp (EVar "valueLines") (EVar "nonce")) (EVar "i")) (EVar "ex"))) (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))))
(DTypeSig false "resultName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "resultName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i")))) (ELit (LString "r"))))
(DTypeSig false "valueLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "valueLines" ((PVar "nonce") (PVar "i") (PVar "ex")) (EMatch (EApp (EVar "exampleExpected") (EVar "ex")) (arm (PCon "Some" PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "valuePrintExprWith") (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".putStrLn")))) (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".debugStringLit")))) (EApp (EApp (EVar "resultName") (EVar "nonce")) (EVar "i"))))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "abortNote" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "abortNote" ((PVar "backend") (PVar "code") (PVar "errOut")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest run ended (probe exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ") before this example was reported"))) (EApp (EVar "$core.display") (EApp (EVar "abortDetail") (EVar "errOut")))) (ELit (LString ""))))
(DTypeSig false "abortDetail" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "abortDetail" ((PVar "errOut")) (EBlock (DoLet false false (PVar "detail") (EApp (EVar "firstNonEmptyLine") (EApp (EVar "splitNl") (EVar "errOut")))) (DoExpr (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString " — ")) (EVar "detail"))))))
(DTypeSig false "abortNotes" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "abortNotes" ((PVar "backend") (PVar "code") (PVar "errOut") (PCon "False")) (EBlock (DoLet false false (PVar "note") (EApp (EApp (EApp (EVar "abortNote") (EVar "backend")) (EVar "code")) (EVar "errOut"))) (DoExpr (ETuple (EVar "note") (EVar "note")))))
(DFunDef false "abortNotes" ((PVar "backend") (PVar "code") (PVar "errOut") (PCon "True")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest run ended (probe exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ") before its first example: a top-level value failed as the module was initialised, so no example ran"))) (EApp (EVar "$core.display") (EApp (EVar "abortDetail") (EVar "errOut")))) (ELit (LString ""))) (ELit (LString "not run: the module failed as it was initialised (told at the first example)"))))
(DTypeSig false "isEmptyChunks" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyCon "Bool")))
(DFunDef false "isEmptyChunks" ((PList)) (EVar "True"))
(DFunDef false "isEmptyChunks" (PWild) (EVar "False"))
(DTypeSig false "renderAll" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderAll" (PWild PWild PWild (PList) PWild) (EListLit))
(DFunDef false "renderAll" (PWild PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "renderAll" ((PVar "chunks") (PTuple (PVar "note") (PVar "later")) (PVar "i") (PCons PWild (PVar "rest")) (PCons (PVar "sr") (PVar "srRest"))) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "renderOne") (EVar "chunks")) (EVar "note")) (EVar "i")) (EVar "sr"))) (DoLet false false (PVar "next") (EIf (EBinOp "==" (EVar "r") (EApp (EVar "Err") (EVar "note"))) (ETuple (EVar "later") (EVar "later")) (ETuple (EVar "note") (EVar "later")))) (DoExpr (EBinOp "::" (EVar "r") (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "chunks")) (EVar "next")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))))
(DTypeSig false "renderOne" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "renderOne" (PWild PWild PWild (PCon "Err" PWild)) (EApp (EVar "Err") (ELit (LString "example did not parse"))))
(DFunDef false "renderOne" ((PVar "chunks") (PVar "note") (PVar "i") (PCon "Ok" PWild)) (EMatch (EApp (EApp (EVar "lookupChunk") (EApp (EVar "valueTag") (EVar "i"))) (EVar "chunks")) (arm (PCon "Some" (PCon "Chunk" PWild (PVar "ls") (PCon "True"))) () (EMatch (EApp (EVar "decodeValue") (EVar "ls")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EVar "v"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "note"))))) (arm (PCon "Some" (PCon "Chunk" PWild PWild (PCon "False"))) () (EApp (EVar "Err") (EVar "note"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "note")))))
