# META
source_lines=500
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/native_doctest.mdk — the NATIVE doctest execution engine
-- (Stage 2 of "make `medaka test` run natively", issue #81).
--
-- This native engine compiles the module under test — with its doctest bindings
-- appended — to a real native binary, runs it, and reports one rendered actual
-- per example. `test_cmd.mdk` selects it when native doctest execution is
-- requested.  It builds the probe for either backend (`tools/probe_backend.mdk`).
--
-- ── the contract ────────────────────────────────────────────────────────────
-- This is an ENGINE behind `doctest.mdk`'s `buildDetailsFrom` seam (Stage 1),
-- exactly like the interpreter arm in `test_cmd.mdk`.  Its whole obligation is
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
-- ⚠️ `synthSrc` (doctest.mdk) is the SINGLE generator of the `__dt_i__` lines,
-- shared with the interpreter arm.  Do not re-derive that text here.  If the two
-- engines generated different synth source they would be testing different
-- programs, and the whole differential is worthless.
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
  ppBuildReport,
  makeTempDir,
  ScratchManifestError(..),
  scratchProbeManifest,
  cleanupTempDir,
  probeBuildPaths,
  BuildOptions(..),
  probeBuildOptions,
}
import driver.loader.{entrySearchRoots}
import driver.package_graph.{entryDirOf}
import support.util.{joinNl, splitNl}
import tools.probe_backend.{
  ProbeBackend(..),
  buildProbe,
  probeBuiltHow,
  probeLabel,
  runProbe,
}
import tools.probe_transcript.{
  Chunk(..),
  Section(..),
  chunksOf,
  decodeValue,
  endTag,
  freshProbeNonce,
  firstNonEmptyLine,
  lookupChunk,
  mintNonce,
  noncedPrefix,
  probeNameNonce,
  renameUserMain,
  runtimeAlias,
  runtimeDependencyName,
  runtimeDependencyPrefix,
  sentinelLine,
  tagsInOrder,
  valuePrintExprWith,
}
import tools.doctest.{
  Example,
  RunResult,
  buildDetailsFrom,
  exampleExpected,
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

-- Every tag this engine's probe prints, in the order it prints them — one per
-- example whose synth result is `Ok` (mirroring `mainLines`), then the
-- terminator.
expectedTags : Int ->
  List Example ->
  List (Result String (List Decl)) ->
  List String
expectedTags _ [] _ = [endTag]
expectedTags _ (_ :: _) [] = [endTag]
expectedTags i (_ :: rest) ((Err _) :: srRest) =
  expectedTags (i + 1) rest srRest
expectedTags i (_ :: rest) ((Ok _) :: srRest) =
  intToString i :: expectedTags (i + 1) rest srRest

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

-- The prelude is the unique program declaring BOTH the `Ordering` data type and
-- the `Foldable` interface (same discriminator as `resolve.mdk`'s and
-- `test_cmd.mdk`'s private copies).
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
-- `userDecls` its desugared decls (only for the skip checks); `examples` and
-- `synthResults` come from `doctest.mdk` exactly as the interpreter arm gets
-- them, so both engines judge the same example list with the same indices.
--
-- The build environment (repo root, `medaka`, `CC`) is read here rather than
-- taken as parameters, mirroring `medaka build`'s own `runBuildPlainCmd`.
export
runNativeDoctests : ProbeBackend ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> RunResult
runNativeDoctests backend target tsrc userDecls examples synthResults =
  buildDetailsFrom
    (nativeRendered backend target tsrc userDecls examples synthResults)
    synthResults
    examples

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
-- ⚠️ TRUSTED-ROOT PROBLEM.  A copy of a stdlib module living outside `stdlib/`
-- loses trusted-root status, so its internal-only externs (`arrayGetUnsafe`, …)
-- become hard errors — 7 of them in `stdlib/string.mdk`, measured.
--
-- The fix is a `medaka.toml` written beside the copy.  That is not a trick: it
-- is `loader.mdk`'s OWN documented trust rule (`projectTrustedMods`) — when the
-- entry belongs to a REAL PROJECT (a manifest is found walking up), every module
-- owned by the entry's own search roots is trusted.  The scratch dir genuinely
-- IS a one-module project, so it earns trust by the rule rather than by evading
-- the check.
--
-- Two things were verified on the binary rather than assumed:
--   * `medaka build <copy>` WITHOUT the manifest fails with those 7 errors, and
--     WITH it succeeds — so the manifest is what carries the trust;
--   * the emit path this module actually uses (`runBuildNativeRoots` → the
--     emitter binary) applies no internal-extern guard at all today,
--     so the copy would build either way.  The manifest is therefore belt AND
--     braces: it makes the trust hold by rule, so this engine keeps working if
--     the guard is ever extended to the emit path.
--
-- The alternative — teaching the seam an `--allow-internal`-style bypass — was
-- rejected: it would grant EVERY native doctest run unguarded access to the
-- unsafe array kernels, which is strictly more permission than the module under
-- test has at its real path.
--
-- The manifest also carries the TARGET project's own `[dependencies]`, without
-- which the probe cannot resolve a cross-project import the interpreter arm
-- resolves fine — see `scratchProbeManifest`.  That is content, not trust:
-- the trust argument above is unchanged by it.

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
  let entryPath = joinPath tmpDir (scratchEntryName target)
  let outPath = joinPath tmpDir "dt_probe"
  match (scratchProbeManifest
    "medaka_native_doctest"
    target
    (runtimeDependencyName nonce))
    Err (TargetPackages fault) => Err fault
    Err (ScratchFailure e) =>
      Err
        "\{probeLabel backend} doctest runner: could not create the scratch manifest: \{e}"
    Ok manifest => match writeFile (joinPath tmpDir "medaka.toml") manifest
      Err e =>
        Err
          "\{probeLabel backend} doctest runner: could not write the scratch manifest: \{hostText e}"
      Ok _ =>
        match writeFile entryPath (probeSource nonce tsrc examples synthResults)
          Err e =>
            Err
              "\{probeLabel backend} doctest runner: could not write the probe source: \{hostText e}"
          Ok _ =>
            buildAndRun
              backend
              target
              entryPath
              outPath
              tmpDir
              examples
              synthResults
              nonce

buildAndRun : ProbeBackend ->
  String ->
  String ->
  String ->
  String ->
  List Example ->
  List (Result String (List Decl)) ->
  String ->
  <IO> Result String (List (Result String String))
buildAndRun backend target entryPath outPath tmpDir examples synthResults nonce =
  let paths = probeBuildPaths entryPath outPath
  -- The scratch entry's OWN search roots resolve nothing useful (it sits in a
  -- `mktemp -d`), so the target's real roots are passed as extraRoots — the
  -- exact case Stage 0 added that parameter for.  The compiler and stdlib roots are
  -- appended by `runBuildNativeRoots` itself.
  let extraRoots =
    entrySearchRoots (entryDirOf (joinPath paths.bpRoot "stdlib") target)
  -- boStrictEmit = True: same reason as the `test` probe's, same seam (#2679) —
  -- see runBuildNativeRoots.
  let options = { probeBuildOptions |
    boExtraRoots = extraRoots,
    boRealTarget = Some target,
  }
  match buildProbe backend paths tmpDir options
    Err rep =>
      Err
        "\{probeLabel backend} doctest runner: could not build \{target} \{probeBuiltHow backend}\n\{ppBuildReport rep}"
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
        doctestRendered backend nonce examples synthResults code out errOut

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
    Ok
      (renderAll chunks (abortNote backend code errOut) 0 examples synthResults)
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
probeSource : String ->
  String ->
  List Example ->
  List (Result String (List Decl)) ->
  String
probeSource nonce tsrc examples synthResults =
  let section = doctestSection nonce examples synthResults
  joinNl
    (section.secImports
      ++ ["", renameUserMain tsrc, ""]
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
  secImports =
    ["import \{runtimeDependencyName nonce}.runtime as \{runtimeAlias nonce}"],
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
doctestProbePrefixes = ["__ndt_", "NpRuntime_", runtimeDependencyPrefix]

probeBindingName : String -> Int -> String
probeBindingName nonce i = "__ndt_\{probeNameNonce nonce}_\{intToString i}__"

-- One synth binding per example whose synth result is `Ok`.  An example whose
-- synth result is `Err` (it failed to parse, or resolve rejected it) contributes
-- no binding (mirroring `buildSynthDecls`) — its outcome is reported from
-- `synthResults` by `buildDetailsFrom` and never consults the rendered value.
synthLines : String ->
  Int ->
  List Example ->
  List (Result String (List Decl)) ->
  List String
synthLines _ _ [] _ = []
synthLines _ _ (_ :: _) [] = []
synthLines nonce i (ex :: rest) ((Ok _) :: srRest) =
  synthSrcNamed (probeBindingName nonce i) ex
    :: synthLines nonce (i + 1) rest srRest
synthLines nonce i (_ :: rest) ((Err _) :: srRest) =
  synthLines nonce (i + 1) rest srRest

-- Per example: the sentinel, then the value.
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
  [
      "  let _ = \{runtimeAlias nonce}.putStrLn \"\{sentinelLine (noncedPrefix sentinelBase nonce) (intToString i)}\"",
      valueLine nonce i ex,
    ]
    ++ mainLines nonce (i + 1) rest srRest

valueLine : String -> Int -> Example -> String
valueLine nonce i ex =
  let call = "\{probeBindingName nonce i} ()"
  match exampleExpected ex
    Some _ =>
      "  let _ = \{valuePrintExprWith (runtimeAlias nonce ++ ".putStrLn") (runtimeAlias nonce ++ ".debugStringLit") call}"
    None => "  let _ = \{call}"

-- ── reading the probe's stdout back ─────────────────────────────────────────

-- ⚠️ THE ABORT RULE.  An example whose chunk is missing, or present but not
-- closed by a following sentinel, is `Errored` NAMING the abort.  It is never
-- dropped and never treated as a pass: a mid-run panic leaving later examples
-- unjudged is exactly the "didn't run looks like passed" failure this engine
-- exists to prevent.  A value that WAS fully printed before the abort is still
-- judged normally — the run is truncated, not invalidated.
abortNote : ProbeBackend -> Int -> String -> String
abortNote backend code errOut =
  let detail = firstNonEmptyLine (splitNl errOut)
  let suffix = if detail == "" then "" else " — " ++ detail
  "\{probeLabel backend} doctest run ended (probe exit \{intToString code}) before this example was reported\{suffix}"

renderAll : List Chunk ->
  String ->
  Int ->
  List Example ->
  List (Result String (List Decl)) ->
  List (Result String String)
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
renderAll _ _ _ [] _ = []
renderAll _ _ _ (_ :: _) [] = []
renderAll chunks note i (_ :: rest) (sr :: srRest) =
  renderOne chunks note i sr :: renderAll chunks note (i + 1) rest srRest

-- The `Err _` synth arm's payload is never read: `buildDetailsFrom`'s
-- `oneResultOk` reports that example's own synth error (a parse or name error)
-- and ignores the rendered entry.  It exists to keep the list positionally
-- aligned with `examples`.
renderOne : List Chunk ->
  String ->
  Int ->
  Result String (List Decl) ->
  Result String String
renderOne _ _ _ (Err _) = Err "example did not parse"
renderOne chunks note i (Ok _) = match lookupChunk (intToString i) chunks
  Some (Chunk _ ls True) => match decodeValue ls
    Some v => Ok v
    None => Err note
  Some (Chunk _ _ False) => Err note
  None => Err note
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false) (mem "baseOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "ppBuildReport" false) (mem "makeTempDir" false) (mem "ScratchManifestError" true) (mem "scratchProbeManifest" false) (mem "cleanupTempDir" false) (mem "probeBuildPaths" false) (mem "BuildOptions" true) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "entrySearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "buildProbe" false) (mem "probeBuiltHow" false) (mem "probeLabel" false) (mem "runProbe" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Chunk" true) (mem "Section" true) (mem "chunksOf" false) (mem "decodeValue" false) (mem "endTag" false) (mem "freshProbeNonce" false) (mem "firstNonEmptyLine" false) (mem "lookupChunk" false) (mem "mintNonce" false) (mem "noncedPrefix" false) (mem "probeNameNonce" false) (mem "renameUserMain" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeDependencyPrefix" false) (mem "sentinelLine" false) (mem "tagsInOrder" false) (mem "valuePrintExprWith" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "RunResult" false) (mem "buildDetailsFrom" false) (mem "exampleExpected" false) (mem "synthSrcNamed" false))))
(DTypeSig false "sentinelBase" (TyCon "String"))
(DFunDef false "sentinelBase" () (ELit (LString "@@__mdk_native_doctest__@@")))
(DTypeSig false "expectedTags" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "expectedTags" (PWild (PList) PWild) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" (PWild (PCons PWild PWild) (PList)) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "::" (EApp (EVar "intToString") (EVar "i")) (EApp (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DTypeSig false "forgedTranscript" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "forgedTranscript" ((PVar "backend")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: the probe printed a sentinel line this engine did not write, so the transcript no longer says which example each value belongs to. No example was judged from it."))))
(DTypeSig false "nativeSkipReason" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nativeSkipReason" ((PVar "backend") (PVar "target") (PVar "userDecls")) (EIf (EApp (EVar "dtProgramIsCore") (EVar "userDecls")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: SKIPPED "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " — it is the prelude itself, and `medaka build` cannot build stdlib/core.mdk as a program (issue #1334). No example was executed "))) (EApp (EVar "$core.display") (EApp (EVar "skippedHow") (EVar "backend")))) (ELit (LString ".")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skippedHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "skippedHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "skippedHow" ((PCon "WasmProbe")) (ELit (LString "on wasm")))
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
(DTypeSig true "runNativeDoctests" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "RunResult")))))))))
(DFunDef false "runNativeDoctests" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EVar "buildDetailsFrom") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRendered") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (EVar "synthResults")) (EVar "examples")))
(DTypeSig false "nativeRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))
(DFunDef false "nativeRendered" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EMatch (EApp (EApp (EApp (EVar "nativeSkipReason") (EVar "backend")) (EVar "target")) (EVar "userDecls")) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "Err") (EVar "reason"))) (arm (PCon "None") () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not create a scratch directory: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "doctestProbePrefixes")) (EVar "tsrc"))) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runInTmp") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "examples")) (EVar "synthResults")) (EVar "tmpDir")) (EVar "nonce"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "rendered"))))))))
(DTypeSig false "scratchEntryName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scratchEntryName" ((PVar "target")) (EBinOp "++" (ELit (LString "dt_")) (EApp (EVar "baseOf") (EVar "target"))))
(DTypeSig false "runInTmp" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))))))
(DFunDef false "runInTmp" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "examples") (PVar "synthResults") (PVar "tmpDir") (PVar "nonce")) (EBlock (DoLet false false (PVar "entryPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EApp (EVar "scratchEntryName") (EVar "target")))) (DoLet false false (PVar "outPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "dt_probe")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "scratchProbeManifest") (ELit (LString "medaka_native_doctest"))) (EVar "target")) (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (arm (PCon "Err" (PCon "TargetPackages" (PVar "fault"))) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Err" (PCon "ScratchFailure" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not create the scratch manifest: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "manifest")) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "medaka.toml")))) (EVar "manifest")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not write the scratch manifest: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "entryPath")) (EApp (EApp (EApp (EApp (EVar "probeSource") (EVar "nonce")) (EVar "tsrc")) (EVar "examples")) (EVar "synthResults"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not write the probe source: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildAndRun") (EVar "backend")) (EVar "target")) (EVar "entryPath")) (EVar "outPath")) (EVar "tmpDir")) (EVar "examples")) (EVar "synthResults")) (EVar "nonce")))))))))))
(DTypeSig false "buildAndRun" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))))
(DFunDef false "buildAndRun" ((PVar "backend") (PVar "target") (PVar "entryPath") (PVar "outPath") (PVar "tmpDir") (PVar "examples") (PVar "synthResults") (PVar "nonce")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "entryPath")) (EVar "outPath"))) (DoLet false false (PVar "extraRoots") (EApp (EVar "entrySearchRoots") (EApp (EApp (EVar "entryDirOf") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib")))) (EVar "target")))) (DoLet false false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EVar "extraRoots")) (fa "boRealTarget" (EApp (EVar "Some") (EVar "target")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "backend")) (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not build "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "probeBuiltHow") (EVar "backend")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "ppBuildReport") (EVar "rep")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EApp (EVar "runProbe") (EVar "backend")) (EVar "paths")) (EListLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not run the compiled probe: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "errOut"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestRendered") (EVar "backend")) (EVar "nonce")) (EVar "examples")) (EVar "synthResults")) (EVar "code")) (EVar "out")) (EVar "errOut")))))))))
(DTypeSig true "doctestRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))
(DFunDef false "doctestRendered" ((PVar "backend") (PVar "nonce") (PVar "examples") (PVar "synthResults") (PVar "code") (PVar "out") (PVar "errOut")) (EBlock (DoLet false false (PVar "chunks") (EApp (EApp (EVar "chunksOf") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EApp (EApp (EVar "tagsInOrder") (EApp (EApp (EApp (EVar "expectedTags") (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (EVar "chunks")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "chunks")) (EApp (EApp (EApp (EVar "abortNote") (EVar "backend")) (EVar "code")) (EVar "errOut"))) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (EApp (EVar "Err") (EApp (EVar "forgedTranscript") (EVar "backend")))))))
(DTypeSig false "probeSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String"))))))
(DFunDef false "probeSource" ((PVar "nonce") (PVar "tsrc") (PVar "examples") (PVar "synthResults")) (EBlock (DoLet false false (PVar "section") (EApp (EApp (EApp (EVar "doctestSection") (EVar "nonce")) (EVar "examples")) (EVar "synthResults"))) (DoExpr (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "section") "secImports") (EListLit (ELit (LString "")) (EApp (EVar "renameUserMain") (EVar "tsrc")) (ELit (LString "")))) (EFieldAccess (EVar "section") "secDecls")) (EListLit (ELit (LString "")) (ELit (LString "main =")))) (EFieldAccess (EVar "section") "secEntry")) (EListLit (ELit (LString ""))))))))
(DTypeSig true "doctestSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Section")))))
(DFunDef false "doctestSection" ((PVar "nonce") (PVar "examples") (PVar "synthResults")) (ERecordCreate "Section" ((fa "secPrefix" (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (fa "secImports" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeDependencyName") (EVar "nonce")))) (ELit (LString ".runtime as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ""))))) (fa "secDecls" (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (fa "secEntry" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "endTag")))) (ELit (LString "\"")))))))))
(DTypeSig true "doctestProbePrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "doctestProbePrefixes" () (EListLit (ELit (LString "__ndt_")) (ELit (LString "NpRuntime_")) (EVar "runtimeDependencyPrefix")))
(DTypeSig false "probeBindingName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "probeBindingName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__ndt_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "synthLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "synthLines" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "synthLines" (PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "synthLines" ((PVar "nonce") (PVar "i") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "::" (EApp (EApp (EVar "synthSrcNamed") (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i"))) (EVar "ex")) (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DFunDef false "synthLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DTypeSig false "mainLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "mainLines" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "mainLines" (PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "intToString") (EVar "i"))))) (ELit (LString "\""))) (EApp (EApp (EApp (EVar "valueLine") (EVar "nonce")) (EVar "i")) (EVar "ex"))) (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DTypeSig false "valueLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyCon "String")))))
(DFunDef false "valueLine" ((PVar "nonce") (PVar "i") (PVar "ex")) (EBlock (DoLet false false (PVar "call") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i")))) (ELit (LString " ()")))) (DoExpr (EMatch (EApp (EVar "exampleExpected") (EVar "ex")) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "valuePrintExprWith") (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".putStrLn")))) (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".debugStringLit")))) (EVar "call")))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))))))
(DTypeSig false "abortNote" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "abortNote" ((PVar "backend") (PVar "code") (PVar "errOut")) (EBlock (DoLet false false (PVar "detail") (EApp (EVar "firstNonEmptyLine") (EApp (EVar "splitNl") (EVar "errOut")))) (DoLet false false (PVar "suffix") (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString " — ")) (EVar "detail")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest run ended (probe exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ") before this example was reported"))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString ""))))))
(DTypeSig false "renderAll" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderAll" (PWild PWild PWild (PList) PWild) (EListLit))
(DFunDef false "renderAll" (PWild PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "renderAll" ((PVar "chunks") (PVar "note") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PVar "sr") (PVar "srRest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "renderOne") (EVar "chunks")) (EVar "note")) (EVar "i")) (EVar "sr")) (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "chunks")) (EVar "note")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DTypeSig false "renderOne" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "renderOne" (PWild PWild PWild (PCon "Err" PWild)) (EApp (EVar "Err") (ELit (LString "example did not parse"))))
(DFunDef false "renderOne" ((PVar "chunks") (PVar "note") (PVar "i") (PCon "Ok" PWild)) (EMatch (EApp (EApp (EVar "lookupChunk") (EApp (EVar "intToString") (EVar "i"))) (EVar "chunks")) (arm (PCon "Some" (PCon "Chunk" PWild (PVar "ls") (PCon "True"))) () (EMatch (EApp (EVar "decodeValue") (EVar "ls")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EVar "v"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "note"))))) (arm (PCon "Some" (PCon "Chunk" PWild PWild (PCon "False"))) () (EApp (EVar "Err") (EVar "note"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "note")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "joinPath" false) (mem "baseOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "ppBuildReport" false) (mem "makeTempDir" false) (mem "ScratchManifestError" true) (mem "scratchProbeManifest" false) (mem "cleanupTempDir" false) (mem "probeBuildPaths" false) (mem "BuildOptions" true) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "entrySearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "buildProbe" false) (mem "probeBuiltHow" false) (mem "probeLabel" false) (mem "runProbe" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Chunk" true) (mem "Section" true) (mem "chunksOf" false) (mem "decodeValue" false) (mem "endTag" false) (mem "freshProbeNonce" false) (mem "firstNonEmptyLine" false) (mem "lookupChunk" false) (mem "mintNonce" false) (mem "noncedPrefix" false) (mem "probeNameNonce" false) (mem "renameUserMain" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeDependencyPrefix" false) (mem "sentinelLine" false) (mem "tagsInOrder" false) (mem "valuePrintExprWith" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "RunResult" false) (mem "buildDetailsFrom" false) (mem "exampleExpected" false) (mem "synthSrcNamed" false))))
(DTypeSig false "sentinelBase" (TyCon "String"))
(DFunDef false "sentinelBase" () (ELit (LString "@@__mdk_native_doctest__@@")))
(DTypeSig false "expectedTags" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "expectedTags" (PWild (PList) PWild) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" (PWild (PCons PWild PWild) (PList)) (EListLit (EVar "endTag")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DFunDef false "expectedTags" ((PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "::" (EApp (EVar "intToString") (EVar "i")) (EApp (EApp (EApp (EVar "expectedTags") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DTypeSig false "forgedTranscript" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "forgedTranscript" ((PVar "backend")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: the probe printed a sentinel line this engine did not write, so the transcript no longer says which example each value belongs to. No example was judged from it."))))
(DTypeSig false "nativeSkipReason" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nativeSkipReason" ((PVar "backend") (PVar "target") (PVar "userDecls")) (EIf (EApp (EVar "dtProgramIsCore") (EVar "userDecls")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: SKIPPED "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " — it is the prelude itself, and `medaka build` cannot build stdlib/core.mdk as a program (issue #1334). No example was executed "))) (EApp (EVar "$core.display") (EApp (EVar "skippedHow") (EVar "backend")))) (ELit (LString ".")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skippedHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "skippedHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "skippedHow" ((PCon "WasmProbe")) (ELit (LString "on wasm")))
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
(DTypeSig true "runNativeDoctests" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "RunResult")))))))))
(DFunDef false "runNativeDoctests" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EVar "buildDetailsFrom") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRendered") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (EVar "synthResults")) (EVar "examples")))
(DTypeSig false "nativeRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))
(DFunDef false "nativeRendered" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EMatch (EApp (EApp (EApp (EVar "nativeSkipReason") (EVar "backend")) (EVar "target")) (EVar "userDecls")) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "Err") (EVar "reason"))) (arm (PCon "None") () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not create a scratch directory: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "doctestProbePrefixes")) (EVar "tsrc"))) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runInTmp") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "examples")) (EVar "synthResults")) (EVar "tmpDir")) (EVar "nonce"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "rendered"))))))))
(DTypeSig false "scratchEntryName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "scratchEntryName" ((PVar "target")) (EBinOp "++" (ELit (LString "dt_")) (EApp (EVar "baseOf") (EVar "target"))))
(DTypeSig false "runInTmp" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))))))
(DFunDef false "runInTmp" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "examples") (PVar "synthResults") (PVar "tmpDir") (PVar "nonce")) (EBlock (DoLet false false (PVar "entryPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EApp (EVar "scratchEntryName") (EVar "target")))) (DoLet false false (PVar "outPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "dt_probe")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "scratchProbeManifest") (ELit (LString "medaka_native_doctest"))) (EVar "target")) (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (arm (PCon "Err" (PCon "TargetPackages" (PVar "fault"))) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Err" (PCon "ScratchFailure" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not create the scratch manifest: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "manifest")) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "medaka.toml")))) (EVar "manifest")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not write the scratch manifest: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "entryPath")) (EApp (EApp (EApp (EApp (EVar "probeSource") (EVar "nonce")) (EVar "tsrc")) (EVar "examples")) (EVar "synthResults"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not write the probe source: "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildAndRun") (EVar "backend")) (EVar "target")) (EVar "entryPath")) (EVar "outPath")) (EVar "tmpDir")) (EVar "examples")) (EVar "synthResults")) (EVar "nonce")))))))))))
(DTypeSig false "buildAndRun" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))))
(DFunDef false "buildAndRun" ((PVar "backend") (PVar "target") (PVar "entryPath") (PVar "outPath") (PVar "tmpDir") (PVar "examples") (PVar "synthResults") (PVar "nonce")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "entryPath")) (EVar "outPath"))) (DoLet false false (PVar "extraRoots") (EApp (EVar "entrySearchRoots") (EApp (EApp (EVar "entryDirOf") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib")))) (EVar "target")))) (DoLet false false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EVar "extraRoots")) (fa "boRealTarget" (EApp (EVar "Some") (EVar "target")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "backend")) (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not build "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "probeBuiltHow") (EVar "backend")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "ppBuildReport") (EVar "rep")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EApp (EVar "runProbe") (EVar "backend")) (EVar "paths")) (EListLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest runner: could not run the compiled probe: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "errOut"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestRendered") (EVar "backend")) (EVar "nonce")) (EVar "examples")) (EVar "synthResults")) (EVar "code")) (EVar "out")) (EVar "errOut")))))))))
(DTypeSig true "doctestRendered" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))))
(DFunDef false "doctestRendered" ((PVar "backend") (PVar "nonce") (PVar "examples") (PVar "synthResults") (PVar "code") (PVar "out") (PVar "errOut")) (EBlock (DoLet false false (PVar "chunks") (EApp (EApp (EVar "chunksOf") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EApp (EApp (EVar "tagsInOrder") (EApp (EApp (EApp (EVar "expectedTags") (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (EVar "chunks")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "chunks")) (EApp (EApp (EApp (EVar "abortNote") (EVar "backend")) (EVar "code")) (EVar "errOut"))) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (EApp (EVar "Err") (EApp (EVar "forgedTranscript") (EVar "backend")))))))
(DTypeSig false "probeSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String"))))))
(DFunDef false "probeSource" ((PVar "nonce") (PVar "tsrc") (PVar "examples") (PVar "synthResults")) (EBlock (DoLet false false (PVar "section") (EApp (EApp (EApp (EVar "doctestSection") (EVar "nonce")) (EVar "examples")) (EVar "synthResults"))) (DoExpr (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "section") "secImports") (EListLit (ELit (LString "")) (EApp (EVar "renameUserMain") (EVar "tsrc")) (ELit (LString "")))) (EFieldAccess (EVar "section") "secDecls")) (EListLit (ELit (LString "")) (ELit (LString "main =")))) (EFieldAccess (EVar "section") "secEntry")) (EListLit (ELit (LString ""))))))))
(DTypeSig true "doctestSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Section")))))
(DFunDef false "doctestSection" ((PVar "nonce") (PVar "examples") (PVar "synthResults")) (ERecordCreate "Section" ((fa "secPrefix" (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (fa "secImports" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeDependencyName") (EVar "nonce")))) (ELit (LString ".runtime as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ""))))) (fa "secDecls" (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults"))) (fa "secEntry" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "examples")) (EVar "synthResults")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EVar "endTag")))) (ELit (LString "\"")))))))))
(DTypeSig true "doctestProbePrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "doctestProbePrefixes" () (EListLit (ELit (LString "__ndt_")) (ELit (LString "NpRuntime_")) (EVar "runtimeDependencyPrefix")))
(DTypeSig false "probeBindingName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "probeBindingName" ((PVar "nonce") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__ndt_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "__"))))
(DTypeSig false "synthLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "synthLines" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "synthLines" (PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "synthLines" ((PVar "nonce") (PVar "i") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "::" (EApp (EApp (EVar "synthSrcNamed") (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i"))) (EVar "ex")) (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DFunDef false "synthLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "synthLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DTypeSig false "mainLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "mainLines" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "mainLines" (PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PCon "Err" PWild) (PVar "srRest"))) (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest")))
(DFunDef false "mainLines" ((PVar "nonce") (PVar "i") (PCons (PVar "ex") (PVar "rest")) (PCons (PCon "Ok" PWild) (PVar "srRest"))) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".putStrLn \""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "sentinelLine") (EApp (EApp (EVar "noncedPrefix") (EVar "sentinelBase")) (EVar "nonce"))) (EApp (EVar "intToString") (EVar "i"))))) (ELit (LString "\""))) (EApp (EApp (EApp (EVar "valueLine") (EVar "nonce")) (EVar "i")) (EVar "ex"))) (EApp (EApp (EApp (EApp (EVar "mainLines") (EVar "nonce")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DTypeSig false "valueLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyCon "String")))))
(DFunDef false "valueLine" ((PVar "nonce") (PVar "i") (PVar "ex")) (EBlock (DoLet false false (PVar "call") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "probeBindingName") (EVar "nonce")) (EVar "i")))) (ELit (LString " ()")))) (DoExpr (EMatch (EApp (EVar "exampleExpected") (EVar "ex")) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "valuePrintExprWith") (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".putStrLn")))) (EBinOp "++" (EApp (EVar "runtimeAlias") (EVar "nonce")) (ELit (LString ".debugStringLit")))) (EVar "call")))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "  let _ = ")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))))))
(DTypeSig false "abortNote" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "abortNote" ((PVar "backend") (PVar "code") (PVar "errOut")) (EBlock (DoLet false false (PVar "detail") (EApp (EVar "firstNonEmptyLine") (EApp (EVar "splitNl") (EVar "errOut")))) (DoLet false false (PVar "suffix") (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString " — ")) (EVar "detail")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "probeLabel") (EVar "backend")))) (ELit (LString " doctest run ended (probe exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ") before this example was reported"))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString ""))))))
(DTypeSig false "renderAll" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderAll" (PWild PWild PWild (PList) PWild) (EListLit))
(DFunDef false "renderAll" (PWild PWild PWild (PCons PWild PWild) (PList)) (EListLit))
(DFunDef false "renderAll" ((PVar "chunks") (PVar "note") (PVar "i") (PCons PWild (PVar "rest")) (PCons (PVar "sr") (PVar "srRest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "renderOne") (EVar "chunks")) (EVar "note")) (EVar "i")) (EVar "sr")) (EApp (EApp (EApp (EApp (EApp (EVar "renderAll") (EVar "chunks")) (EVar "note")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "srRest"))))
(DTypeSig false "renderOne" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "renderOne" (PWild PWild PWild (PCon "Err" PWild)) (EApp (EVar "Err") (ELit (LString "example did not parse"))))
(DFunDef false "renderOne" ((PVar "chunks") (PVar "note") (PVar "i") (PCon "Ok" PWild)) (EMatch (EApp (EApp (EVar "lookupChunk") (EApp (EVar "intToString") (EVar "i"))) (EVar "chunks")) (arm (PCon "Some" (PCon "Chunk" PWild (PVar "ls") (PCon "True"))) () (EMatch (EApp (EVar "decodeValue") (EVar "ls")) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EVar "v"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "note"))))) (arm (PCon "Some" (PCon "Chunk" PWild PWild (PCon "False"))) () (EApp (EVar "Err") (EVar "note"))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "note")))))
