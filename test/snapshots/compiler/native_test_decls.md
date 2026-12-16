# META
source_lines=617
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/native_test_decls.mdk — the NATIVE execution engine for
-- `test "…"` declarations (`medaka test --native`, issue #2588 / epic #2600).
--
-- ⚠️ NOT named `native_test.mdk`.  A compiler path ending in `_test.mdk` is a
-- TEST SIBLING by convention ([P-TEST-SIBLING]) and three computations subtract
-- that suffix: both source fingerprints in `test/build_native_medaka.sh`, their
-- mirror `liveSourceFingerprint` in `compiler/driver/medaka_cli.mdk`, and the
-- compiler family of `test/diff_compiler_snapshot_frontend_test.mdk`.  Under the
-- shorter name this production module would neither trigger an emitter rebuild
-- nor mark a binary stale when edited, and would owe no blessed snapshot —
-- MEASURED: `find compiler -name '*.mdk' -not -name '*_test.mdk'` excludes it.
--
-- It builds the probe for either backend (`tools/probe_backend.mdk`).
--
-- `compiler/tools/native_doctest.mdk` does this for DOCTESTS.  This module is
-- its sibling for the `test "…"` phase: it is the TEMPLATE, not shared code.
-- The two arms differ in what they have to synthesize — a doctest already owns
-- a source expression (`synthSrc`), a `test "…"` decl owns an `Expr` — so the
-- probe programs are generated differently even though the build/run/abort
-- machinery has the same shape.
--
-- ── the contract ────────────────────────────────────────────────────────────
-- The probe only ever PRINTS.  It prints, per test, the `Expectation`'s
-- constructor tag and its rendered operands, each between sentinel lines; the
-- DRIVER decides pass/fail.  A compiled program that printed its own `ok`/`FAIL`
-- lines would let a miscompiled `String ==` mark its own homework green — the
-- precise class of bug a native arm exists to catch.
--
-- ── one build per FILE, not per test ────────────────────────────────────────
-- `medaka build` is clang-bound (seconds), so the whole file becomes ONE
-- program: the target's verbatim source ++ one `__ts_i__` binding per test ++
-- one `__tse_i__` printer per test ++ a synthesized `main`.
--
-- VERBATIM source for the module, printed source for the BODIES: a `test "…"`
-- decl's body is only reachable as an `Expr` (a `DTest` body does not emit —
-- `compiler/ir/dce.mdk`), so it is re-rendered through `printer.declToString`
-- as an ordinary binding.  The module around it is never round-tripped.
--
-- ── the abort rule ──────────────────────────────────────────────────────────
-- If the probe dies partway (a `panic` in test 9 of 64), every test whose
-- chunks are missing or unterminated is reported `Errored` naming the abort —
-- never dropped, never counted as passing.  "This didn't run" must never look
-- like "this passed".

import support.path.{hostText, joinPath, baseOf}
import frontend.ast.{Decl(..), Expr, Pat(..), noDeclLoc, noBinderId}
import driver.build_cmd.{
  makeTempDir,
  ScratchManifestError(..),
  ScratchProbe(..),
  scratchProbeManifest,
  cleanupTempDir,
  probeBuildPaths,
  BuildOptions(..),
  probeBuildOptions,
}
import driver.loader.{targetEntryRoots}
import support.util.{joinNl, splitNl, startsWith}
import list.{reverse}
import string.{trimAscii}
import tools.doctest.{ExResult(..), withPrinted}
import tools.probe_backend.{
  ProbeBackend,
  buildProbe,
  probeBuildFailure,
  probeLabel,
  probeLinksLibraries,
  probeNamed,
  runProbe,
}
import tools.probe_transcript.{
  Chunk(..),
  Section(..),
  Splice,
  chunksOf,
  decodeValue,
  endTag,
  freshProbeNonce,
  abortLine,
  lookupChunk,
  mintNonce,
  noncedPrefix,
  probeNameNonce,
  runtimeAlias,
  runtimeDependencyName,
  runtimeDependencyPrefix,
  runtimeShimModule,
  sentinelLine,
  spliceAfter,
  startTag,
  tagsInOrder,
  valuePrintExprWith,
  withTarget,
}
import tools.printer.{declToString}

-- ── sentinels ───────────────────────────────────────────────────────────────
-- The transcript format itself — how a sentinel delimits a value and what makes
-- one complete — lives in `tools/probe_transcript.mdk`, shared with the doctest
-- engine.  What is per-engine is the PREFIX base (so neither engine can read
-- the other's transcript) and the tag vocabulary below.
--
-- The per-run nonce `mintNonce` draws in `nativeRendered` — a target's
-- spliced-in source is fixed before that draw happens, so it cannot spell the
-- resulting prefix. See `probe_transcript.mdk`'s "the nonce".
sentinelBase : String
sentinelBase = "@@__mdk_native_test__@@"

-- Chunk tags, per test index: `<i>.start` (see `startTag` in
-- `probe_transcript.mdk`) is printed BEFORE the body is forced, so a body that
-- panics leaves its own start chunk unterminated and is named rather than
-- blamed on its predecessor.  `<i>.tag`/`.msg`/`.exp`/`.act` carry the
-- `Expectation`'s constructor and its three rendered fields.

fieldTag : Int -> String -> String
fieldTag i f = "\{intToString i}.\{f}"

-- Every tag this engine's probe prints, in the order it prints them — the
-- sequence `tagsInOrder` holds the transcript to.
expectedTags : Int -> List (String, Int, Expr) -> List String
expectedTags _ [] = [endTag]
expectedTags i (_ :: rest) =
  [
      startTag i,
      fieldTag i "tag",
      fieldTag i "msg",
      fieldTag i "exp",
      fieldTag i "act",
    ]
    ++ expectedTags (i + 1) rest

-- ── entry point ─────────────────────────────────────────────────────────────
-- `tests` is `(name, line, RAW body)` in the same order and after the same
-- `--filter` the interpreter arm applies, so index `i` here is the same test
-- the driver names at index `i`.  The result is one `ExResult` per test,
-- positionally aligned.  A target that cannot build reports the BUILD's own
-- error on every test, which is loud by construction.
export
runNativeTests : ProbeBackend ->
  String ->
  String ->
  List (String, Int, Expr) ->
  <IO> List ExResult
runNativeTests backend target tsrc tests =
  match nativeRendered backend target tsrc tests
    Err reason => map (_ => Errored reason) tests
    Ok results => results

nativeRendered : ProbeBackend ->
  String ->
  String ->
  List (String, Int, Expr) ->
  <IO> Result String (List ExResult)
nativeRendered backend target tsrc tests = match makeTempDir ()
  Err e =>
    Err
      "\{probeLabel backend} test runner: could not create a scratch directory: \{e}"
  Ok tmpDir =>
    -- The nonce is drawn HERE, before the probe source is written, so it
    -- reaches `runInTmp` in time to land in the generated code the target's
    -- own (already-fixed) source cannot see or influence.
    let nonce = freshProbeNonce (mintNonce ()) testProbePrefixes tsrc
    -- `results` is bound (and so fully forced — Medaka is strict) BEFORE the
    -- teardown, so the probe binary still exists while it runs.
    let results = runInTmp backend target tsrc tests tmpDir nonce
    cleanupTempDir tmpDir
    results

-- ── the scratch project ─────────────────────────────────────────────────────
-- The copy's internal externs are not judged here: `medaka test` judged them
-- at the target's real path before the probe is built, as `native_doctest.mdk`
-- says of its own copy.  The manifest carries the target project's own
-- `[dependencies]`, without which the probe cannot resolve a cross-project
-- import the interpreter arm resolves fine — see `scratchProbeManifest`.

-- Named `ts_<basename>` so the copy cannot claim the same module id as the
-- original (which the loader would then have to choose between).
scratchEntryName : String -> String
scratchEntryName target = "ts_" ++ baseOf target

runInTmp : ProbeBackend ->
  String ->
  String ->
  List (String, Int, Expr) ->
  String ->
  String ->
  <IO> Result String (List ExResult)
runInTmp backend target tsrc tests tmpDir nonce =
  let entryPath = joinPath tmpDir (scratchEntryName target)
  let section = testSection nonce 0 tests
  let outPath = joinPath tmpDir "ts_probe"
  match scratchProbeManifest ScratchProbe {
    spName = "medaka_native_test",
    spTarget = target,
    spRuntimeDep = runtimeDependencyName nonce,
    spTmpDir = tmpDir,
    spLinks = probeLinksLibraries backend,
  }
    Err (TargetPackages fault) => Err fault
    Err (ScratchFailure e) =>
      Err
        "\{probeLabel backend} test runner: could not create the scratch manifest: \{e}"
    Ok manifest => match writeFile (joinPath tmpDir "medaka.toml") manifest
      Err e =>
        Err
          "\{probeLabel backend} test runner: could not write the scratch manifest: \{hostText e}"
      Ok _ => match writeFile entryPath (probeSource tsrc section)
        Err e =>
          Err
            "\{probeLabel backend} test runner: could not write the probe source: \{hostText e}"
        Ok _ =>
          buildAndRun
            backend
            (spliceAfter section.secImports tsrc)
            target
            entryPath
            outPath
            tmpDir
            tests
            nonce

buildAndRun : ProbeBackend ->
  Splice ->
  String ->
  String ->
  String ->
  String ->
  List (String, Int, Expr) ->
  String ->
  <IO> Result String (List ExResult)
buildAndRun backend splice target entryPath outPath tmpDir tests nonce =
  let paths = probeBuildPaths entryPath outPath
  -- The scratch entry sits in a `mktemp -d`, so its own search roots resolve
  -- nothing; the target's real roots are passed as extraRoots.
  let extraRoots = targetEntryRoots (joinPath paths.bpRoot "stdlib") target
  -- boStrictEmit = True (#2679): the probe is written, built and RUN in one
  -- breath, so the emitter's warn-first #2089 note reaches no reader — without
  -- the gate armed, a target the emitter records type errors for still links and
  -- reports `pass`.
  let options = { probeBuildOptions |
    boExtraRoots = extraRoots,
    boRealTarget = Some target,
  }
  match buildProbe backend paths tmpDir options
    Err rep =>
      Err
        "\{probeLabel backend} test runner: \{probeBuildFailure backend paths splice target rep}"
    Ok _ => match runProbe backend paths []
      Err e =>
        Err
          "\{probeLabel backend} test runner: could not run the compiled probe: \{e}"
      Ok (code, out, errOut) =>
        testsRendered
          backend
          nonce
          0
          tests
          code
          out
          (probeNamed entryPath splice target errOut)

-- One probe run's exit code, stdout and stderr, read back as one `ExResult`
-- per test.  `first` is the index the section numbered its first test with
-- (`testSection`).
testsRendered : ProbeBackend ->
  String ->
  Int ->
  List (String, Int, Expr) ->
  Int ->
  String ->
  String ->
  Result String (List ExResult)
testsRendered backend nonce first tests code out errOut =
  let prefix = noncedPrefix sentinelBase nonce
  let chunks = chunksOf prefix (splitNl out)
  let errLines = splitNl errOut
  let abort = abortLine (filter (unmarked prefix) errLines)
  if tagsInOrder (expectedTags first tests) chunks then
    Ok
      (renderAll
        backend
        (Streams chunks (chunksOf prefix errLines))
        (Abort abort (abortNote backend code abort))
        first
        tests)
  else
    Err (forgedTranscript backend)

-- The probe's two streams as chunks: standard output, which carries every
-- verdict, and standard error, which carries only the start tag of each test
-- (`mainLines`), so that what a test wrote there can be told from its
-- neighbours'.
data Streams = Streams (List Chunk) (List Chunk)

-- A line of the probe's standard error that is not one of its own tags.
unmarked : String -> String -> Bool
unmarked prefix line = not (startsWith prefix line)

-- `testsRendered` with a whole-run error reported on every test, as
-- `runNativeTests` reports one.
export
testResultsFromRun : ProbeBackend ->
  String ->
  Int ->
  List (String, Int, Expr) ->
  Int ->
  String ->
  String ->
  List ExResult
testResultsFromRun backend nonce first tests code out errOut =
  match testsRendered backend nonce first tests code out errOut
    Err reason => map (_ => Errored reason) tests
    Ok results => results

-- ── the probe program ───────────────────────────────────────────────────────
-- THE PROBE MAY NOT NAME `Pass` OR `Fail`.  The target's source is spliced
-- into THIS module's scope, so a target that declares constructors of its own
-- spelled `Pass`/`Fail` (a real shape — `test/compiler_test_fixtures/
-- ctor_collision_test_seam/verdict.mdk` declares exactly that, pinning the
-- analogous eval-engine exemption) wins the bare name over anything this file
-- imports, and the printers below stop being about `Expectation` at all.  So
-- `test` is imported UNDER AN ALIAS and the result is read through the
-- accessors in `stdlib/test.mdk`, which resolve those constructors in the one
-- module where they are unambiguous.  An alias-qualified name cannot be
-- shadowed by anything the target declares.  The alias is Uppercase because the
-- parser requires it of every module alias.
--
-- A second `import test` line beside the target's own is accepted (imports are
-- name lists, not module claims), and the target must already import `test` or
-- its bodies could not have produced an `Expectation`.
--
-- ⚠️ `main` MUST be a zero-arg VALUE. `main () = …` is a silent no-op
-- ([T-MAIN-ZERO-ARG]), which here would present as every test aborting.
-- Referencing every `__tse_i__` from `main` is also what keeps `dceFilter` from
-- dropping them.
expectationAlias : String -> String
expectationAlias nonce = "NpTest_\{probeNameNonce nonce}"

-- The generated names this engine's probe uses, which a nonce must avoid.
export
testProbePrefixes : List String
testProbePrefixes = [
  "__ts_",
  "__tse_",
  "__tsv_",
  "NpTest_",
  "NpRuntime_",
  runtimeDependencyPrefix,
]

probeSource : String -> Section -> String
probeSource tsrc section =
  joinNl
    (withTarget section.secImports tsrc
      ++ section.secDecls
      ++ ["main ="]
      ++ section.secEntry
      ++ [""])

-- This engine's part of a probe, as `tools/native_probe.mdk` merges it with
-- the other native arms of the same file: the sentinel prefix, the import
-- lines, the per-test bindings and printers, and the body that prints the
-- transcript.  Tests are numbered from `first`, so two sections of one probe
-- never bind the same name.
export
testSection : String -> Int -> List (String, Int, Expr) -> Section
testSection nonce first tests = Section {
  secPrefix = noncedPrefix sentinelBase nonce,
  secImports = [
    "import test as \{expectationAlias nonce}",
    "import \{runtimeShimModule nonce} as \{runtimeAlias nonce}",
  ],
  secDecls = testBindings nonce first tests,
  secEntry =
    mainLines nonce first tests
      ++ [
        "  let _ = \{errorMark nonce endTag}",
        "  \{runtimeAlias nonce}.putStrLn \"\{sentinelLine (noncedPrefix sentinelBase nonce) endTag}\"",
      ],
}

-- The statement that writes [tag] to standard error.  It goes through the
-- runtime catalog, as the report does: the catalog imports nothing, so a probe
-- of a module the stdlib's `io` imports still reads `io`'s recorded interface.
-- The line break before the tag ends a line the test left open, so the tag
-- starts a line of its own.
errorMark : String -> String -> String
errorMark nonce tag =
  "\{runtimeAlias nonce}.ePutStrLn \"\\n\{sentinelLine (noncedPrefix sentinelBase nonce) tag}\""

bindingName : String -> Int -> String
bindingName nonce i = "__ts_\{probeNameNonce nonce}_\{intToString i}__"

printerName : String -> Int -> String
printerName nonce i = "__tse_\{probeNameNonce nonce}_\{intToString i}__"

valueName : String -> Int -> String
valueName nonce i = "__tsv_\{probeNameNonce nonce}_\{intToString i}__"

-- Per test: the body as a binding, plus a printer that emits the constructor
-- tag and the three rendered fields between sentinels.
--
-- BOTH take a `Unit` parameter, and the body's is load-bearing, not symmetry.
-- MEASURED: the native backend evaluates a top-level NULLARY binding eagerly,
-- before `main` runs, when its body is a direct effect or panic —
-- `boom = panic "boom"` kills the program before `main`'s first `putStrLn`
-- reaches stdout, where the interpreter prints it first.  The behavior is
-- shape-dependent: `x = bump ()` is forced at startup, but
-- `x = debug (bump ())` is not.  As nullary bindings, test bodies of the
-- forced shape would be forced at startup, so one panicking test would abort the
-- probe before ANY sentinel was printed and the whole file would report as one
-- undifferentiated abort.  Under a parameter the body is evaluated where it is called — inside `main`, in test
-- order — which is what gives the abort rule its per-test attribution.
testBindings : String -> Int -> List (String, Int, Expr) -> List String
testBindings _ _ [] = []
testBindings nonce i ((_, _, body) :: rest) =
  [
      declToString
        (DFunDef False (bindingName nonce i) [PWild] body noDeclLoc noBinderId),
      "",
    ]
    ++ printerDecl nonce i
    ++ testBindings nonce (i + 1) rest

-- The body is forced by the `let` BEFORE the first field sentinel, which is
-- what keeps the abort rule's attribution: a body that panics leaves its own
-- `<i>.start` chunk unterminated, and whatever the body printed on its own
-- account lands in that chunk rather than inside a field.  The first field
-- sentinel follows a line break, so a body that left a line open does not
-- take the sentinel onto it.
printerDecl : String -> Int -> List String
printerDecl nonce i =
  [
      "\{printerName nonce i} _ =",
      "  let \{valueName nonce i} = \{bindingName nonce i} ()",
    ]
    ++ emitAfter "\\n" nonce i "tag" (accessor nonce "expectationTag" i)
    ++ emit nonce i "msg" (accessor nonce "expectationMessage" i)
    ++ emit nonce i "exp" (accessor nonce "expectationExpected" i)
    ++ lastEmit nonce i "act" (accessor nonce "expectationActual" i)
    ++ [""]

accessor : String -> String -> Int -> String
accessor nonce f i = "\{expectationAlias nonce}.\{f} \{valueName nonce i}"

emit : String -> Int -> String -> String -> List String
emit nonce i f expr = emitAfter "" nonce i f expr

-- [emit], with [lead] written before the sentinel.
emitAfter : String -> String -> Int -> String -> String -> List String
emitAfter lead nonce i f expr = [
  "  let _ = \{runtimeAlias nonce}.putStrLn \"\{lead}\{sentinelLine (noncedPrefix sentinelBase nonce) (fieldTag i f)}\"",
  "  let _ = \{valuePrintExprWith (runtimeAlias nonce ++ ".putStrLn") (runtimeAlias nonce ++ ".debugStringLit") expr}",
]

lastEmit : String -> Int -> String -> String -> List String
lastEmit nonce i f expr = [
  "  let _ = \{runtimeAlias nonce}.putStrLn \"\{sentinelLine (noncedPrefix sentinelBase nonce) (fieldTag i f)}\"",
  "  \{valuePrintExprWith (runtimeAlias nonce ++ ".putStrLn") (runtimeAlias nonce ++ ".debugStringLit") expr}",
]

mainLines : String -> Int -> List (String, Int, Expr) -> List String
mainLines _ _ [] = []
mainLines nonce i (_ :: rest) =
  [
      "  let _ = \{errorMark nonce (startTag i)}",
      "  let _ = \{runtimeAlias nonce}.putStrLn \"\{sentinelLine (noncedPrefix sentinelBase nonce) (startTag i)}\"",
      "  let _ = \{printerName nonce i} ()",
    ]
    ++ mainLines nonce (i + 1) rest

-- ── reading the probe's stdout back ─────────────────────────────────────────

-- A complete field: present, closed by a following sentinel, and decodable
-- back from the quoted form the probe printed it in.
completeField : List Chunk -> Int -> String -> Option String
completeField chunks i f = match lookupChunk (fieldTag i f) chunks
  Some (Chunk _ ls True) => decodeValue ls
  _ => None

startedTest : List Chunk -> Int -> Bool
startedTest chunks i = isSome (lookupChunk (startTag i) chunks)

-- A transcript carrying a sentinel line this engine did not write.  Values are
-- printed quoted so a value cannot spell one; a test's own `println` output
-- still can, and reaching here means one did.  Every test is `Errored`: no
-- chunk in such a transcript is known to belong to the test whose tag it wears.
forgedTranscript : ProbeBackend -> String
forgedTranscript backend =
  "\{probeLabel backend} test runner: the probe printed a sentinel line this engine did not write, so the transcript no longer says which test each value belongs to. No verdict was read from it."

-- ⚠️ THE ABORT RULE.  A test whose four fields are not all complete is
-- `Errored` NAMING the abort.  It is never dropped and never treated as a pass.
-- A test that had STARTED when the probe died is named as the one that died in;
-- one that never started is named as never reached.
abortNote : ProbeBackend -> Int -> String -> String
abortNote backend code detail =
  let suffix = if detail == "" then "" else " — " ++ detail
  "\{probeLabel backend} test run ended (probe exit \{intToString code})\{suffix}"

startedNote : String -> String
startedNote note = "\{note}; the abort happened while this test was running"

-- A test the run never reached did not fail: it did not run.  [culprit] is
-- the test the run ended in, when one had started; its own row carries the
-- abort, so this one only points at it.
notReachedNote : Option String -> String -> String
notReachedNote (Some culprit) _ =
  "not run: the run ended in the earlier test `\{culprit}`"
notReachedNote None note = "not run: the run ended before this test (\{note})"

renderAll : ProbeBackend ->
  Streams ->
  Abort ->
  Int ->
  List (String, Int, Expr) ->
  List ExResult
renderAll backend streams abort first tests =
  renderFrom backend streams abort (culpritOf streams first tests) first tests

-- The name of the test the run ended in: the one that started and left its
-- fields incomplete.
culpritOf : Streams -> Int -> List (String, Int, Expr) -> Option String
culpritOf _ _ [] = None
culpritOf (streams@(Streams chunks _)) i ((name, _, _) :: rest)
  | startedTest chunks i && isNone (completeField chunks i "act") = Some name
  | otherwise = culpritOf streams (i + 1) rest

renderFrom : ProbeBackend ->
  Streams ->
  Abort ->
  Option String ->
  Int ->
  List (String, Int, Expr) ->
  List ExResult
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
renderFrom _ _ _ _ _ [] = []
renderFrom backend streams abort culprit i (_ :: rest) =
  renderOne backend streams abort culprit i
    :: renderFrom backend streams abort culprit (i + 1) rest

-- How the probe ended: the runtime's abort line (empty when it wrote none) and
-- the note that quotes it.
data Abort = Abort String String

-- Test [i]'s verdict, and under a verdict that is not a pass, what the test
-- wrote to each stream while it ran.  The runtime writes its abort line to the
-- stream of the test that died, after everything that test wrote; the note
-- quotes it, so it is not shown again as the test's own.
renderOne : ProbeBackend -> Streams -> Abort -> Option String -> Int -> ExResult
renderOne backend (Streams chunks errChunks) (Abort abort note) culprit i =
  let errLines = printedIn errChunks i
  let own =
    if isNone (completeField chunks i "act") then
      withoutLast abort errLines
    else
      errLines
  withPrinted
    (joinNl (printedIn chunks i))
    (joinNl own)
    (verdictOf backend chunks note culprit i)

-- What test [i] wrote to a stream: the lines after its start tag.
printedIn : List Chunk -> Int -> List String
printedIn chunks i = match lookupChunk (startTag i) chunks
  Some (Chunk _ lines _) => lines
  None => []

-- [lines] without the last of them that reads [line], if one does.
withoutLast : String -> List String -> List String
withoutLast "" lines = lines
withoutLast line lines = reverse (withoutFirst line (reverse lines))

withoutFirst : String -> List String -> List String
withoutFirst _ [] = []
withoutFirst line (l :: rest)
  | trimAscii l == line = rest
  | otherwise = l :: withoutFirst line rest

verdictOf : ProbeBackend ->
  List Chunk ->
  String ->
  Option String ->
  Int ->
  ExResult
verdictOf backend chunks note culprit i = match completeField chunks i "act"
  None =>
    if startedTest chunks i then
      Errored (startedNote note)
    else
      Errored (notReachedNote culprit note)
  Some actual =>
    fromFields
      backend
      note
      (completeField chunks i "tag")
      (completeField chunks i "msg")
      (completeField chunks i "exp")
      actual

-- The driver's judgement, and the only place it is made: the probe reported a
-- constructor tag and three rendered strings, and `Pass` is what a passing test
-- looks like.  An unrecognized tag is an error, not a pass.
fromFields : ProbeBackend ->
  String ->
  Option String ->
  Option String ->
  Option String ->
  String ->
  ExResult
fromFields _ _ (Some "Pass") _ (Some expected) actual = Pass expected actual
fromFields _ _ (Some "Fail") (Some msg) (Some expected) actual =
  Fail msg expected actual
fromFields backend note _ _ _ _ =
  Errored
    "\{probeLabel backend} test runner: the probe's output for this test was incomplete (\{note})"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false) (mem "baseOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false) (mem "Pat" true) (mem "noDeclLoc" false) (mem "noBinderId" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "makeTempDir" false) (mem "ScratchManifestError" true) (mem "ScratchProbe" true) (mem "scratchProbeManifest" false) (mem "cleanupTempDir" false) (mem "probeBuildPaths" false) (mem "BuildOptions" true) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "ExResult" true) (mem "withPrinted" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "buildProbe" false) (mem "probeBuildFailure" false) (mem "probeLabel" false) (mem "probeLinksLibraries" false) (mem "probeNamed" false) (mem "runProbe" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Chunk" true) (mem "Section" true) (mem "Splice" false) (mem "chunksOf" false) (mem "decodeValue" false) (mem "endTag" false) (mem "freshProbeNonce" false) (mem "abortLine" false) (mem "lookupChunk" false) (mem "mintNonce" false) (mem "noncedPrefix" false) (mem "probeNameNonce" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeDependencyPrefix" false) (mem "runtimeShimModule" false) (mem "sentinelLine" false) (mem "spliceAfter" false) (mem "startTag" false) (mem "tagsInOrder" false) (mem "valuePrintExprWith" false) (mem "withTarget" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "declToString" false))))
(DTypeSig false "sentinelBase" (TyCon "String"))
(DFunDef false "sentinelBase" () (ELit (LString "@@__mdk_native_test__@@")))
(DTypeSig false "fieldTag" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fieldTag" ((PVar "i") (PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))
(DTypeSig false "expectedTags" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "expectedTags" (PWild (PList)) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "++" (EListLit (EApp (EVar "startTag") (EVar "i")) (EApp (EApp (EVar "fieldTag") (EVar "i")) (ELit (LString "tag"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (ELit (LString "msg"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (ELit (LString "exp"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (ELit (LString "act")))) (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "runNativeTests" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ExResult"))))))))
(DFunDef false "runNativeTests" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "tests")) (EMatch (EApp (EApp (EApp (EApp (EVar "nativeRendered") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "tests")) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "Errored") (EVar "reason")))) (EVar "tests"))) (arm (PCon "Ok" (PVar "results")) () (EVar "results"))))
(DTypeSig false "nativeRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExResult")))))))))
(DFunDef false "nativeRendered" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "tests")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not create a scratch directory: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "testProbePrefixes")) (EVar "tsrc"))) (DoLet false false (PVar "results") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runInTmp") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "tests")) (EVar "tmpDir")) (EVar "nonce"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "results"))))))
(DTypeSig false "scratchEntryName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scratchEntryName" ((PVar "target")) (EBinOp "++" (ELit (LString "ts_")) (EApp (EVar "baseOf") (EVar "target"))))
(DTypeSig false "runInTmp" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExResult")))))))))))
(DFunDef false "runInTmp" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "tests") (PVar "tmpDir") (PVar "nonce")) (EBlock (DoLet false false (PVar "entryPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EApp (EVar "scratchEntryName") (EVar "target")))) (DoLet false false (PVar "section") (EApp (EApp (EApp (EVar "testSection") (EVar "nonce")) (ELit (LInt 0))) (EVar "tests"))) (DoLet false false (PVar "outPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ts_probe")))) (DoExpr (EMatch (EApp (EVar "scratchProbeManifest") (ERecordCreate "ScratchProbe" ((fa "spName" (ELit (LString "medaka_native_test"))) (fa "spTarget" (EVar "target")) (fa "spRuntimeDep" (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (fa "spTmpDir" (EVar "tmpDir")) (fa "spLinks" (EApp (EVar "probeLinksLibraries") (EVar "backend")))))) (arm (PCon "Err" (PCon "TargetPackages" (PVar "fault"))) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Err" (PCon "ScratchFailure" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not create the scratch manifest: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "manifest")) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "medaka.toml")))) (EVar "manifest")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not write the scratch manifest: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "entryPath")) (EApp (EApp (EVar "probeSource") (EVar "tsrc")) (EVar "section"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not write the probe source: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildAndRun") (EVar "backend")) (EApp (EApp (EVar "spliceAfter") (EFieldAccess (EVar "section") "secImports")) (EVar "tsrc"))) (EVar "target")) (EVar "entryPath")) (EVar "outPath")) (EVar "tmpDir")) (EVar "tests")) (EVar "nonce")))))))))))
(DTypeSig false "buildAndRun" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExResult")))))))))))))
(DFunDef false "buildAndRun" ((PVar "backend") (PVar "splice") (PVar "target") (PVar "entryPath") (PVar "outPath") (PVar "tmpDir") (PVar "tests") (PVar "nonce")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "entryPath")) (EVar "outPath"))) (DoLet false false (PVar "extraRoots") (EApp (EApp (EVar "targetEntryRoots") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib")))) (EVar "target"))) (DoLet false false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EVar "extraRoots")) (fa "boRealTarget" (EApp (EVar "Some") (EVar "target")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "backend")) (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "probeBuildFailure") (EVar "backend")) (EVar "paths")) (EVar "splice")) (EVar "target")) (EVar "rep")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EApp (EVar "runProbe") (EVar "backend")) (EVar "paths")) (EListLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not run the compiled probe: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "errOut"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testsRendered") (EVar "backend")) (EVar "nonce")) (ELit (LInt 0))) (EVar "tests")) (EVar "code")) (EVar "out")) (EApp (EApp (EApp (EApp (EVar "probeNamed") (EVar "entryPath")) (EVar "splice")) (EVar "target")) (EVar "errOut"))))))))))
(DTypeSig false "testsRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExResult")))))))))))
(DFunDef false "testsRendered" ((PVar "backend") (PVar "nonce") (PVar "first") (PVar "tests") (PVar "code") (PVar "out") (PVar "errOut")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (DoLet false false (PVar "chunks") (EApp (EApp (EVar "chunksOf") (EVar "prefix")) (EApp (EVar "splitNl") (EVar "out")))) (DoLet false false (PVar "errLines") (EApp (EVar "splitNl") (EVar "errOut"))) (DoLet false false (PVar "abort") (EApp (EVar "abortLine") (EApp (EApp (EVar "filter") (EApp (EVar "unmarked") (EVar "prefix"))) (EVar "errLines")))) (DoExpr (EIf (EApp (EApp (EVar "tagsInOrder") (EApp (EApp (EVar "expectedTags") (EVar "first")) (EVar "tests"))) (EVar "chunks")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "backend")) (EApp (EApp (EVar "Streams") (EVar "chunks")) (EApp (EApp (EVar "chunksOf") (EVar "prefix")) (EVar "errLines")))) (EApp (EApp (EVar "Abort") (EVar "abort")) (EApp (EApp (EApp (EVar "abortNote") (EVar "backend")) (EVar "code")) (EVar "abort")))) (EVar "first")) (EVar "tests"))) (EApp (EVar "Err") (EApp (EVar "forgedTranscript") (EVar "backend")))))))
(DData Private "Streams" () ((variant "Streams" (ConPos (TyApp (TyCon "List") (TyCon "Chunk")) (TyApp (TyCon "List") (TyCon "Chunk"))))) ())
(DTypeSig false "unmarked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "unmarked" ((PVar "prefix") (PVar "line")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "line"))))
(DTypeSig true "testResultsFromRun" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ExResult"))))))))))
(DFunDef false "testResultsFromRun" ((PVar "backend") (PVar "nonce") (PVar "first") (PVar "tests") (PVar "code") (PVar "out") (PVar "errOut")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testsRendered") (EVar "backend")) (EVar "nonce")) (EVar "first")) (EVar "tests")) (EVar "code")) (EVar "out")) (EVar "errOut")) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "Errored") (EVar "reason")))) (EVar "tests"))) (arm (PCon "Ok" (PVar "results")) () (EVar "results"))))
(DTypeSig false "expectationAlias" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "expectationAlias" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "NpTest_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig true "testProbePrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "testProbePrefixes" () (EListLit (ELit (LString "__ts_")) (ELit (LString "__tse_")) (ELit (LString "__tsv_")) (ELit (LString "NpTest_")) (ELit (LString "NpRuntime_")) (EVar "runtimeDependencyPrefix")))
(DTypeSig false "probeSource" (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyCon "String"))))
(DFunDef false "probeSource" ((PVar "tsrc") (PVar "section")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "withTarget") (EFieldAccess (EVar "section") "secImports")) (EVar "tsrc")) (EFieldAccess (EVar "section") "secDecls")) (EListLit (ELit (LString "main =")))) (EFieldAccess (EVar "section") "secEntry")) (EListLit (ELit (LString ""))))))
(DTypeSig true "testSection" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyCon "Section")))))
(DFunDef false "testSection" ((PVar "nonce") (PVar "first") (PVar "tests")) (ERecordCreate "Section" ((fa "secPrefix" (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (fa "secImports" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "import test as ")) (EApp (EVar "$core.display") (EApp (EVar "expectationAlias") (EVar "nonce")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ""))))) (fa "secDecls" (EApp (EApp (EApp (EVar "testBindings") (EVar "nonce")) (EVar "first")) (EVar "tests"))) (fa "secEntry" (EBinOp "++" (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EVar "first")) (EVar "tests")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "errorMark") (EVar "nonce")) (EVar "endTag")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "endTag")))) (ELit (LString "\"")))))))))
(DTypeSig false "errorMark" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "errorMark" ((PVar "nonce") (PVar "tag")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".ePutStrLn \"\\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "tag")))) (ELit (LString "\""))))
(DTypeSig false "bindingName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "bindingName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__ts_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "printerName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "printerName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__tse_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "valueName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "valueName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__tsv_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "testBindings" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "testBindings" (PWild PWild (PList)) (EListLit))
(DFunDef false "testBindings" ((PVar "nonce") (PVar "i") (PCons (PTuple PWild PWild (PVar "body")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "declToString") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (EApp (EApp (EVar "bindingName") (EVar "nonce")) (EVar "i"))) (EListLit (EVar "PWild"))) (EVar "body")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (ELit (LString ""))) (EApp (EApp (EVar "printerDecl") (EVar "nonce")) (EVar "i"))) (EApp (EApp (EApp (EVar "testBindings") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "printerDecl" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "printerDecl" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "printerName") (EVar "nonce")) (EVar "i")))) (ELit (LString " _ ="))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "valueName") (EVar "nonce")) (EVar "i")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "bindingName") (EVar "nonce")) (EVar "i")))) (ELit (LString " ()")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitAfter") (ELit (LString "\\n"))) (EVar "nonce")) (EVar "i")) (ELit (LString "tag"))) (EApp (EApp (EApp (EVar "accessor") (EVar "nonce")) (ELit (LString "expectationTag"))) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "nonce")) (EVar "i")) (ELit (LString "msg"))) (EApp (EApp (EApp (EVar "accessor") (EVar "nonce")) (ELit (LString "expectationMessage"))) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "nonce")) (EVar "i")) (ELit (LString "exp"))) (EApp (EApp (EApp (EVar "accessor") (EVar "nonce")) (ELit (LString "expectationExpected"))) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lastEmit") (EVar "nonce")) (EVar "i")) (ELit (LString "act"))) (EApp (EApp (EApp (EVar "accessor") (EVar "nonce")) (ELit (LString "expectationActual"))) (EVar "i")))) (EListLit (ELit (LString "")))))
(DTypeSig false "accessor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "accessor" ((PVar "nonce") (PVar "f") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "expectationAlias") (EVar "nonce")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "valueName") (EVar "nonce")) (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "emit" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emit" ((PVar "nonce") (PVar "i") (PVar "f") (PVar "expr")) (EApp (EApp (EApp (EApp (EApp (EVar "emitAfter") (ELit (LString ""))) (EVar "nonce")) (EVar "i")) (EVar "f")) (EVar "expr")))
(DTypeSig false "emitAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitAfter" ((PVar "lead") (PVar "nonce") (PVar "i") (PVar "f") (PVar "expr")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (EVar "f"))))) (ELit (LString "\""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "valuePrintExprWith") (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".putStrLn")))) (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".debugStringLit")))) (EVar "expr")))) (ELit (LString "")))))
(DTypeSig false "lastEmit" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "lastEmit" ((PVar "nonce") (PVar "i") (PVar "f") (PVar "expr")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (EVar "f"))))) (ELit (LString "\""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "valuePrintExprWith") (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".putStrLn")))) (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".debugStringLit")))) (EVar "expr")))) (ELit (LString "")))))
(DTypeSig false "mainLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "mainLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "errorMark") (EVar "nonce")) (EApp (EVar "startTag") (EVar "i"))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "startTag") (EVar "i"))))) (ELit (LString "\""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "printerName") (EVar "nonce")) (EVar "i")))) (ELit (LString " ()")))) (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "completeField" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "completeField" ((PVar "chunks") (PVar "i") (PVar "f")) (EMatch (EApp (EApp (EVar "lookupChunk") (EApp (EApp (EVar "fieldTag") (EVar "i")) (EVar "f"))) (EVar "chunks")) (arm (PCon "Some" (PCon "Chunk" PWild (PVar "ls") (PCon "True"))) () (EApp (EVar "decodeValue") (EVar "ls"))) (arm PWild () (EVar "None"))))
(DTypeSig false "startedTest" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "startedTest" ((PVar "chunks") (PVar "i")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupChunk") (EApp (EVar "startTag") (EVar "i"))) (EVar "chunks"))))
(DTypeSig false "forgedTranscript" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "forgedTranscript" ((PVar "backend")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: the probe printed a sentinel line this engine did not write, so the transcript no longer says which test each value belongs to. No verdict was read from it."))))
(DTypeSig false "abortNote" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "abortNote" ((PVar "backend") (PVar "code") (PVar "detail")) (EBlock (DoLet false false (PVar "suffix") (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString " — ")) (EVar "detail")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test run ended (probe exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString ""))))))
(DTypeSig false "startedNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "startedNote" ((PVar "note")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "; the abort happened while this test was running"))))
(DTypeSig false "notReachedNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notReachedNote" ((PCon "Some" (PVar "culprit")) PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "not run: the run ended in the earlier test `")) (EApp (EVar "$core.display") (EVar "culprit"))) (ELit (LString "`"))))
(DFunDef false "notReachedNote" ((PCon "None") (PVar "note")) (EBinOp "++" (EBinOp "++" (ELit (LString "not run: the run ended before this test (")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ")"))))
(DTypeSig false "renderAll" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Streams") (TyFun (TyCon "Abort") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "ExResult"))))))))
(DFunDef false "renderAll" ((PVar "backend") (PVar "streams") (PVar "abort") (PVar "first") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renderFrom") (EVar "backend")) (EVar "streams")) (EVar "abort")) (EApp (EApp (EApp (EVar "culpritOf") (EVar "streams")) (EVar "first")) (EVar "tests"))) (EVar "first")) (EVar "tests")))
(DTypeSig false "culpritOf" (TyFun (TyCon "Streams") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "culpritOf" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "culpritOf" ((PAs "streams" (PCon "Streams" (PVar "chunks") PWild)) (PVar "i") (PCons (PTuple (PVar "name") PWild PWild) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startedTest") (EVar "chunks")) (EVar "i")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "act"))))) (EApp (EVar "Some") (EVar "name")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "culpritOf") (EVar "streams")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "renderFrom" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Streams") (TyFun (TyCon "Abort") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "ExResult")))))))))
(DFunDef false "renderFrom" (PWild PWild PWild PWild PWild (PList)) (EListLit))
(DFunDef false "renderFrom" ((PVar "backend") (PVar "streams") (PVar "abort") (PVar "culprit") (PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "renderOne") (EVar "backend")) (EVar "streams")) (EVar "abort")) (EVar "culprit")) (EVar "i")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renderFrom") (EVar "backend")) (EVar "streams")) (EVar "abort")) (EVar "culprit")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DData Private "Abort" () ((variant "Abort" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "renderOne" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Streams") (TyFun (TyCon "Abort") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "ExResult")))))))
(DFunDef false "renderOne" ((PVar "backend") (PCon "Streams" (PVar "chunks") (PVar "errChunks")) (PCon "Abort" (PVar "abort") (PVar "note")) (PVar "culprit") (PVar "i")) (EBlock (DoLet false false (PVar "errLines") (EApp (EApp (EVar "printedIn") (EVar "errChunks")) (EVar "i"))) (DoLet false false (PVar "own") (EIf (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "act")))) (EApp (EApp (EVar "withoutLast") (EVar "abort")) (EVar "errLines")) (EVar "errLines"))) (DoExpr (EApp (EApp (EApp (EVar "withPrinted") (EApp (EVar "joinNl") (EApp (EApp (EVar "printedIn") (EVar "chunks")) (EVar "i")))) (EApp (EVar "joinNl") (EVar "own"))) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOf") (EVar "backend")) (EVar "chunks")) (EVar "note")) (EVar "culprit")) (EVar "i"))))))
(DTypeSig false "printedIn" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "printedIn" ((PVar "chunks") (PVar "i")) (EMatch (EApp (EApp (EVar "lookupChunk") (EApp (EVar "startTag") (EVar "i"))) (EVar "chunks")) (arm (PCon "Some" (PCon "Chunk" PWild (PVar "lines") PWild)) () (EVar "lines")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "withoutLast" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "withoutLast" ((PLit (LString "")) (PVar "lines")) (EVar "lines"))
(DFunDef false "withoutLast" ((PVar "line") (PVar "lines")) (EApp (EVar "reverse") (EApp (EApp (EVar "withoutFirst") (EVar "line")) (EApp (EVar "reverse") (EVar "lines")))))
(DTypeSig false "withoutFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "withoutFirst" (PWild (PList)) (EListLit))
(DFunDef false "withoutFirst" ((PVar "line") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "l")) (EVar "line")) (EVar "rest") (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EApp (EVar "withoutFirst") (EVar "line")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "verdictOf" (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "ExResult")))))))
(DFunDef false "verdictOf" ((PVar "backend") (PVar "chunks") (PVar "note") (PVar "culprit") (PVar "i")) (EMatch (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "act"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startedTest") (EVar "chunks")) (EVar "i")) (EApp (EVar "Errored") (EApp (EVar "startedNote") (EVar "note"))) (EApp (EVar "Errored") (EApp (EApp (EVar "notReachedNote") (EVar "culprit")) (EVar "note"))))) (arm (PCon "Some" (PVar "actual")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fromFields") (EVar "backend")) (EVar "note")) (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "tag")))) (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "msg")))) (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "exp")))) (EVar "actual")))))
(DTypeSig false "fromFields" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "ExResult"))))))))
(DFunDef false "fromFields" (PWild PWild (PCon "Some" (PLit (LString "Pass"))) PWild (PCon "Some" (PVar "expected")) (PVar "actual")) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual")))
(DFunDef false "fromFields" (PWild PWild (PCon "Some" (PLit (LString "Fail"))) (PCon "Some" (PVar "msg")) (PCon "Some" (PVar "expected")) (PVar "actual")) (EApp (EApp (EApp (EVar "Fail") (EVar "msg")) (EVar "expected")) (EVar "actual")))
(DFunDef false "fromFields" ((PVar "backend") (PVar "note") PWild PWild PWild PWild) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: the probe's output for this test was incomplete ("))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ")")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false) (mem "baseOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false) (mem "Pat" true) (mem "noDeclLoc" false) (mem "noBinderId" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "makeTempDir" false) (mem "ScratchManifestError" true) (mem "ScratchProbe" true) (mem "scratchProbeManifest" false) (mem "cleanupTempDir" false) (mem "probeBuildPaths" false) (mem "BuildOptions" true) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "ExResult" true) (mem "withPrinted" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "buildProbe" false) (mem "probeBuildFailure" false) (mem "probeLabel" false) (mem "probeLinksLibraries" false) (mem "probeNamed" false) (mem "runProbe" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Chunk" true) (mem "Section" true) (mem "Splice" false) (mem "chunksOf" false) (mem "decodeValue" false) (mem "endTag" false) (mem "freshProbeNonce" false) (mem "abortLine" false) (mem "lookupChunk" false) (mem "mintNonce" false) (mem "noncedPrefix" false) (mem "probeNameNonce" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeDependencyPrefix" false) (mem "runtimeShimModule" false) (mem "sentinelLine" false) (mem "spliceAfter" false) (mem "startTag" false) (mem "tagsInOrder" false) (mem "valuePrintExprWith" false) (mem "withTarget" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "declToString" false))))
(DTypeSig false "sentinelBase" (TyCon "String"))
(DFunDef false "sentinelBase" () (ELit (LString "@@__mdk_native_test__@@")))
(DTypeSig false "fieldTag" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fieldTag" ((PVar "i") (PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))
(DTypeSig false "expectedTags" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "expectedTags" (PWild (PList)) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "++" (EListLit (EApp (EVar "startTag") (EVar "i")) (EApp (EApp (EVar "fieldTag") (EVar "i")) (ELit (LString "tag"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (ELit (LString "msg"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (ELit (LString "exp"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (ELit (LString "act")))) (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "runNativeTests" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ExResult"))))))))
(DFunDef false "runNativeTests" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "tests")) (EMatch (EApp (EApp (EApp (EApp (EVar "nativeRendered") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "tests")) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "Errored") (EVar "reason")))) (EVar "tests"))) (arm (PCon "Ok" (PVar "results")) () (EVar "results"))))
(DTypeSig false "nativeRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExResult")))))))))
(DFunDef false "nativeRendered" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "tests")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not create a scratch directory: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "testProbePrefixes")) (EVar "tsrc"))) (DoLet false false (PVar "results") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runInTmp") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "tests")) (EVar "tmpDir")) (EVar "nonce"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "results"))))))
(DTypeSig false "scratchEntryName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scratchEntryName" ((PVar "target")) (EBinOp "++" (ELit (LString "ts_")) (EApp (EVar "baseOf") (EVar "target"))))
(DTypeSig false "runInTmp" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExResult")))))))))))
(DFunDef false "runInTmp" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "tests") (PVar "tmpDir") (PVar "nonce")) (EBlock (DoLet false false (PVar "entryPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EApp (EVar "scratchEntryName") (EVar "target")))) (DoLet false false (PVar "section") (EApp (EApp (EApp (EVar "testSection") (EVar "nonce")) (ELit (LInt 0))) (EVar "tests"))) (DoLet false false (PVar "outPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "ts_probe")))) (DoExpr (EMatch (EApp (EVar "scratchProbeManifest") (ERecordCreate "ScratchProbe" ((fa "spName" (ELit (LString "medaka_native_test"))) (fa "spTarget" (EVar "target")) (fa "spRuntimeDep" (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (fa "spTmpDir" (EVar "tmpDir")) (fa "spLinks" (EApp (EVar "probeLinksLibraries") (EVar "backend")))))) (arm (PCon "Err" (PCon "TargetPackages" (PVar "fault"))) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Err" (PCon "ScratchFailure" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not create the scratch manifest: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "manifest")) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "medaka.toml")))) (EVar "manifest")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not write the scratch manifest: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "entryPath")) (EApp (EApp (EVar "probeSource") (EVar "tsrc")) (EVar "section"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not write the probe source: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildAndRun") (EVar "backend")) (EApp (EApp (EVar "spliceAfter") (EFieldAccess (EVar "section") "secImports")) (EVar "tsrc"))) (EVar "target")) (EVar "entryPath")) (EVar "outPath")) (EVar "tmpDir")) (EVar "tests")) (EVar "nonce")))))))))))
(DTypeSig false "buildAndRun" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExResult")))))))))))))
(DFunDef false "buildAndRun" ((PVar "backend") (PVar "splice") (PVar "target") (PVar "entryPath") (PVar "outPath") (PVar "tmpDir") (PVar "tests") (PVar "nonce")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "entryPath")) (EVar "outPath"))) (DoLet false false (PVar "extraRoots") (EApp (EApp (EVar "targetEntryRoots") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib")))) (EVar "target"))) (DoLet false false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EVar "extraRoots")) (fa "boRealTarget" (EApp (EVar "Some") (EVar "target")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "backend")) (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "probeBuildFailure") (EVar "backend")) (EVar "paths")) (EVar "splice")) (EVar "target")) (EVar "rep")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EApp (EVar "runProbe") (EVar "backend")) (EVar "paths")) (EListLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: could not run the compiled probe: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "errOut"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testsRendered") (EVar "backend")) (EVar "nonce")) (ELit (LInt 0))) (EVar "tests")) (EVar "code")) (EVar "out")) (EApp (EApp (EApp (EApp (EVar "probeNamed") (EVar "entryPath")) (EVar "splice")) (EVar "target")) (EVar "errOut"))))))))))
(DTypeSig false "testsRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExResult")))))))))))
(DFunDef false "testsRendered" ((PVar "backend") (PVar "nonce") (PVar "first") (PVar "tests") (PVar "code") (PVar "out") (PVar "errOut")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (DoLet false false (PVar "chunks") (EApp (EApp (EVar "chunksOf") (EVar "prefix")) (EApp (EVar "splitNl") (EVar "out")))) (DoLet false false (PVar "errLines") (EApp (EVar "splitNl") (EVar "errOut"))) (DoLet false false (PVar "abort") (EApp (EVar "abortLine") (EApp (EApp (EMethodRef "filter") (EApp (EVar "unmarked") (EVar "prefix"))) (EVar "errLines")))) (DoExpr (EIf (EApp (EApp (EVar "tagsInOrder") (EApp (EApp (EVar "expectedTags") (EVar "first")) (EVar "tests"))) (EVar "chunks")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "backend")) (EApp (EApp (EVar "Streams") (EVar "chunks")) (EApp (EApp (EVar "chunksOf") (EVar "prefix")) (EVar "errLines")))) (EApp (EApp (EVar "Abort") (EVar "abort")) (EApp (EApp (EApp (EVar "abortNote") (EVar "backend")) (EVar "code")) (EVar "abort")))) (EVar "first")) (EVar "tests"))) (EApp (EVar "Err") (EApp (EVar "forgedTranscript") (EVar "backend")))))))
(DData Private "Streams" () ((variant "Streams" (ConPos (TyApp (TyCon "List") (TyCon "Chunk")) (TyApp (TyCon "List") (TyCon "Chunk"))))) ())
(DTypeSig false "unmarked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "unmarked" ((PVar "prefix") (PVar "line")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "line"))))
(DTypeSig true "testResultsFromRun" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ExResult"))))))))))
(DFunDef false "testResultsFromRun" ((PVar "backend") (PVar "nonce") (PVar "first") (PVar "tests") (PVar "code") (PVar "out") (PVar "errOut")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testsRendered") (EVar "backend")) (EVar "nonce")) (EVar "first")) (EVar "tests")) (EVar "code")) (EVar "out")) (EVar "errOut")) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "Errored") (EVar "reason")))) (EVar "tests"))) (arm (PCon "Ok" (PVar "results")) () (EVar "results"))))
(DTypeSig false "expectationAlias" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "expectationAlias" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "NpTest_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig true "testProbePrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "testProbePrefixes" () (EListLit (ELit (LString "__ts_")) (ELit (LString "__tse_")) (ELit (LString "__tsv_")) (ELit (LString "NpTest_")) (ELit (LString "NpRuntime_")) (EVar "runtimeDependencyPrefix")))
(DTypeSig false "probeSource" (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyCon "String"))))
(DFunDef false "probeSource" ((PVar "tsrc") (PVar "section")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "withTarget") (EFieldAccess (EVar "section") "secImports")) (EVar "tsrc")) (EFieldAccess (EVar "section") "secDecls")) (EListLit (ELit (LString "main =")))) (EFieldAccess (EVar "section") "secEntry")) (EListLit (ELit (LString ""))))))
(DTypeSig true "testSection" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyCon "Section")))))
(DFunDef false "testSection" ((PVar "nonce") (PVar "first") (PVar "tests")) (ERecordCreate "Section" ((fa "secPrefix" (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (fa "secImports" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "import test as ")) (EApp (EVar "$core.display") (EApp (EVar "expectationAlias") (EVar "nonce")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ""))))) (fa "secDecls" (EApp (EApp (EApp (EVar "testBindings") (EVar "nonce")) (EVar "first")) (EVar "tests"))) (fa "secEntry" (EBinOp "++" (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EVar "first")) (EVar "tests")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "errorMark") (EVar "nonce")) (EVar "endTag")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "endTag")))) (ELit (LString "\"")))))))))
(DTypeSig false "errorMark" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "errorMark" ((PVar "nonce") (PVar "tag")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".ePutStrLn \"\\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "tag")))) (ELit (LString "\""))))
(DTypeSig false "bindingName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "bindingName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__ts_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "printerName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "printerName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__tse_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "valueName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "valueName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__tsv_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "testBindings" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "testBindings" (PWild PWild (PList)) (EListLit))
(DFunDef false "testBindings" ((PVar "nonce") (PVar "i") (PCons (PTuple PWild PWild (PVar "body")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "declToString") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (EApp (EApp (EVar "bindingName") (EVar "nonce")) (EVar "i"))) (EListLit (EVar "PWild"))) (EVar "body")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (ELit (LString ""))) (EApp (EApp (EVar "printerDecl") (EVar "nonce")) (EVar "i"))) (EApp (EApp (EApp (EVar "testBindings") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "printerDecl" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "printerDecl" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "printerName") (EVar "nonce")) (EVar "i")))) (ELit (LString " _ ="))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "valueName") (EVar "nonce")) (EVar "i")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "bindingName") (EVar "nonce")) (EVar "i")))) (ELit (LString " ()")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitAfter") (ELit (LString "\\n"))) (EVar "nonce")) (EVar "i")) (ELit (LString "tag"))) (EApp (EApp (EApp (EVar "accessor") (EVar "nonce")) (ELit (LString "expectationTag"))) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "nonce")) (EVar "i")) (ELit (LString "msg"))) (EApp (EApp (EApp (EVar "accessor") (EVar "nonce")) (ELit (LString "expectationMessage"))) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "nonce")) (EVar "i")) (ELit (LString "exp"))) (EApp (EApp (EApp (EVar "accessor") (EVar "nonce")) (ELit (LString "expectationExpected"))) (EVar "i")))) (EApp (EApp (EApp (EApp (EVar "lastEmit") (EVar "nonce")) (EVar "i")) (ELit (LString "act"))) (EApp (EApp (EApp (EVar "accessor") (EVar "nonce")) (ELit (LString "expectationActual"))) (EVar "i")))) (EListLit (ELit (LString "")))))
(DTypeSig false "accessor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "accessor" ((PVar "nonce") (PVar "f") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "expectationAlias") (EVar "nonce")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "valueName") (EVar "nonce")) (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "emit" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emit" ((PVar "nonce") (PVar "i") (PVar "f") (PVar "expr")) (EApp (EApp (EApp (EApp (EApp (EVar "emitAfter") (ELit (LString ""))) (EVar "nonce")) (EVar "i")) (EVar "f")) (EVar "expr")))
(DTypeSig false "emitAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitAfter" ((PVar "lead") (PVar "nonce") (PVar "i") (PVar "f") (PVar "expr")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (EVar "f"))))) (ELit (LString "\""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "valuePrintExprWith") (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".putStrLn")))) (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".debugStringLit")))) (EVar "expr")))) (ELit (LString "")))))
(DTypeSig false "lastEmit" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "lastEmit" ((PVar "nonce") (PVar "i") (PVar "f") (PVar "expr")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EApp (EVar "fieldTag") (EVar "i")) (EVar "f"))))) (ELit (LString "\""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "valuePrintExprWith") (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".putStrLn")))) (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".debugStringLit")))) (EVar "expr")))) (ELit (LString "")))))
(DTypeSig false "mainLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "mainLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "errorMark") (EVar "nonce")) (EApp (EVar "startTag") (EVar "i"))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "startTag") (EVar "i"))))) (ELit (LString "\""))) (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "printerName") (EVar "nonce")) (EVar "i")))) (ELit (LString " ()")))) (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "completeField" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "completeField" ((PVar "chunks") (PVar "i") (PVar "f")) (EMatch (EApp (EApp (EVar "lookupChunk") (EApp (EApp (EVar "fieldTag") (EVar "i")) (EVar "f"))) (EVar "chunks")) (arm (PCon "Some" (PCon "Chunk" PWild (PVar "ls") (PCon "True"))) () (EApp (EVar "decodeValue") (EVar "ls"))) (arm PWild () (EVar "None"))))
(DTypeSig false "startedTest" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "startedTest" ((PVar "chunks") (PVar "i")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupChunk") (EApp (EVar "startTag") (EVar "i"))) (EVar "chunks"))))
(DTypeSig false "forgedTranscript" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "forgedTranscript" ((PVar "backend")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: the probe printed a sentinel line this engine did not write, so the transcript no longer says which test each value belongs to. No verdict was read from it."))))
(DTypeSig false "abortNote" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "abortNote" ((PVar "backend") (PVar "code") (PVar "detail")) (EBlock (DoLet false false (PVar "suffix") (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString " — ")) (EVar "detail")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test run ended (probe exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString ""))))))
(DTypeSig false "startedNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "startedNote" ((PVar "note")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "; the abort happened while this test was running"))))
(DTypeSig false "notReachedNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notReachedNote" ((PCon "Some" (PVar "culprit")) PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "not run: the run ended in the earlier test `")) (EApp (EVar "$core.display") (EVar "culprit"))) (ELit (LString "`"))))
(DFunDef false "notReachedNote" ((PCon "None") (PVar "note")) (EBinOp "++" (EBinOp "++" (ELit (LString "not run: the run ended before this test (")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ")"))))
(DTypeSig false "renderAll" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Streams") (TyFun (TyCon "Abort") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "ExResult"))))))))
(DFunDef false "renderAll" ((PVar "backend") (PVar "streams") (PVar "abort") (PVar "first") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renderFrom") (EVar "backend")) (EVar "streams")) (EVar "abort")) (EApp (EApp (EApp (EVar "culpritOf") (EVar "streams")) (EVar "first")) (EVar "tests"))) (EVar "first")) (EVar "tests")))
(DTypeSig false "culpritOf" (TyFun (TyCon "Streams") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "culpritOf" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "culpritOf" ((PAs "streams" (PCon "Streams" (PVar "chunks") PWild)) (PVar "i") (PCons (PTuple (PVar "name") PWild PWild) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startedTest") (EVar "chunks")) (EVar "i")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "act"))))) (EApp (EVar "Some") (EVar "name")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "culpritOf") (EVar "streams")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "renderFrom" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Streams") (TyFun (TyCon "Abort") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "ExResult")))))))))
(DFunDef false "renderFrom" (PWild PWild PWild PWild PWild (PList)) (EListLit))
(DFunDef false "renderFrom" ((PVar "backend") (PVar "streams") (PVar "abort") (PVar "culprit") (PVar "i") (PCons PWild (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "renderOne") (EVar "backend")) (EVar "streams")) (EVar "abort")) (EVar "culprit")) (EVar "i")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renderFrom") (EVar "backend")) (EVar "streams")) (EVar "abort")) (EVar "culprit")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DData Private "Abort" () ((variant "Abort" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "renderOne" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Streams") (TyFun (TyCon "Abort") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "ExResult")))))))
(DFunDef false "renderOne" ((PVar "backend") (PCon "Streams" (PVar "chunks") (PVar "errChunks")) (PCon "Abort" (PVar "abort") (PVar "note")) (PVar "culprit") (PVar "i")) (EBlock (DoLet false false (PVar "errLines") (EApp (EApp (EVar "printedIn") (EVar "errChunks")) (EVar "i"))) (DoLet false false (PVar "own") (EIf (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "act")))) (EApp (EApp (EVar "withoutLast") (EVar "abort")) (EVar "errLines")) (EVar "errLines"))) (DoExpr (EApp (EApp (EApp (EVar "withPrinted") (EApp (EVar "joinNl") (EApp (EApp (EVar "printedIn") (EVar "chunks")) (EVar "i")))) (EApp (EVar "joinNl") (EVar "own"))) (EApp (EApp (EApp (EApp (EApp (EVar "verdictOf") (EVar "backend")) (EVar "chunks")) (EVar "note")) (EVar "culprit")) (EVar "i"))))))
(DTypeSig false "printedIn" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "printedIn" ((PVar "chunks") (PVar "i")) (EMatch (EApp (EApp (EVar "lookupChunk") (EApp (EVar "startTag") (EVar "i"))) (EVar "chunks")) (arm (PCon "Some" (PCon "Chunk" PWild (PVar "lines") PWild)) () (EVar "lines")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "withoutLast" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "withoutLast" ((PLit (LString "")) (PVar "lines")) (EVar "lines"))
(DFunDef false "withoutLast" ((PVar "line") (PVar "lines")) (EApp (EVar "reverse") (EApp (EApp (EVar "withoutFirst") (EVar "line")) (EApp (EVar "reverse") (EVar "lines")))))
(DTypeSig false "withoutFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "withoutFirst" (PWild (PList)) (EListLit))
(DFunDef false "withoutFirst" ((PVar "line") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "l")) (EVar "line")) (EVar "rest") (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EApp (EVar "withoutFirst") (EVar "line")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "verdictOf" (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "ExResult")))))))
(DFunDef false "verdictOf" ((PVar "backend") (PVar "chunks") (PVar "note") (PVar "culprit") (PVar "i")) (EMatch (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "act"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startedTest") (EVar "chunks")) (EVar "i")) (EApp (EVar "Errored") (EApp (EVar "startedNote") (EVar "note"))) (EApp (EVar "Errored") (EApp (EApp (EVar "notReachedNote") (EVar "culprit")) (EVar "note"))))) (arm (PCon "Some" (PVar "actual")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fromFields") (EVar "backend")) (EVar "note")) (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "tag")))) (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "msg")))) (EApp (EApp (EApp (EVar "completeField") (EVar "chunks")) (EVar "i")) (ELit (LString "exp")))) (EVar "actual")))))
(DTypeSig false "fromFields" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "ExResult"))))))))
(DFunDef false "fromFields" (PWild PWild (PCon "Some" (PLit (LString "Pass"))) PWild (PCon "Some" (PVar "expected")) (PVar "actual")) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual")))
(DFunDef false "fromFields" (PWild PWild (PCon "Some" (PLit (LString "Fail"))) (PCon "Some" (PVar "msg")) (PCon "Some" (PVar "expected")) (PVar "actual")) (EApp (EApp (EApp (EVar "Fail") (EVar "msg")) (EVar "expected")) (EVar "actual")))
(DFunDef false "fromFields" ((PVar "backend") (PVar "note") PWild PWild PWild PWild) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " test runner: the probe's output for this test was incomplete ("))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ")")))))
