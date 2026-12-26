# META
source_lines=4307
stages=DESUGAR,MARK
# SOURCE
import tools.run_cmd.{
  runRunCmd, runHelpText, runVmProbeCmd, readPolicyFile, remarkJudged
}
import tools.emitter_cmd.{runEmitter}
import driver.version.{medakaVersion}
import driver.cli_diagnostics.{
  reportTrees, reportDecls, takeShippedPrelude, flushStaleNoticeProse, dieMsg,
  orExit, emitWarningLines, locatedProjectDiags
}
import tools.run_args.{runFlagGiven}
import support.diag_codes.{DiagCode(..)}
import fs.{errCode, isDir}
import types.capability_manifest.{
  EntryKey(..), ManifestSelector(..), InvocationProtocol(..)
}
-- compiler/driver/medaka_cli.mdk — the `medaka` CLI dispatcher, the entry
-- `make medaka` compiles to `./medaka`.
--
--   ./medaka check <file.mdk>     type-check (parse→…→typecheck), via check.runCheck
--   ./medaka fmt [--stdout|--check|--write] <file.mdk>   format (default: --check, read-only; --write rewrites)
--   ./medaka new <name>           scaffold a new project
--   ./medaka help | --help | -h   usage
--
-- Stdlib paths (runtime.mdk / core.mdk) resolve from MEDAKA_ROOT, mirroring
-- compiler/support/util.mdk's envOr — compiler has no getcwd/executable_name
-- extern.  The implemented subcommands are exactly the dispatch arms below
-- (check/fmt/new/build/run/test/repl/lsp/doc/check-policy/manifest/gate/interface); any other
-- subcommand falls through to the catch-all, which prints "not yet in native
-- CLI" and exits 1.

import tools.check.{checkModulesReport}
import tools.snapshot.{
  runSnapshotWorker,
  runSnapshotSupervisor,
  parseStages,
  SnapMode(..),
}
import tools.fmt.{formatSourceChecked, formattedParseFault, FmtMode(..)}
import tools.gate_cmd.{gateHelpText, runGateCmd}
import tools.interface_cmd.{interfaceHelpText, runInterfaceCmd}
import tools.new_cmd.{runNewCmd}
import tools.fetch_cmd.{runFetch, fetchHelpText, fetchArgSpec}
import tools.add_cmd.{runAdd, addHelpText, addArgSpec}
import driver.build_cmd.{
  BuildTarget(..),
  BuildPaths(..),
  BuildOptions(..),
  defaultBuildOptions,
  ppBuildReport,
  runBuild,
  emitRtObj,
  emitPreludeObj,
  defaultMedakaRoot,
  readPreludeSources,
  linkedLibraries,
}
import types.serve_policy.{ServedLibraries(..)}
import driver.link_libraries.{ForeignLib(..)}
import driver.interface_files.{
  loadPreludeInterface, PreludeInputs(..), SideFile(..), staleLine,
  shippedInputs, checkPreludeElab, preludeDeclsVerdict, reportStaleLine,
  seedCheckedLibraries, seedNamedLibraries, stdlibModuleParser,
  stdlibPartParser, servedFromHeads, readAsLoaded, noticeOnce, newPartLoad,
  loadAfter, PartLoad(..), servedHeadsUnlessProfile, partialPaths,
  noStoredHeads, headedAmong, headsBefore
}
import types.prelude_decls.{SyntaxPart(..)}
import driver.module_store.{
  ModuleStore(..), CheckPending(..), checkMadeBy, checkStoreOfEnv,
  seedCheckStore, persistChecked, persistBodies, keepHeads, storedHeads,
  savedObserved, ObservedAsk(..)
}
import driver.source_closure.{noteMakers}
import support.util.{
  envOr,
  dedup,
  initList,
  reverseL,
  testFileSuffix,
  joinNl,
  joinWith,
  splitNl,
  startsWith,
  endsWith,
  filterList,
  contains,
  listLen,
  schemeLineName,
}
import support.stage_count.{stageCountInit, stageDump, stageExit}
import support.ordmap.{
  OrdMap, omEmpty, omHasKey, omFromNames, omFromPairs, omLookup, omKeys, omSize
}
import types.publish.{TcDiag}
import support.path.{
  asArgument, baseOf, chopExt, joinPath, canonicalOrSelf, hostTextAt,
  pathFailure
}
import support.display_text.{displayText}
import support.pinned_paths.{pinnedRefusal}
import support.replace_file.{rewriteSource}
import support.timer.{
  perfEnabled, now, emitPhase, emitTotal, perfArm, emitAbortTotal
}
import list.{sortOn, last, zipWith}
import driver.profile_select.{carryVerbProfile, selectProjectProfile}
import driver.source_stamp.{BuildSources(..), sourceFingerprint}
import types.target_profile.{
  Backend(..),
  buildableNames,
  lookupProfile,
  profileBackend,
  profileName,
  selectedProfile,
}
import tools.target_check.{ppTargetDiag}
import tools.target_gate.{checkTargetJson, checkTargetRefusal}
import string.{lines, trimAscii}
import int as Int
-- The ONE argument parser.  Every verb's flag
-- vocabulary below is an `ArgSpec` value, so its `(known: …)` roster, its
-- rejection sentences and what it actually parses are three renderings of one
-- declaration instead of three hand-kept lists.  `docs/design/ARGS-DESIGN.md`.
import args.{
  ArgSpec,
  Args(..),
  spec,
  switch,
  value,
  internal,
  oneOf,
  parse,
  flag,
  flagValue,
  lastValue,
  flagValues,
  unknownFlagMessage,
  usageExitCode,
  withStrictDash,
}
import frontend.ast.{
  letBindName, Decl(..), ExternDecl(..), Expr(..), Loc(..), LetBind(..)
}
import frontend.parser.{
  parseWithPositions,
  parseResult,
}
import frontend.lexer.{tokenizeWithOffsetPairs}
import frontend.desugar_cache.{desugaredPrelude, preludeGeneration}
import frontend.desugar.{desugarIn}
import frontend.resolve.{TrustClasses, moduleTrusted}
import frontend.visibility.{useModuleIds}
import tools.target_parse.{parsedTarget, parseTargetResult}
import driver.loader.{
  loadProgramFilesLocatedE, loadProgramFilesUsing, heldSourceOverride,
  readOnceFault, readSourceE, readTargetE, readKeptTarget, typedFile,
  targetSearchRoots, sourceNotUtf8Message, dropPathTriple, modIdToPath,
  findProjectRoot, foreignFiles, projectTrust, heldTrust, stdlibOwnership,
  EntryTrust, loadedSourceOf, loadedSourceDigest
}
import driver.front_gate.{
  GateAsk(..),
  envelopeWithNotes,
  entryParseErrorText,
  loadFailureText,
  ppParseError,
}
import frontend.ast.{SiblingPair}
import driver.diagnostics.{
  CheckFiles(..), ppDiagOrBare, frontProgramOf, CheckDrive(..), CheckDump(..),
  frontEnd, checkFrontDrive, checkFrontDriveWith, ChainSteps(..), rawPassRows,
  FrontProgram(..), FrontInput(..), FrontPolicy(..), FrontOutput(..),
  StoredModules(..), noStoredModules, FrontDriveIn(..), ppDiagCliSrc,
  ppDiagCliLines, mainEntryError, ppMainEntryError, readFileSafe, ppDiagBuckets,
  stdlibExportsReader, srcLinesArr, Diag(..), DiagId(..), diagIdIsSyntax,
  Severity(..), Severity(..), cjAllToJson, pendingStaleNotice, sourceReadDiag,
  pendingEnvelopeExtras, checkJsonFileParts, emitOverrideNotes, siblingPairsOf,
  CheckJson(..), ppCheckJson, diagIsError, diagIsWarn, joinedOrNone,
  readDiagSrc, renderTripleErrors, renderTripleWarnings, residualOrGeneric,
  mainShapeWarnings
}
import json.{
  Json(..),
  jObject,
  render,
  parse as parseJson,
  asString,
}
import types.publish.{TcReport(..), tcCode}
import types.typecheck.{driveInputsFor}
import types.tc_types.{DriveInputs(..), DriveOutputs(..)}
import driver.main_autoprint.{
  executedMainInputs,
  valueMainCandidate,
}
import eval.eval.{currentEvalFile, modulePathMap, runJsonMode}
import tools.test_cmd.{runTestGradedReport, runTestOne}
import tools.test_json.{
  cliGradedTestReportOk, cliGradedTestReportJson, cliSeedOnFailure
}
import tools.test_options.{
  testHelpText, testArgSpec, parseTestEngines, parseTestCasesFlag,
  parseTestIntFlag, parseTestQuiet, adoptTestPolicy, Report(..), PhaseScope(..),
  TestOptions(..)
}
import tools.test_gate.{TestReportError(..)}
import tools.test_report.{GradedReport}
import tools.test_seed.{initTestSeed, printTestSeedLine}
import tools.test_selection.{
  filterMatchedNothing, filterMatchedNothingText, selectedCounts
}
import tools.test_walk.{
  checkTestMdkRoster, testFilesGo, unenteredNote, WalkOutcome(..)
}
import tools.test_worker.{runEvalWorker}
import tools.probe_transcript.{PolicySource(..), testSeedRef}
import tools.prop_runner.{seedPropRng, PropRequest(..)}
import tools.eval_props.{EvalWorkerRequest(..)}
import tools.doctest.{Engine(..)}
import tools.repl.{initSession, judgeReplProject, replLoop}
import tools.repl_vm.{openHost, newSession, sessionLoop}
import tools.lsp.{runServer}
import tools.mcp.{checkChangedText, runMcpServer}
import tools.index_maker.{indexMadeBy}
import tools.test_record.{
  TestRecord, closeTestRecord, openTestRecord, recordSelected
}
import tools.doc.{
  runDoc,
  docHelpText,
  docArgSpec,
  ModuleDoc,
  computeModuleDoc,
  docParseError,
  mdName,
  renderModulePage,
  renderIndex,
  renderInventory,
  rebucketLibraryImpls,
}
import tools.lint.{
  StdlibIndex,
  StdlibIndexError(..),
  indexForRun,
  allRuleNames,
  splitLintNames,
}
import tools.lint_cache.{storeEntries}
import tools.lint_baseline.{
  LintBaseline,
  LintExempt,
  noExempt,
  readLintBaseline,
  readLintExempt,
  renderLintBaseline,
}
import tools.codemod.{
  findCodemod,
  codemodMk,
  codemodWarnDecls,
  codemodListing,
  codemodSource,
  CodeMode(..),
  CodemodFault(..),
}
import tools.lint_cmd.{
  explainRule,
  lintCacheCtx,
  lintHelpText,
  renderRuleRowsJson,
  renderRuleRowsNames,
  renderRuleRowsText,
  rulesPageMarkdown,
  selectRuleRows,
  runLintJsonCmd,
  lintFilesToDiagTriples,
  baselineFileCodes,
  runProjectReport,
  resolveLintTargets,
  lintFilesGo,
  LintRun(..),
  inactiveInternalRuleUse,
}
import support.cli_targets.{
  lintTargetExists, expandLintTarget, expandTestTarget
}
import test_process.{testJobs}
import tools.probe_group.{runGroupBuildCmd}
import tools.run_policy.{absoluteIn, manifestRemarks}
import tools.check_policy.{
  runCheckPolicy,
  PolicyAsked(..),
  PolicyOutcome(..),
  Sample(..),
  sampleReport,
  sampleRunEnv,
  samplePolicyEnv,
  askedPolicy,
  runManifest,
  ManifestArgs(..),
  analyzeProgramReport,
  EntryAnalysis(..),
  linkedRemarks,
}

-- Full version string: version + commit + build date, from the ONE stamping
-- seam — test/build_native_medaka.sh stamps commit/build-date
-- alongside the fingerprint, surfaced via the `buildCommit`/`buildDate`
-- externs (same empty-on-absent contract as `buildFingerprint`). Degrades to just the bare version when neither is
-- baked (a dev/interpreted run, or a shipped binary with no provenance).
-- Used by `printVersion` (CLI `--version`) only. MCP's "initialize" handshake
-- reports the bare `medakaVersion` instead, not this — a per-build string
-- that changes on every commit is unstable as a protocol field and unpinnable
-- by any golden.
medakaVersionString : Unit -> <IO> String
medakaVersionString _ =
  let commit = buildCommit ()
  let date = buildDate ()
  if commit == "" && date == "" then
    "medaka " ++ medakaVersion
  else if commit == "" then
    "medaka \{medakaVersion} (built \{date})"
  else if date == "" then
    "medaka \{medakaVersion} (\{commit})"
  else
    "medaka \{medakaVersion} (\{commit}, built \{date})"

printVersion : Unit -> <IO> Unit
printVersion _ = putStrLn (medakaVersionString ())

-- ── staleness guard (issue #89) ─────────────────────────────────────────────
-- A ./medaka built in tree Y but run against tree X's NEWER compiler sources
-- silently applies OLD compiler semantics (an old binary misreads `1.5e3` as
-- `Unbound variable: e3`), and the version string ("0.1.0-preview") never moves,
-- so it is useless as a staleness signal.  test/build_native_medaka.sh stamps the
-- compiler-source fingerprint into the binary (surfaced by the `buildFingerprint`
-- extern); here we recompute the SAME fingerprint over the LIVE <root>/compiler
-- and <root>/stdlib and warn on a mismatch.  MEDAKA_STRICT=1 promotes the warning
-- to a hard error.  Runs on every invocation, so it is gated TIGHTLY:
-- only when a stamp was baked AND <root>/compiler is present (a shipped binary
-- has neither).
--
-- `liveSourceFingerprint` reproduces src_fingerprint_compiler() from the build
-- script byte-for-byte: names AND contents of `find -H compiler -name '*.mdk'
-- -not -name '*_test.mdk'` PLUS `find -H stdlib -name '*.mdk' -not -name
-- '*_test.mdk'`, combined and `LC_ALL=C sort`ed together, hashed by the same
-- hash_stream chain (sha256sum → shasum → cksum). stdlib/ is on this list
-- because it is compiled INTO the CLI binary too (a compiler/*.mdk module can
-- import stdlib/*.mdk), so a stdlib-only edit must be visible to this check
-- exactly like a compiler/*.mdk edit (issue #2682). The per-file `while read;
-- cat` shell loop the script uses costs ~110ms (118 forks); we stream through
-- ONE perl process (~16ms, verified byte-identical).  perl absent → the guard
-- exits non-zero → None → the check silently skips (never a false warning).
--
-- `*_test.mdk` siblings are excluded on BOTH sides: a test sibling is linked into
-- no binary, so hashing one would make editing a test report the compiler stale.
-- `-H` makes find walk a compiler/ or stdlib/ that is itself a symlink: without it
-- a MEDAKA_ROOT with a symlinked compiler/ hashes zero files and reads stale. On a
-- real directory `-H` prints the same names.
liveSourceFingerprint : String -> <IO> Option String
liveSourceFingerprint root =
  let script = stringConcat [
    "command -v perl >/dev/null 2>&1 || exit 7; cd \"", root,
    "\" && { find -H compiler -name '*.mdk' -not -name '*_test.mdk' -print;",
    " find -H stdlib -name '*.mdk' -not -name '*_test.mdk' -print; } | LC_ALL=C sort",
    " | perl -ne 'chomp; print \"$_\\n\"; open F,\"<\",$_ or next; local $/; my $c=<F>; print $c if defined $c; close F' 2>/dev/null",
    " | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; elif command -v shasum >/dev/null 2>&1; then shasum -a 256; else cksum; fi; }",
    " | cut -d' ' -f1"
  ]
  match runCommand "sh" ["-c", script]
    -- fail-open-by-design: any failure (no perl, no hash tool, spawn error)
    -- reports None, per the comment above ("the check silently skips").
    Ok (0, out, _) =>
      let h = trimAscii out
      if h == "" then None else Some h
    _ => None

-- Only a positive match lets the VM reuse the source check made at startup. The
-- MCP server repeats the check per request.
buildSources : Unit -> <IO> BuildSources
buildSources _ =
  let baked = buildFingerprint ()
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let compilerDir = joinPath root "compiler"
  if baked == "" || not (fileExists compilerDir) then
    UnknownSources
  else match sourceFingerprint root liveSourceFingerprint
    None => UnknownSources
    Some live =>
      if live == baked then MatchingSources else StaleSources compilerDir

-- C4 (docs/ops/CLI-CONFORMANCE.md §4): `run --json` and `test --json` are the
-- invocations whose aborted run writes its envelope to stderr — `run`'s stdout
-- belongs to the user program, `test --json`'s to its report — and this warning
-- is written to stderr.  Emitting it as prose there corrupts the
-- envelope; SILENCING it would hide a stale binary from every MCP/LSP consumer,
-- a severity INCREASE dressed as a fix ([W-QUIETER]).  So on those paths the
-- verdict is DEFERRED into `pendingStaleNotice` and rides INSIDE the envelope
-- as a "staleBinary" field — the same shape `noticedResult` already uses for
-- MCP results.  Every such arm that leaves WITHOUT an envelope flushes it back
-- out as prose (`runAbort`, `testDie`, `testExit`), so it is relocated on every
-- path, dropped on none.
--
-- MEDAKA_STRICT keeps its hard stop and keeps printing prose: it exits before
-- any envelope can exist, so prose is the only channel there is.
checkSourceStaleness : BuildSources -> List String -> <IO> Unit
-- The interpreter worker and the probe builders (`test --eval-worker`,
-- `test --vm-probe`, `test --group-probe`) are children of the `medaka test` CLI, the binary their
-- parent just checked; the parent has already warned. MEDAKA_STRICT, which a
-- child inherits, still stops them.
checkSourceStaleness _ ("test" :: "--eval-worker" :: _)
  | envOr "MEDAKA_STRICT" "" == "" = ()
checkSourceStaleness _ ("test" :: "--vm-probe" :: _)
  | envOr "MEDAKA_STRICT" "" == "" = ()
checkSourceStaleness _ ("test" :: "--group-probe" :: _)
  | envOr "MEDAKA_STRICT" "" == "" = ()
checkSourceStaleness (StaleSources compilerDir) argv =
  let msg =
    "warning: this ./medaka was built from compiler source that differs from "
      ++ compilerDir
      ++ "; rebuild with `make medaka`"
  if envOr "MEDAKA_STRICT" "" /= "" then
    dieMsg msg
  else if envelopeOnStderrInvocation argv then
    pendingStaleNotice := Some msg
    registerEarlyNotice argv msg
  else
    ePutStrLn msg
checkSourceStaleness _ _ = ()

-- The check family's prelude: load `<stdlibDir>/core.mdki` into the prelude
-- cache, and report a stale file on stderr, once per process: the interface,
-- then the declarations `readPreludeSources` took or did not.  Under
-- MEDAKA_STRICT a stale file stops the verb, as a stale binary does.  `run`
-- and `build` do not call this: `run --json`'s machine channel is stderr.
loadCheckPrelude : PreludeInputs -> <IO> Unit
loadCheckPrelude prelude =
  let verdict = loadPreludeInterface prelude
  reportStaleLine dieMsg None (staleLine InterfaceFile verdict)
  reportDecls None dieMsg prelude

-- The same load for a verb outside the check family, which prints nothing: a
-- stale file only means core is checked from source.
seedCheckPrelude : PreludeInputs -> <IO> Unit
seedCheckPrelude prelude =
  let _ = loadPreludeInterface prelude
  ()

-- A verb that stages no line.
unstaged : String -> Option (String -> Unit)
unstaged _ = None

-- The trees' verdict for a verb whose emitter children take them (`build`,
-- `test`), read without decoding them; the children print nothing.  The
-- declarations' verdict is this process's own.
reportChildTrees : PreludeInputs -> <IO> Unit
reportChildTrees prelude =
  reportTrees None dieMsg (checkPreludeElab prelude)
  reportDecls None dieMsg prelude

-- Is this argv one whose aborted run writes its envelope to stderr: `medaka run
-- … --json …` or `medaka test … --json …`?  Each arm is deliberately the
-- BYTE-IDENTICAL predicate its verb uses to compute its own `jsonMode`
-- (`runFlagGiven "--json"` over the post-verb argv for `run`, program passthrough
-- args included; `parse testArgSpec` for `test`, which never dies here).  If
-- the two ever disagreed, a deferred notice would be staged for an invocation
-- that never emits an envelope — i.e. suppression — so they are kept the same
-- predicate on purpose, imprecision included.
envelopeOnStderrInvocation : List String -> Bool
envelopeOnStderrInvocation ("run" :: rest) = runFlagGiven "--json" rest
envelopeOnStderrInvocation ("test" :: rest) = match parse testArgSpec rest
  Ok a => flag "--json" a
  Err _ => False
envelopeOnStderrInvocation _ = False

-- `test --json` also hands the deferred notice to the C abort emitter as a
-- prose note, so an abort that fires before `armAbortReport` (out of memory or
-- a stack overflow in the front end, a native-only run, which never arms) still
-- appends it after the abort line.  `armAbortReport` replaces the slots later,
-- so the envelope carries "staleBinary" and the prose is not printed twice.
-- Only `test` ever stores a report, so the prose flush may clear the slot
-- whenever it prints a notice.
registerEarlyNotice : List String -> String -> <IO> Unit
registerEarlyNotice ("test" :: _) msg = setAbortReport msg ""
registerEarlyNotice _ _ = ()

-- `test --json`'s exits that write no stderr envelope: flush the deferred
-- notice as prose first, so a stale-binary verdict is never dropped.
testDie : String -> <IO> Unit
testDie msg =
  flushStaleNoticeProse ()
  dieMsg msg

testExit : Int -> <IO> Unit
testExit code =
  flushStaleNoticeProse ()
  stageExit code

-- Emitter mode comes before all other start-up work: a binary run as the
-- emitter is compiling a tree newer than itself, and may print nothing the
-- emitter does not.  runtime/medaka_cli_gc.c sets the variable for a binary
-- started under the name medaka_emitter.
main : <IO, FFI "c"> Unit
main = match getEnv "MEDAKA_EMITTER_MODE"
  Some "1" => runEmitter ()
  _ => runNamedVerb ()

runNamedVerb : Unit -> <IO, FFI "c"> Unit
runNamedVerb () =
  stageCountInit ()
  let sources = buildSources ()
  checkSourceStaleness sources (args ())
  -- The one moment this is known of a compiler: later its sources are edited, and a
  -- compiler that starts then finds the makers of its stores named here.
  if sources == MatchingSources then
    noteMakers [indexMadeBy, checkMadeBy] (buildFingerprint ())
  runCli sources
  stageDump ()

runCli : BuildSources -> <IO, FFI "c"> Unit
runCli sources = match args ()
  [] => usage ()
  "help" :: _ => usage ()
  "--help" :: _ => usage ()
  "-h" :: _ => usage ()
  "--version" :: _ => printVersion ()
  "-v" :: _ => printVersion ()
  "version" :: _ => printVersion ()
  "check" :: rest => dispatchSub checkHelpText runCheckCmd rest
  "fmt" :: rest => dispatchSub fmtHelpText runFmtCmd rest
  "new" :: rest => runNewCmd rest
  "fetch" :: rest => dispatchSub fetchHelpText runFetchCmd rest
  "add" :: rest => dispatchSub addHelpText runAddCmd rest
  "build" :: rest => runBuildCmd rest
  "run" :: rest =>
    dispatchSub runHelpText (runRunCmd (sources == MatchingSources)) rest
  "test" :: "--vm-probe" :: rest =>
    runVmProbeCmd (sources == MatchingSources) rest
  "test" :: "--group-probe" :: rest => runGroupBuildCmd rest
  "test" :: "--held" :: file :: text :: rest =>
    runTestCmd (Some PolicySource { psFile = file, psText = text }) rest
  "test" :: rest => dispatchSub testHelpText (runTestCmd None) rest
  "snapshot" :: rest => dispatchSub snapshotHelpText runSnapshotCmd rest
  "doc" :: rest => dispatchSub docHelpText runDocCmd rest
  "lint" :: rest => dispatchSub lintHelpText runLintCmd rest
  "codemod" :: rest => dispatchSub codemodHelpText runCodemodCmd rest
  "check-policy" :: rest =>
    dispatchSub checkPolicyHelpText runCheckPolicyCmd rest
  "manifest" :: rest => dispatchSub manifestHelpText runManifestCmd rest
  "gate" :: rest => dispatchSub gateHelpText runGateCmd rest
  "interface" :: rest => dispatchSub interfaceHelpText runInterfaceCmd rest
  "repl" :: rest => runReplCmd rest
  "lsp" :: rest => runLspCmd rest
  "mcp" :: rest => runMcpCmd rest
  sub :: _ => unknownSubcommand sub

-- #1348: `medaka <sub> --help`/`-h` would otherwise fall straight into the
-- subcommand's own argv parsing, which (for every subcommand below) treats
-- an unrecognized leading-`-` token as either a hard parse error or — worse,
-- for `check`/`run`/`doc`/etc, whose parsers only strip a small flag
-- ALLOWLIST — a literal filename, so `medaka fmt --help` reported "unknown
-- flag: --help" and `medaka check --help` tried to read a file named
-- `--help`. `build`/`new`/`repl`/`lsp`/`mcp` already special-case `--help`/
-- `-h` internally (kept as-is); this intercepts it centrally for the rest,
-- at the FIRST position only — a `--help` appearing after a real target is
-- passed through unchanged (e.g. a program's own `--help` passthrough arg
-- to `medaka run prog.mdk --help`).
dispatchSub : String ->
  (List String -> <IO, FFI "c"> Unit) ->
  List String ->
  <IO, FFI "c"> Unit
dispatchSub help _ ("--help" :: _) =
  flushStaleNoticeProse ()
  putStrLn help
  stageExit 0
dispatchSub help _ ("-h" :: _) =
  flushStaleNoticeProse ()
  putStrLn help
  stageExit 0
dispatchSub _ run rest = run rest

-- ── usage ─────────────────────────────────────────────────────────────────
-- Takes Unit so the interpreter's top-level-value evaluation doesn't fire its
-- IO eagerly (native build only runs main); native CLI prints it on demand.
usage : Unit -> <IO> Unit
usage _ =
  putStrLn
    (stringConcat [
      "medaka. A functional language compiler\n", "\n", "Usage:\n",
      "  medaka                    Show this message\n",
      "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] <file.mdk | -> [args...]   Type-check and run a program\n",
      "  medaka build <file.mdk> [-o <out>] [--keep-ir]  Compile to a native binary (LLVM + clang)\n",
      "  medaka check [--json] [--types] [--allow-internal] <file.mdk>    Type-check without running\n",
      "  medaka test [--native | --engines eval,native,wasm,vm] [--filter <substring>] [--seed <n>] [--cases <n>] [file.mdk]    Run doctests + prop tests (--native runs doctests through a compiled native binary INSTEAD of the interpreter; --engines runs the listed set, exit is the AND; wasm needs MEDAKA_WASM_EMITTER, wasm-tools and node)\n",
      "  medaka doc <file.mdk>     Generate Markdown documentation (one file; required)\n",
      "  medaka lint [paths...]    Lint files/dirs (style rules; --fix, --cache, --disable/--only/--deny=<rules,...>)\n",
      "  medaka codemod <name> [flags] [paths...]  Apply a named source-preserving AST transform (--write/--stdout)\n",
      "  medaka snapshot [--check|--new|--bless] [paths...]  Per-stage snapshot tests (--out <dir>, --stages <a,b,..>)\n",
      "  medaka fmt [paths...]     Report unformatted files (default; use --write to rewrite in place)\n",
      "  medaka new <name>         Scaffold a new project directory\n",
      "  medaka fetch [<path>]     Fetch the git dependencies of a project into the package cache\n",
      "  medaka add <url>[@<ref>]  Pin a git dependency in the project's medaka.toml and fetch it\n",
      "  medaka repl               Start an interactive REPL (reads stdin until EOF or :quit)\n",
      "  medaka lsp                Run the language server over stdio\n",
      "  medaka mcp                Run the MCP server over stdio (JSON-RPC for agents)\n",
      "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]  Check a plugin's inferred effects against a policy\n",
      "  medaka manifest <file.mdk> [--fn name]  Emit the verified capability manifest as TOML\n",
      "  medaka gate list [<selector>...] [--json]  Query the gate registry (test/gates.toml)\n",
      "  medaka gate run [<selector>...] [--dry-run]  Run the selected gates\n",
      "  medaka interface write|verify <module.mdk>, show <file.mdki>  Write, show or verify the prelude interface file\n",
      "  medaka help               Show this message\n",
      "  medaka --version          Show the compiler version\n"
    ])

-- ── unmatched subcommand ──────────────────────────────────────────────────
-- `dispatch` above matches every verb by literal, so this arm is reached by
-- exactly the tokens that are no verb: a typo, a removed verb, or a `--`-shaped
-- token in verb position (`medaka --zz`).  The message therefore names the token
-- and points at the roster (docs/ops/CLI-CONFORMANCE.md C2), and never says that
-- the verb exists elsewhere or is still to come.
unknownSubcommand : String -> <IO> Unit
unknownSubcommand sub =
  dieMsg
    "medaka: unknown subcommand `\{sub}`; run `medaka help` for the list of subcommands"

-- ── check ─────────────────────────────────────────────────────────────────

-- Reads <MEDAKA_ROOT>/stdlib/{runtime,core}.mdk + the target, runs
-- check.runCheck, prints schemes/diagnostics.  Mirrors check_main.mdk; exit 0
-- (runCheck reports diagnostics in-band, like the interpreted driver).
--
-- `check` loads the entry and its transitive imports by the same roots and
-- priority as run/build and routes by module count: a one-module load (no
-- non-core imports) goes through the single-file runCheck (full prelude and user
-- scheme dump); a multi-module load goes through the multi-module report (resolve
-- and per-module-frame typecheck).
checkHelpText : String
checkHelpText = stringConcat [
  "medaka check — Type-check a file without running it\n", "\n", "Usage:\n",
  "  medaka check [--json] [--types] [--allow-internal] <file.mdk>\n",
  "  medaka check --changed [--since <rev>]\n", "\n",
  "  --json            emit the {\"files\":[...]} structured-diagnostics\n",
  "                    envelope instead of human text\n",
  "  --types           show the full inferred-scheme dump, prelude included\n",
  "                    (default: only your own top-level bindings; no effect\n",
  "                    under --json — the envelope carries diagnostics, not\n",
  "                    scheme dumps)\n",
  "  --allow-internal  permit internal-only externs outside stdlib/\n",
  "  --target <name>   refuse a program whose `main` performs a label this\n",
  "                    target profile does not grant (default: [target] in\n",
  "                    medaka.toml, else no target check)\n",
  "  --changed         check the .mdk files under this directory that differ\n",
  "                    from the last commit or are untracked, each with the\n",
  "                    files of its project that depend on it; takes no file\n",
  "                    and no other flag than --since\n",
  "  --since <rev>     with --changed: the commit to compare with (default:\n",
  "                    HEAD)\n", "\n",
  "A check of one file keeps what it found of each module that checked clean,\n",
  "and the next check does not check that module again while its text and what\n",
  "it reads of its imports are unchanged. The store is check/ under\n",
  "$MEDAKA_CACHE_DIR, else $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka;\n",
  "MEDAKA_CHECK_STORE=<dir> names another, MEDAKA_NO_CHECK_STORE=1 turns it off.\n"
]

-- C2: `check`'s whole flag vocabulary, as `checkHelpText` documents it.
-- `--release` is deliberately NOT here: nothing documents it for `check` and
-- `runCheckCmd` never reads it, so it is REJECTED rather than stripped.  A
-- shared flag strip that dropped it for every consumer would accept it by
-- accident instead.  (The flag check runs before any strip, so the
-- rejection wins.)
-- `withStrictDash`: `check`'s file positional is what an undeclared `-foo`
-- would otherwise fall into, so an undeclared single-dash token is rejected as
-- an unknown flag, like `--foo`.
checkArgSpec : ArgSpec
checkArgSpec =
  withStrictDash
    (spec "check" [
      switch ["--json"] "emit the structured-diagnostics envelope",
      switch ["--types"] "show the full inferred-scheme dump",
      switch
        ["--allow-internal"]
        "permit internal-only externs outside stdlib/",
      value ["--target"] "NAME" "target profile `main` must fit",
      switch
        ["--changed"]
        "check the files that differ from the last commit, with the files that depend on them",
      value ["--since"] "REV" "with --changed: the commit to compare with",
    ])

-- `medaka check --changed`: the answer the MCP server's check tool gives with no file.
runCheckChangedCmd : String -> <IO> Unit
runCheckChangedCmd since =
  let stdlibDir = joinPath (envOr "MEDAKA_ROOT" (defaultMedakaRoot ())) "stdlib"
  let answer = do
    prelude <- readPreludeSources stdlibDir
    let _ = loadCheckPrelude prelude
    checkChangedText prelude.pnRuntimeSrc prelude.pnCoreSrc stdlibDir since
  match answer
    Err why => dieMsg "medaka check --changed: \{why}"
    Ok (text, hasError) =>
      putStrLn text
      if hasError then stageExit 1

runCheckCmd : List String -> <IO> Unit
runCheckCmd argv =
  -- C2: the parse is the floor.  An unrecognized `--`-shaped token never
  -- reaches the positional list, which is how `medaka check --zzz` became an
  -- attempt to open a FILE named `--zzz` (AS-FILENAME, docs/ops/
  -- CLI-CONFORMANCE.md §5a, exemplar X3).
  let a = requireArgs checkArgSpec argv
  let perfOn = perfEnabled ()
  let perfT0 = now ()
  let jsonMode = flag "--json" a
  let allowInternal = flag "--allow-internal" a
  let typesMode = flag "--types" a
  let manyFlags = CheckFlags {
    cfTypes = typesMode,
    cfArgs =
      (if typesMode then ["--types"] else [])
        ++ (if allowInternal then ["--allow-internal"] else [])
        ++ (match lastValue "--target" a
          Some t => ["--target", t]
          None => []),
  }
  let since = lastValue "--since" a
  let changedMode = flag "--changed" a
  let hasOther =
    jsonMode
      || typesMode
      || allowInternal
      || isSome (lastValue "--target" a)
      || not (isEmpty a.positionals)
  match a.positionals
    _ if isSome since && not changedMode =>
      ePutStrLn "medaka check: --since goes with --changed"
      stageExit 1
    _ if changedMode && hasOther =>
      ePutStrLn
        "medaka check: --changed takes no file and no other flag than --since"
      stageExit 1
    _ if changedMode => runCheckChangedCmd (optionOr "HEAD" since)
    [] if not jsonMode => runCheckProjectCmd manyFlags
    [target] if not jsonMode
      && isOk (listDir target) => runCheckManyTargets manyFlags [target]
    _ :: _ :: _ if not jsonMode => runCheckManyTargets manyFlags a.positionals
    [typed] =>
      let target = typedFile typed
      perfArm perfT0
      let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
      let stdlibDir = root ++ "/stdlib"
      carryVerbProfile dieMsg (lastValue "--target" a) stdlibDir target
      let roots = targetSearchRoots stdlibDir target
      match readPreludeSources stdlibDir
        Err msg => dieMsg msg
        Ok prelude =>
          let rsrc = prelude.pnRuntimeSrc
          let csrc = prelude.pnCoreSrc
          loadCheckPrelude prelude
          let notice =
            noticeOnce (msg => reportStaleLine dieMsg None (Some msg))
          let parseModule = stdlibModuleParser True notice prelude
          if jsonMode then
            -- E: `--types` requests a human-text scheme dump; the `--json`
            -- envelope has no field for one (structured diagnostics only), so
            -- rather than silently drop the flag (the S-2/S-3/S-4 residual),
            -- name the no-op on stderr — stdout stays the plain JSON envelope,
            -- byte-identical to `--json` alone (diff_native_cli/--json goldens
            -- unaffected).
            let _ =
              if typesMode then
                ePutStrLn
                  "medaka check: --types has no effect under --json; the envelope carries no scheme dump"
            runCheckJsonCmd
              CheckFiles {
                cfParse = parseModule,
                cfRead = _ => None,
                cfSeed = seedCheckedLibraries dieMsg prelude,
                cfHeads = servedHeadsUnlessProfile,
                cfTrace = None,
              }
              perfOn
              perfT0
              allowInternal
              rsrc
              csrc
              target
              stdlibDir
          else match readKeptTarget "check" target
            Err msg => dieMsg msg
            -- Load with parseLocated (real ELoc spans), mirroring `run`
            -- (line ~678): plain loadProgram uses placeholder-loc `parse`,
            -- which collapses every span to 1:0, so an import-bearing
            -- file's Unbound-variable diagnostic pointed at the import
            -- line instead of the actual use site.
            Ok tsrc =>
              let held = heldSourceOverride target tsrc
              -- A check reads no body of a stdlib module it serves, so the load
              -- takes each one's heads and is taken again, whole, only when a
              -- module read so turns out to be checked (`servedFromHeads`).  A
              -- profile's target gate walks every body.
              let parts = newPartLoad ()
              let kept = match checkStoreOfEnv ()
                Ok found => if isNone !selectedProfile then found else None
                Err msg =>
                  dieMsg msg
                  None
              let missed = Ref omEmpty
              let headsParser = match !selectedProfile
                None =>
                  stdlibPartParser
                    HeadsPart
                    (option
                      noStoredHeads
                      (store => storedHeads store missed)
                      kept)
                    target
                    parts
                    notice
                    prelude
                Some _ => parseModule
              match loadProgramFilesUsing headsParser held target roots
                Err lerr => dieMsg (loadFailureText stdlibDir tsrc target lerr)
                Ok (first, notes) =>
                  emitOverrideNotes notes
                  let mods = map dropPathTriple first
                  let (trusted, classes) =
                    projectTrust target roots stdlibDir mods
                  -- #2072: the FFI-stamp discriminator, handed to typecheck alongside the
                  -- #1713 reference-trust set above.  Different predicate, deliberately: this
                  -- one is stdlib-root ownership with no `allow-internal` opt-out.
                  let (flatStdlib, ownedStdlib) =
                    stdlibOwnership target roots stdlibDir mods
                  let inputs = { driveInputsFor !selectedProfile flatStdlib ownedStdlib |
                    diSibling = siblingPairsOf roots first,
                  }
                  -- The program loaded again from the sources [from] was read
                  -- from, a module read in part kept so when [keep] holds of
                  -- its path.
                  let again keep from =
                    match (loadProgramFilesUsing
                      (loadAfter parts keep parseModule)
                      (readAsLoaded from held)
                      target
                      roots)
                      Err lerr =>
                        dieMsg (loadFailureText stdlibDir tsrc target lerr)
                        from
                      Ok (whole, _) => whole
                  -- A profile's target gate reads what a module's file does not
                  -- hold, and a program whose modules before its entry are all
                  -- served from the files beside the stdlib has nothing to
                  -- store.
                  let plan = match kept
                    Some store =>
                      let (libraries, named) =
                        seedNamedLibraries
                          dieMsg
                          store.stCompiler
                          prelude
                          ownedStdlib
                          first
                      if all
                        ((mid, _, _) => omHasKey mid named)
                        (initList first) then
                        librariesPlan inputs libraries parts again first
                      else
                        storePlan
                          StoreAsk {
                            saStore = store,
                            saPrelude = prelude,
                            saInputs = inputs,
                            saLibraries = libraries,
                            saNamed = named,
                            saTrusted = moduleTrusted allowInternal trusted,
                            saParts = parts,
                            saMissed = missed,
                          }
                          again
                          first
                    None =>
                      librariesPlan
                        inputs
                        (seedCheckedLibraries dieMsg prelude ownedStdlib first)
                        parts
                        again
                        first
                  let perfTLoad = now ()
                  emitPhase perfOn "load" (perfTLoad - perfT0) target
                  checkRoute
                    (_ => foreignFiles target roots stdlibDir plan.ckLoaded)
                    plan
                    inputs
                    typesMode
                    allowInternal
                    trusted
                    classes
                    roots
                    rsrc
                    csrc
                    tsrc
                    target
                  let perfTCheck = now ()
                  emitPhase perfOn "check" (perfTCheck - perfTLoad) target
                  emitTotal perfOn (perfTCheck - perfT0)
    _ =>
      ePutStrLn
        "usage: medaka check [--json] [--types] [--allow-internal] [--target <profile>] [<file.mdk> | <dir> ...]; --json takes one file.mdk"
      stageExit 1

-- `medaka check` with no target checks the project around the cwd: the
-- nearest directory above it holding a `medaka.toml`, as `medaka test` finds
-- it.  The chosen root goes to stderr, because a run started in a
-- subdirectory checks more than that subdirectory.
runCheckProjectCmd : CheckFlags -> <IO> Unit
runCheckProjectCmd flags =
  let cwd = canonicalOrSelf "."
  match findProjectRoot cwd
    None =>
      dieMsg
        "medaka check: no target given and no medaka.toml in \{cwd} or any directory above it; pass a file.mdk or directory target, or run inside a project"
    Some root =>
      ePutStrLn "medaka check: no target given; checking the project at \{root}"
      runCheckManyTargets flags [root]

-- The flags a multi-file check hands each child, and whether a clean file's
-- scheme dump is shown (`--types`) or only its `-- file: ok (…)` line.
data CheckFlags = CheckFlags { cfTypes : Bool, cfArgs : List String }

-- Checks every `.mdk` file under the targets, each in a child `medaka check`
-- run in parallel, then prints one total and exits 1 if any file failed.  A
-- failing file's diagnostics are shown as the child wrote them.
runCheckManyTargets : CheckFlags -> List String -> <IO> Unit
runCheckManyTargets flags targets = match flatMap expandLintTarget targets
  [] => dieMsg "medaka check: no .mdk files found"
  files =>
    let results =
      runCommandBatch
        (executablePath ())
        (testJobs ())
        (map (f => ["check"] ++ flags.cfArgs ++ [f]) files)
    let failed =
      listLen
        (filterList
          not
          (zipWith (checkChildReport flags.cfTypes) files results))
    let total = listLen files
    if failed == 0 then
      putStrLn "-- checked \{intToString total} file(s): all ok"
    else
      putStrLn
        "-- checked \{intToString total} file(s): \{intToString failed} with errors"
      stageExit 1

-- Shows one child check's outcome and says whether the file passed.
checkChildReport : Bool ->
  String ->
  Result String (Int, String, String) ->
  <IO> Bool
checkChildReport types file (Ok (code, out, err)) =
  ePutStr err
  let okLines = filterList (startsWith "-- ") (splitNl out)
  if code /= 0 || types then
    putStr out
  else
    putStrLn (optionOr "-- \{file}: ok" (last okLines))
  code == 0
checkChildReport _ file (Err e) =
  ePutStrLn "medaka check: \{file}: \{e}"
  False
-- Print the report, then take the exit code from the error predicate: 1 on any
-- error, so CI reads `$?`.

-- A load error (missing/cyclic import) is reported verbatim, like
-- build/run; exit 1.  No-fixture single-file files never error here.

-- One front-end run (`frontEnd`, driven by `checkFrontDrive`), then the report
-- by module count: a single loaded module (no non-core imports) ⇒ the
-- single-file runCheck (byte-identical full dump); >1 module ⇒ the multi-module
-- import-resolving report.  `mods` is dependency-first, entry last.
-- `target` is passed for positioned error output (Stage-A: file:line:col: message).
--
-- Bare `medaka check` on a clean single-file
-- program would dump the ~120-line prelude `=== TYPES ===` scheme corpus
-- ahead of the user's own bindings — noisy and beginner-unfriendly. `typesMode`
-- (the `--types` flag) opts back into that full dump, byte-identical to the
-- historical behaviour (preserves the diff_native_cli goldens, which now pass
-- `--types`). Bare `check` instead keeps only the lines naming one of the
-- user's OWN top-level bindings (`userSchemeLines`) — filtering happens HERE,
-- CLI-only, so the probe-driven goldens (check_main.mdk et al., which call
-- `runCheck`/`checkModulesEntryLines` directly) keep dumping unconditionally.
--
-- BUGFIX (internal-extern noise on stdlib/compiler self-checks): `trusted`
-- (projectTrust, owning-root based) lifts the guard for EVERY module
-- count, so `medaka check` on a bare stdlib file (e.g. `stdlib/array.mdk`, no
-- non-core imports ⇒ the single-file arm) does not flag its OWN legitimate
-- internal-extern calls unless the flag is passed every time.
-- S-3/#164: the single-file arm analyses the loader's parsed, real-span `decls`
-- for its one module, so the entry is not parsed a second time.
checkRoute : (Unit -> <IO> OrdMap Unit) ->
  CheckPlan ->
  DriveInputs ->
  Bool ->
  Bool ->
  List String ->
  TrustClasses ->
  List String ->
  String ->
  String ->
  String ->
  String ->
  <IO> Unit
checkRoute foreignOf plan inputs typesMode allowInternal trusted classes roots rsrc csrc tsrc target =
  let program = plan.ckProgram
  -- With a store the drive serves the modules the store holds as they are now
  -- and records the rest, and what it recorded is written once the raw-tree
  -- passes have given each module's rows.
  let drive = match plan.ckPending
    Some seeded =>
      checkFrontDriveWith
        (StoreSteps seeded.cpSeeded seeded.cpContent)
        target
        roots
    None => checkFrontDrive target roots
  let front = frontEnd (stdlibExportsReader roots) drive FrontInput {
    fiInputs = inputs,
    fiAllowInternal = allowInternal,
    fiTrusted = trusted,
    fiClasses = classes,
    fiRuntimeSrc = rsrc,
    fiCoreSrc = csrc,
    fiPolicy = CheckServedLibraries plan.ckServed plan.ckStored,
    fiProgram = program,
  }
  match plan.ckPending
    Some seeded =>
      let rows = checkedRows plan.ckLoaded front.foDiags
      persistChecked seeded rows
      plan.ckKeep seeded rows
    None => ()
  match program
    FrontFile (_, file, decls) | FrontNamedFile _ (_, file, decls) =>
      checkFileReport typesMode rsrc csrc tsrc target file decls front
    FrontGraph mods modPairs =>
      checkProjectReport
        foreignOf
        rsrc
        csrc
        tsrc
        target
        inputs.diSibling
        mods
        modPairs
        front

-- What a check's load settled on: the program as the front end takes it, each
-- served module handed on as its heads; the stdlib modules served from the
-- files beside their sources; what a store adds to them and what it seeded,
-- when the check has one; and what the check keeps in that store beside the
-- facts of the modules it checked, given their raw-tree rows.
data CheckPlan = CheckPlan {
  ckLoaded : List (String, String, List Decl),
  ckProgram : FrontProgram,
  ckServed : ServedLibraries,
  ckStored : StoredModules,
  ckPending : Option CheckPending,
  ckKeep : CheckPending -> (String -> Option (List TcDiag)) -> <IO> Unit,
}

-- The plan of a check with no store.  A check reads no body of a stdlib
-- module it serves, so the load took each one's heads, and is taken again,
-- whole, only when a module read so turns out to be checked
-- (`servedFromHeads`).
librariesPlan : DriveInputs ->
  ServedLibraries ->
  PartLoad ->
  ((String -> Bool) -> List (String, String, List Decl) -> <IO> List (String, String, List Decl)) ->
  List (String, String, List Decl) ->
  <IO> CheckPlan
librariesPlan inputs served parts again first =
  let asServed whole =
    optionOr whole (servedHeadsUnlessProfile inputs served whole)
  let asHeads = partialPaths parts
  let loaded = match servedFromHeads inputs served asHeads first
    Some heads => heads
    None if isEmpty asHeads => asServed first
    None => asServed (again (_ => False) first)
  CheckPlan {
    ckLoaded = loaded,
    ckProgram = frontProgramOf loaded [],
    ckServed = served,
    ckStored = noStoredModules,
    ckPending = None,
    ckKeep = _ _ => (),
  }

-- What `storePlan` is given beside the load: the store and its prelude
-- inputs, the drive's inputs, the stdlib modules served from the files beside
-- their sources and their identities, whether a module may name an internal
-- extern, and what the load noted (`PartLoad`, and the paths the store held no
-- heads for).
data StoreAsk = StoreAsk {
  saStore : ModuleStore,
  saPrelude : PreludeInputs,
  saInputs : DriveInputs,
  saLibraries : ServedLibraries,
  saNamed : OrdMap String,
  saTrusted : String -> Bool,
  saParts : PartLoad,
  saMissed : Ref (OrdMap Unit),
}

-- The plan of a check over a store.  The load took the heads the store holds
-- of each module, and a module is handed on as its heads when the drive will
-- serve it and resolve has read its bodies: its facts file was seeded under
-- the identities its imports have now, a file beside it says resolve read the
-- bodies under the answer this check gives on internal externs (`cpBodies`),
-- and each module it imports is handed on so too (`headedAmong`).  Any other
-- module read as its heads is loaded again, whole, before the step that needs
-- its bodies: one with no digest kept (`savedObserved`) before the seed, which
-- computes the digest from its tree, and one resolve or the drive will read
-- after it.  The stdlib's own modules are served from a store whole: the
-- checker claims their C symbols as it reads them.
storePlan : StoreAsk ->
  ((String -> Bool) -> List (String, String, List Decl) -> <IO> List (String, String, List Decl)) ->
  List (String, String, List Decl) ->
  <IO> CheckPlan
storePlan ask again first =
  let inputs = ask.saInputs
  let named = ask.saNamed
  let loadedIds = omFromNames (map ((mid, _, _) => mid) first) omEmpty
  let askOf (mid, path, decls) =
    map
      (src => ObservedAsk {
        oaModule = mid,
        oaSource = loadedSourceDigest path src,
        oaImports = dedup (useModuleIds decls),
        oaOwned = omHasKey mid inputs.diStdlibOwned,
        oaSibling = omHasKey "\{mid}_test" loadedIds,
        oaTrusted = ask.saTrusted mid,
      })
      (loadedSourceOf path)
  let inPart _ = omFromNames (partialPaths ask.saParts) omEmpty
  keepHeads
    ask.saStore
    (flatMap
      (m => match m
        (mid, path, _) if omHasKey path !ask.saMissed
          && not (omHasKey mid named)
          && not (omHasKey mid inputs.diStdlibOwned) => match (
          loadedSourceOf path,
          omLookup path !ask.saParts.plWhole,
        )
          (Some src, Some (_, decls)) => [(loadedSourceDigest path src, decls)]
          _ => []
        _ => [])
      (initList first))
  let stored = inPart ()
  let digests =
    filterMap
      (m => match m
        (mid, path, _) if omHasKey path stored
          && not (omHasKey mid named) => Some (
          path,
          mid,
          flatMap
            (asked =>
              if asked.oaOwned then
                None
              else
                savedObserved ask.saStore ask.saPrelude asked)
            (askOf m),
        )
        _ => None)
      first
  let saved =
    omFromPairs
      (filterMap ((_, mid, digest) => map (d => (mid, d)) digest) digests)
      omEmpty
  let undigested =
    omFromNames
      (filterMap
        ((path, _, digest) => if isNone digest then Some path else None)
        digests)
      omEmpty
  let second =
    if omSize undigested == 0 then
      first
    else
      again (path => not (omHasKey path undigested)) first
  let inPartIds loaded =
    let part = inPart ()
    filterMap
      ((mid, path, _) => if omHasKey path part then Some mid else None)
      loaded
  let program = frontProgramOf second (inPartIds second)
  let pending = match program
    FrontGraph loaded pairs =>
      Some
        (seedCheckStore
          ask.saStore
          ask.saPrelude
          inputs.diStdlibOwned
          named
          saved
          ask.saTrusted
          loaded
          pairs)
    _ => None
  let bodies = option omEmpty (seeded => seeded.cpBodies) pending
  let headed =
    headedAmong
      inputs
      (mid =>
        omHasKey mid named
          || omHasKey mid bodies && not (omHasKey mid inputs.diStdlibOwned))
      second
  let part = inPart ()
  let unserved =
    omFromNames
      (filterMap
          ((mid, path, _) =>
            if omHasKey path part && not (omHasKey mid headed) then
              Some path
            else
              None)
          (initList second)
        ++ (match last second
          Some (_, path, _) if omHasKey path part => [path]
          _ => []))
      omEmpty
  let third =
    if omSize unserved == 0 then
      second
    else
      again (path => not (omHasKey path unserved)) second
  let read = inPart ()
  let cut =
    filterMap
      ((mid, path, _) =>
        if omHasKey mid headed && not (omHasKey path read) then
          Some mid
        else
          None)
      (initList third)
  let loaded =
    headsBefore (mid => omHasKey mid headed) (path => omHasKey path read) third
  -- Asked here and not when the check ends: what is kept then would hold
  -- these trees until it did.
  let asks =
    filterMap
      (m => match m
        (mid, path, _) if not (omHasKey path read)
          && not (omHasKey mid named)
          && not (omHasKey mid inputs.diStdlibOwned) => askOf m
        _ => None)
      (initList third)
  CheckPlan {
    ckLoaded = loaded,
    ckProgram =
      if omSize unserved == 0 && isEmpty cut then
        program
      else
        frontProgramOf loaded (inPartIds loaded ++ cut),
    ckServed = ask.saLibraries,
    ckStored = StoredModules {
      smRows = option omEmpty (seeded => seeded.cpCarried) pending,
      smHeaded = filter (mid => not (omHasKey mid named)) (omKeys headed),
    },
    ckPending = pending,
    ckKeep = seeded rows => persistBodies seeded ask.saPrelude rows asks,
  }

-- The raw-tree rows of each module of [mods] by its id, from the front end's
-- buckets by file: None for a module with an error, which a store does not
-- hold.
checkedRows : List (String, String, List Decl) ->
  List (String, List Diag) ->
  String ->
  Option (List TcDiag)
checkedRows mods buckets =
  let byFile = omFromPairs buckets omEmpty
  let files = omFromPairs (map ((mid, file, _) => (mid, file)) mods) omEmpty
  mid => do
    file <- omLookup mid files
    let diags = optionOr [] (omLookup file byFile)
    if any diagIsError diags then None else Some (rawPassRows diags)

-- `check`'s single-file report over its front-end run.  `target` is the entry as
-- typed; `file` is the entry as the loader spells it, which a diagnostic names.
checkFileReport : Bool ->
  String ->
  String ->
  String ->
  String ->
  String ->
  List Decl ->
  FrontOutput CheckDump ->
  <IO> Unit
checkFileReport typesMode rsrc csrc tsrc target file decls front =
  let diags = flatMap snd front.foDiags
  let errs = filter diagIsError diags
  match errs
    [] =>
      -- Clean (no errors): the scheme dump goes to STDOUT loc-free, but any
      -- non-exhaustive-match WARNING is re-rendered LOCATED (file:L:C: + caret)
      -- to STDERR, byte-consistent with how errors render (line ~277).  The dump
      -- bundles the warning loc-free into stdout, so we strip its "Warning: …"
      -- lines and re-emit them from `diags` (which carries the real Loc the
      -- --json path already reports).  See ERROR-QUALITY.md (Located dimension).
      let warns = filter diagIsWarn diags
      -- The dump comes from the typecheck drive the front end already ran, so
      -- no second front end or elaboration is needed to print it.
      let dumpLines = match front.foDriven
        Some d => d.cdLines
        None => []
      let dump = stripWarningLines (joinNl dumpLines)
      let filtered = userSchemeLines decls dump
      let report = if typesMode then dump else filtered
      -- The target check reads the drive that produced the report, so there
      -- is no later elaboration to order the report ahead of.
      let _ = match front.foDriven
        Some d => checkTargetGate rsrc csrc tsrc target d.cdDrive
        None => ()
      putStrLn (displayText report)
      -- #916: a clean single-file check gave no unambiguous success signal —
      -- "no error lines among the interface dump" was the only tell, and on a
      -- file whose filtered dump is EMPTY (no top-level bindings the dump
      -- names, e.g. a `main`-only script) there was no output at all. Print
      -- one terse trailing line naming the file and how many of ITS OWN
      -- declarations were checked, ADDITIVE to the (still byte-identical)
      -- scheme dump above so `--types`/`--json`/dict_semantics's exact-line
      -- scheme assertions are unaffected. `--types` keeps the historical
      -- unadorned full dump (still the byte-identical escape hatch).
      let _ = if typesMode then () else putStrLn (checkOkLine target filtered)
      -- The main-shape warning reads the raw entry decls alone, so its first
      -- three (ignored) parameters are passed empty.
      let mainWarns = mainShapeWarnings [] [] [] decls
      emitLocatedWarnings tsrc file (warns ++ mainWarns)
      ()
    _ =>
      emitAbortTotal ()
      ePutStrLn (joinNl (map (ppDiagCliLines (srcLinesArr tsrc) file) errs))
      stageExit 1

-- `check`'s multi-module report over its front-end run.  RESOLVE-phase errors
-- (e.g. importing a name a module does not export — PrivateNameAccess) go to
-- STDERR + exit 1, mirroring the single-file arm's channel discipline
-- (errors→stderr).  #41: each module's resolve errors are attributed to its OWN
-- file, not a single `target` fallback that mislabels every imported-module
-- error as the entry file.
checkProjectReport : (Unit -> <IO> OrdMap Unit) ->
  String ->
  String ->
  String ->
  String ->
  List SiblingPair ->
  List (String, String, List Decl) ->
  List (String, List Decl) ->
  FrontOutput CheckDump ->
  <IO> Unit
checkProjectReport foreignOf rsrc csrc tsrc target _sibling mods _modPairs front =
  match front.foDriven
    None => dieMsg (ppDiagBuckets front.foDiags)
    Some dump => match locatedProjectDiags foreignOf front.foDiags
      -- BUGFIX (imported-module diagnostics): when there ARE type errors, render
      -- the accumulated per-module diagnostics LOCATED (`file:L:C: msg` + caret),
      -- across ALL modules — reusing the exact analyzeProject surface `--json`
      -- mirrors — instead of the entry report's loc-free `TYPE ERROR: …` (which
      -- also dropped every imported-module error's location).  Clean ⇒ the schemes
      -- dump + main-shape warnings, unchanged.  Errors go to stderr, as the
      -- single-file arm's do (docs/ops/CLI-CONFORMANCE.md C4).
      (Some errText, _, _) =>
        emitAbortTotal ()
        ePutStrLn errText
        stageExit 1
      (None, projWarns, hiddenCount) =>
        -- The schemes go to stdout and every warning to stderr, located in its
        -- own module's file, as the single-file arm does.
        let report = stripWarningLines (checkModulesReport front.foReport)
        checkTargetGate rsrc csrc tsrc target dump.cdDrive
        putStrLn (displayText report)
        putStrLn (checkOkLine target report)
        emitWarningLines (flatMap renderTripleWarnings projWarns)
        -- A clean-looking report must not stand for warnings it left out.
        emitHiddenDiagNote hiddenCount
        -- The main-shape warning reads the entry module's raw decls alone, so its
        -- first three (ignored) parameters are passed empty.
        let mainWarns = match last (map dropPathTriple mods)
          Some (_, edecls) => mainShapeWarnings [] [] [] edecls
          None => []
        emitLocatedWarnings tsrc target mainWarns

-- ── main shape ──────────────────────────────────────────────────────────────
-- `check`'s warning (`mainShapeWarnings`) and `run`/`build`'s refusal
-- (`mainEntryError`) live in `compiler/driver/diagnostics.mdk`, beside the
-- section comment that states which verb reports which shape.

-- ── the target check ────────────────────────────────────────────────────────
-- `check`'s refusal of a program its typecheck accepted, when a profile is
-- selected: the refusal is the verdict, so it replaces the clean report.
checkTargetGate : String ->
  String ->
  String ->
  String ->
  CheckDrive ->
  <IO> Unit
checkTargetGate rsrc csrc tsrc target drive =
  match checkTargetRefusal rsrc csrc target drive.cdPaths drive
    [] => ()
    ds =>
      emitAbortTotal ()
      ePutStrLn (joinNl (map (ppTargetDiag target tsrc) ds))
      stageExit 1

-- Resolve `--target` (over the manifest) and carry the profile; a name the
-- table does not know aborts.
carryTargetProfile : Option String -> String -> String -> <IO> Unit
carryTargetProfile flagValue stdlibDir entry =
  carryVerbProfile dieMsg flagValue stdlibDir entry

-- ── C1/C2: the one flag floor every verb shares ────────────────────────────
-- docs/ops/CLI-CONFORMANCE.md §2 (RATIFIED).  Every verb rejects an
-- unrecognized `--`-shaped token in flag position; the rejection goes to
-- stderr, names the offending token AND the verb's known flag set, and exits
-- 1.  No verb may treat an unrecognized `--` token as a filename (the
-- AS-FILENAME cell `check`/`doc`/`check-policy`/`manifest` would otherwise occupy,
-- which turns a typo'd flag into `No such file or directory`), and no verb may
-- ignore one (`lint`'s SILENT-ACCEPT cell — exit 0, nothing printed,
-- indistinguishable from a clean run).
--
-- The wording is `medaka test`'s (#2316), which is the reference
-- implementation and the only one that told the reader what to type next.
-- The per-verb original of this now calls it, so ONE
-- writer owns the sentence, the exit code and the known-set rendering instead
-- of ten near-copies drifting apart (the tree carried FIVE wordings for this
-- one event).
--
-- C1 (§1) rides along, because the two conventions are the same scan: a
-- value-taking flag is recognised in BOTH spellings, so `--flag v` consumes
-- its value (never mistaking the value for a positional or for an unknown
-- flag) and `--flag=v` is the same flag.  Neither spelling is ever silently
-- dropped or reinterpreted.
--
-- The scan, the sentences and the `(known: …)`
-- rendering all live in `stdlib/args.mdk`, and every `<verb>ArgSpec` below is
-- the ONE declaration they are rendered from.  No verb rewrites argv before
-- parsing: `args.mdk` accepts both C1 spellings uniformly, so no verb has to
-- normalise argv into the one spelling its own parser happened to read.

-- The IO shape every migrated verb calls.  `requireArgs <verb>ArgSpec argv`
-- replaces the old `assertCliFlags "<verb>" bools values argv` at every site:
-- one call, one declaration, and the parsed `Args` handed back instead of
-- discarded (the old helper VALIDATED and then let each verb re-scan raw argv
-- with its own reader, which is how the two could disagree).
--
-- Rejections go to stderr and exit `usageExitCode` (C3 — ratified for every
-- rejection this helper owns, whatever the verb's other exit codes do).
--
-- ⚠️ `test/diff_compiler_cli_reject_floor.sh` derives its COVERED-VERB set from
-- the `requireArgs <name>ArgSpec` call sites here plus each spec's own
-- `spec "<verb>"` head.  Renaming this function, or the `…ArgSpec` suffix,
-- leaves both properties K and S uncovered-but-green — update that derivation
-- in the same commit.
requireArgs : ArgSpec -> List String -> <IO> Args
requireArgs sp argv = match parse sp argv
  Ok a => a
  Err msg =>
    ePutStrLn msg
    stageExit usageExitCode
    Args { given = [], positionals = [], rest = [], aliases = [] }

-- ── check --json ───────────────────────────────────────────────────────────
-- Keys are in alphabetical order:
--   file entry:   file, diagnostics
--   diagnostic:   message, range, severity, source
--   range:        end, start
--   position:     character, line

-- Run check --json.  Loads the graph once with the located loader and runs one `frontEnd` over it
-- (`checkJsonFileParts`), enveloped by module count as `checkRoute` reports.
-- When the load fails, the ENTRY's parse errors are detected FIRST via
-- parseResult; an IMPORTED module's are reported by the loader itself (#100),
-- attributed to that module.
-- Output: {"files":[{"file":<path>,"diagnostics":[...]}]}
-- Exits 1 if any error diagnostic; 0 otherwise.
-- The whole routing (parse-error / load-error / single / multi module) now lives
-- in `checkJsonFile` (driver.diagnostics), shared with the `medaka mcp`
-- medaka_check tool.  This driver prints the JSON and gates the exit code, and
-- on a clean program folds in the selected profile's refusal (`checkTargetJson`).
-- `target` is `readFile`'d FIRST (mirrors the medaka_check MCP handler,
-- `runCheckTool` in tools/mcp.mdk) so a nonexistent/unreadable path reports a
-- file-not-found diagnostic instead of falling into `checkJsonFile`'s import
-- loader, which otherwise misreports it as an unknown-module R-MODULE-LOAD
-- diagnostic (`checkJsonFile` reads the path itself via `readFileSafe`, which
-- swallows the error as `""`). The text read here is the text checked: the
-- load and the rendering take it through `cfRead`, so the target is read once.
runCheckJsonCmd : CheckFiles ->
  Bool ->
  Float ->
  Bool ->
  String ->
  String ->
  String ->
  String ->
  <IO> Unit
runCheckJsonCmd files perfOn perfT0 allowInternal rsrc csrc target stdlibDir =
  match readTargetE target
    Err e =>
      emitAbortTotal ()
      println (cjSourceReadJson target e)
      stageExit 1
    Ok tsrc =>
      let held = { files | cfRead = heldSourceOverride target tsrc }
      let (cj, hasErr, drive) =
        checkJsonFileParts held allowInternal rsrc csrc target stdlibDir
      let refused =
        if hasErr then
          None
        else
          checkTargetJson checkTargetRefusal rsrc csrc target stdlibDir cj drive
      -- `checkJsonFileParts` loads and checks in one call, so this arm has no
      -- load row to time: its one `check` row covers the whole JSON check, and
      -- stdout keeps the envelope alone.
      let perfTCheck = now ()
      emitPhase perfOn "check" (perfTCheck - perfT0) target
      emitTotal perfOn (perfTCheck - perfT0)
      match refused
        Some refusedCj =>
          println (ppCheckJson refusedCj)
          stageExit 1
        None =>
          println (ppCheckJson cj)
          if hasErr then stageExit 1

-- #1078: `medaka build --json`'s envelope for a build-STAGE failure — the
-- emitter/clang step itself, AFTER the front-end gate has already passed.
-- Same `{"files":[...]}` shape as every other `--json` path (`cjAllToJson`),
-- one span-less `Diag` carrying the emitter's
-- own message verbatim, so a caller keying off `code` (AGENTS.md) can
-- distinguish this from a front-end R-*/T-* diagnostic. Registered in
-- compiler/DIAGNOSTIC-CODES-DESIGN.md.
cjBuildFailedJson : String -> String -> String
cjBuildFailedJson target msg = cjAllToJson [
  (target, "", [Diag SevError (Coded RBuildFailed) msg None None None]),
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
        let cc = envOr "CC" "clang"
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

-- The envelope for a target the entry read refused, unlocated, whose code tells a
-- file that does not exist from a module that does not (`R-MODULE-LOAD`).
cjSourceReadJson : String -> Option String -> String
cjSourceReadJson target why =
  cjAllToJson [(target, "", [sourceReadDiag target why])]

-- Drop the loc-free "Warning: …" lines the scheme dump carries, so
-- the located re-render (emitLocatedWarnings) is the single warning surface —
-- otherwise the CLI would print each warning twice (loc-free + located).  Scheme
-- lines are "name : type", never "Warning: …", so this only removes warnings.
stripWarningLines : String -> String
stripWarningLines s =
  joinNl (filter (l => not (startsWith "Warning: " l)) (splitNl s))

-- 0.1.0 preview UX (audit #6): filter the "name : scheme" dump down to
-- just the lines naming one of THIS file's own top-level bindings, dropping the
-- prelude's ~120 always-present schemes (eq/append/map/println/…). Each kept
-- line's name is matched by exact "\{name} : " prefix (scheme lines are never
-- "Warning: …" — those are already stripped by `stripWarningLines` upstream).
--
-- O(lines × log names): a line's candidate name is uniquely determined
-- (`schemeLineName`: the text before its first " : ", since identifiers hold no
-- space), so one set lookup decides the line.  A scan of every top-level name per
-- line is quadratic in the file and dominates `medaka check` on a large one.
userSchemeLines : List Decl -> String -> String
userSchemeLines decls report =
  let names = omFromNames (topLevelNames decls) omEmpty
  joinNl (filter (namesUserBinding names) (splitNl report))

-- #916: the terse "clean check" success line. `filtered` is the ALREADY
-- user-scheme-filtered dump (empty string when a file names no bindings the
-- dump would show, e.g. a `main`-only script) — count its non-empty lines
-- rather than re-deriving from `decls`, so the number always matches what
-- the reader can see printed just above it.
checkOkLine : String -> String -> String
checkOkLine target filtered =
  let n = count (/= "") (splitNl filtered)
  "-- \{target}: ok (\{intToString n} declaration(s) checked, 0 errors)"

namesUserBinding : OrdMap Unit -> String -> Bool
namesUserBinding names l = match schemeLineName l
  Some n => omHasKey n names
  None => False

-- Every name a top-level Decl of this file introduces into value scope,
-- regardless of `pub` (single-file `check` has no module boundary to gate on).
topLevelNames : List Decl -> List String
topLevelNames [] = []
topLevelNames ((DAttrib _ d) :: rest) = topLevelNames [d] ++ topLevelNames rest
topLevelNames ((DFunDef _ n _ _ _ _) :: rest) = n :: topLevelNames rest
topLevelNames ((DTypeSig _ n _ _) :: rest) = n :: topLevelNames rest
topLevelNames ((DExtern (ExternDecl { edName = n, ... })) :: rest) =
  n :: topLevelNames rest
topLevelNames ((DLetGroup _ binds) :: rest) =
  map letBindName binds ++ topLevelNames rest
topLevelNames (_ :: rest) = topLevelNames rest

-- Re-render warning Diags LOCATED (file:L:C: + caret) to STDERR, exactly like
-- errors (ppDiagCliSrc).  Warnings do not change the exit code (stays 0).
emitLocatedWarnings : String -> String -> List Diag -> <IO> Unit
emitLocatedWarnings _ _ [] = ()
emitLocatedWarnings src file ws =
  ePutStrLn (joinNl (map (ppDiagCliLines (srcLinesArr src) file) ws))

-- The warnings of a library's modules `check` leaves out are counted, so its report
-- does not read as a clean bill of health; `--json` reports them per file.
emitHiddenDiagNote : Int -> <IO> Unit
emitHiddenDiagNote 0 = ()
emitHiddenDiagNote 1 =
  ePutStrLn
    "1 further diagnostic in imported modules; rerun with --json to see it"
emitHiddenDiagNote n =
  ePutStrLn
    "\{intToString n} further diagnostics in imported modules; rerun with --json to see them"

-- #1348: writing REQUIRES `--write`. The bare form would otherwise default to
-- FmtWrite (silent in-place rewrite, no output, exit 0 whether or not
-- anything changed) — a destructive operation indistinguishable from a
-- no-op, and it once silently reformatted ~500 tracked files. The bare
-- default is now `FmtCheck`: read-only (never touches the file), reports
-- which files are NOT formatted (one line each, exit 1 if any), and is
-- SILENT + exit 0 when everything is already formatted — exactly `--check`
-- with no flag needed. This is chosen over defaulting to `--stdout`
-- (dumping the formatted source to stdout) because it is the one behaviour
-- that already generalizes uniformly across a single file, multiple files,
-- and a directory target (`--stdout` inherently requires exactly one file,
-- so a bare `medaka fmt somedir/` would need a second, different default);
-- it also matches the read-only convention of `gofmt -l`/`rustfmt --check`.
-- `--write` is the only mode that mutates, and it now prints a one-line
-- summary of what it did (`formatted N file(s)` / `already formatted`) —
-- see `fmtWriteSummaryLine` — so a write can never again produce zero
-- observable output.
--
-- A single literal-file target keeps the ORIGINAL single-file path
-- byte-for-byte (goldens depend on this).  A directory target (or multiple
-- targets) recursively expands via the SAME `expandLintTarget`/
-- `collectMdkFiles` walk `medaka lint` uses (dir/file discriminated by
-- `listDir`; skips dotfiles/dot-dirs; no test/-exclusion, matching lint's
-- own behavior) and formats every `.mdk` found, aggregating exit codes the
-- way `medaka lint`'s multi-file path does (any error → exit 1).
fmtHelpText : String
fmtHelpText = stringConcat [
  "medaka fmt — Format .mdk file(s)\n", "\n", "Usage:\n",
  "  medaka fmt [--check | --stdout | --write] <path>...\n", "\n",
  "Read-only unless --write is given.\n", "\n",
  "  (default)    same as --check: reports files that are not formatted\n",
  "               (exit 1 if any); prints nothing when already formatted.\n",
  "               Never writes.\n",
  "  --check      explicit form of the default\n",
  "  --stdout     print the formatted result to stdout (single file only);\n",
  "               never writes\n",
  "  --write, -w  rewrite the file(s) in place and print a one-line summary\n",
  "               (\"formatted N file(s)\" / \"already formatted\")\n", "\n",
  "A path may be a file or a directory (recursively expanded; dotfiles and\n",
  "dot-dirs are skipped).\n"
]

runFmtCmd : List String -> <IO> Unit
runFmtCmd argv =
  -- ORDER IS LOAD-BEARING and preserved: the mode-conflict check runs on RAW
  -- argv, BEFORE the parse, so `medaka fmt --write --stdout --zzz` still
  -- reports the conflict rather than the unknown flag.  Moving it after
  -- `requireArgs` would swap those two messages.
  assertFmtOneMode argv
  runFmtArgs (requireArgs fmtArgSpec argv)

-- §5f, mirroring `snapshotMode`: two modes at once is a person who does not
-- know which one they meant, and guessing for them is how an intended
-- `--write` becomes a no-op that still exits 0.
assertFmtOneMode : List String -> <IO> Unit
assertFmtOneMode argv = match fmtModeConflict argv
  [] => ()
  [_] => ()
  many =>
    ePutStrLn
      "medaka fmt: \{joinWith " " many} are mutually exclusive; pass one"
    stageExit 1

runFmtArgs : Args -> <IO> Unit
runFmtArgs a =
  -- C2: `fmt`'s classification is `-`-prefix, not `--`-prefix — PRE-EXISTING
  -- and deliberate, because `-w` is a real fmt flag, so a bare `-x` is a flag
  -- typo here and not a path.  `args.mdk` deliberately leaves an UNDECLARED
  -- single-dash token as a positional (a filename may start with `-`), so the
  -- extra half of fmt's rule is applied here rather than lost.
  assertFmtNoDashTargets a.positionals
  match (fmtModeOf a, a.positionals)
    (_, []) =>
      ePutStrLn "Usage: medaka fmt [--check | --stdout | --write] <path>..."
      stageExit 1
    -- `listDir` Err = literal file (EXACT original single-file behavior); Ok =
    -- a directory, recursively expanded.
    (mode, [target]) => match listDir target
      Err _ => fmtOne mode target
      Ok _ => fmtManyTargets mode [target]
    (mode, targets) => fmtManyTargets mode targets

-- C2/C3: an unrecognized flag exits 1, like every other verb's -- as do the
-- bare-usage and `no .mdk files found` arms above (C3: 2 is RESERVED).
assertFmtNoDashTargets : List String -> <IO> Unit
assertFmtNoDashTargets [] = ()
assertFmtNoDashTargets (x :: rest) =
  if stringLength x > 0 && stringSlice 0 1 x == "-" then
    dieMsg (unknownFlagMessage fmtArgSpec x)
  else
    assertFmtNoDashTargets rest

-- The three modes are LAST-WINS (each arm overwrites `mode`).  `Args.given` keeps argv order and records the
-- CANONICAL name whichever spelling was typed, so `-w` lands here as
-- `--write`.  Default is `FmtCheck`.
fmtModeOf : Args -> FmtMode
fmtModeOf a = fmtModeGo a.given FmtCheck

fmtModeGo : List (String, Option String) -> FmtMode -> FmtMode
fmtModeGo [] m = m
fmtModeGo ((k, _) :: rest) m
  | k == "--check" = fmtModeGo rest FmtCheck
  | k == "--stdout" = fmtModeGo rest FmtStdout
  | k == "--write" = fmtModeGo rest FmtWrite
  | otherwise = fmtModeGo rest m

-- Multiple targets and/or a directory target: expand to concrete .mdk files
-- and format each, aggregating. `--stdout` only makes sense for one file.
fmtManyTargets : FmtMode -> List String -> <IO> Unit
fmtManyTargets FmtStdout _ =
  dieMsg "medaka fmt: --stdout requires exactly one file"
fmtManyTargets mode targets =
  let files = flatMap expandLintTarget targets
  match files
    [] => dieMsg "medaka fmt: no .mdk files found"
    _ =>
      let (failed, changed) = fmtFilesGo mode files (0, 0)
      let _ = match mode
        FmtWrite => putStrLn (fmtWriteSummaryLine changed failed)
        _ => ()
      if failed > 0 then stageExit 1

-- Fold over an expanded file list, formatting each and aggregating whether
-- how many files had an error (read failure, parse error, a byte-pinned
-- refusal, or a --check finding unformatted output — mirrors
-- `lintFilesGo`'s aggregation) AND, for
-- `--write`, how many files were actually rewritten (so the caller can print
-- the "#1348" summary line once for the whole batch rather than per file).
fmtFilesGo : FmtMode -> List String -> (Int, Int) -> <IO> (Int, Int)
fmtFilesGo _ [] acc = acc
fmtFilesGo mode (f :: rest) (failedAcc, changedAcc) =
  let (hadErr, changed) = fmtOneReport mode f
  fmtFilesGo mode rest (
    failedAcc + (if hadErr then 1 else 0),
    changedAcc + (if changed then 1 else 0),
  )

-- One line summarizing a `--write` run over N files: 0 changed reads as
-- "already formatted" (mirrors `fmtOne`'s single-file wording), one file
-- changed keeps the singular, more than one pluralizes.  A file that failed
-- (refused as byte-pinned, unparseable, unwritable) is counted after the
-- semicolon, so the line never claims a tree is formatted when it is not.
fmtWriteSummaryLine : Int -> Int -> String
fmtWriteSummaryLine 0 0 = "already formatted"
fmtWriteSummaryLine 1 0 = "formatted 1 file"
fmtWriteSummaryLine n 0 = "formatted \{intToString n} files"
fmtWriteSummaryLine n failed =
  "formatted \{intToString n} \{if n == 1 then "file" else "files"}; \{intToString failed} not rewritten (see above)"

-- The line `fmt` and the codemods print for a file they could not read: the
-- encoding refusal carries its own path, any other failure is prefixed with it.
sourceReadLine : String -> Option String -> String
sourceReadLine file None = "error: \{sourceNotUtf8Message file}"
sourceReadLine file (Some msg) = "\{file}: \{msg}"

-- Like `fmtOne` but reports to stdout/stderr and RETURNS (hadErr, changed)
-- instead of exiting immediately, so `fmtFilesGo` can aggregate across many
-- files (the single-file path still calls `fmtOne` directly and exits per
-- its own original codes, unchanged). `changed` is only meaningful for
-- `FmtWrite` — every other mode returns `False` for it.
fmtOneReport : FmtMode -> String -> <IO> (Bool, Bool)
fmtOneReport mode file = match readForFmt mode file
  Err e =>
    ePutStrLn (sourceReadLine file e)
    (True, False)
  -- One lexing pass shared by the parse check and the formatter.
  Ok src => match tokenizeWithOffsetPairs src
    (toks, pairs) => match formatSourceChecked src toks pairs
      Err e =>
        ePutStrLn (ppParseError src file e)
        (True, False)
      Ok formatted => match mode
        FmtStdout =>
          putStr formatted
          (False, False)
        FmtCheck =>
          if formatted == src then
            (False, False)
          else
            ePutStrLn (notFormattedMsg file src formatted)
            (True, False)
        FmtWrite =>
          if formatted == src then
            (False, False)
          else match pinnedRefusal file
            Some refusal =>
              ePutStrLn refusal
              (True, False)
            None => match formattedParseFault formatted
              Some fault =>
                ePutStrLn (fmtFaultLine file fault)
                (True, False)
              None => match rewriteSource file src formatted
                Err msg =>
                  ePutStrLn "\{file}: \{hostTextAt file msg}"
                  (True, False)
                Ok _ => (False, True)

-- What `fmt --write` says in place of rewriting [file] with text that does
-- not parse.
fmtFaultLine : String -> String -> String
fmtFaultLine file fault =
  "\{file}: not rewritten: the formatted text does not parse (\{fault}). This is a fault in `medaka fmt`, and the file is unchanged; `medaka fmt --stdout \{file}` prints the text"

fmtArgSpec : ArgSpec
fmtArgSpec = spec "fmt" [
  switch ["--check"] "report unformatted files; write nothing",
  switch ["--stdout"] "print the formatted source of one file",
  switch ["--write", "-w"] "rewrite the file in place",
]

-- §5f: `--write` and `--stdout` are mutually exclusive MODES, but both would
-- be accepted with `--stdout` silently winning — so `medaka fmt --write
-- --stdout f.mdk` writes nothing and exits 0, which reads as a successful
-- rewrite.  `snapshot` already refuses its own mode conflict rather than
-- guessing (`snapshotMode`); this mirrors that message.
-- Reads RAW argv (not the parsed `Args`) on purpose — see `runFmtCmd`'s
-- ORDER note.  `contains` is the "appears anywhere in argv" test, spelled
-- with the helper the file already imports.
fmtModeConflict : List String -> List String
fmtModeConflict argv =
  let writeOn = contains "--write" argv || contains "-w" argv
  let named = filterList (f => contains f argv) ["--check", "--stdout"]
  if writeOn then named ++ ["--write"] else named

-- What `fmt --check` says about a file that is not formatted: the first line
-- at which it differs from its formatted text, in the `file:line:` form an
-- editor jumps to.
notFormattedMsg : String -> String -> String -> String
notFormattedMsg file src formatted =
  "\{file}:\{firstChangedLine 1 (lines src) (lines formatted)}: not formatted"

firstChangedLine : Int -> List String -> List String -> Int
firstChangedLine n (x :: xs) (y :: ys) =
  if x == y then firstChangedLine (n + 1) xs ys else n
firstChangedLine n _ _ = n

-- `fmt --write` writes the file back; the other modes read it once.
readForFmt : FmtMode -> String -> <FileRead> Result (Option String) String
readForFmt FmtWrite file = readTargetE file
readForFmt _ file = readSourceE file

fmtOne : FmtMode -> String -> <IO> Unit
fmtOne mode file = match readForFmt mode file
  Err e => dieMsg (sourceReadLine file e)
  -- PARSE-ERROR-LOCATION Stage 1: surface a located parse error before
  -- formatSource's panicking `parse` fires a bare `parse error`.
  -- One lexing pass shared by the parse check and the formatter.
  Ok src => match tokenizeWithOffsetPairs src
    (toks, pairs) => match formatSourceChecked src toks pairs
      Err e => dieMsg (ppParseError src file e)
      Ok formatted => match mode
        FmtStdout => putStr formatted
        FmtCheck =>
          if formatted == src then
            ()
          else
            dieMsg (notFormattedMsg file src formatted)
        FmtWrite =>
          if formatted == src then
            putStrLn "already formatted"
          else match pinnedRefusal file
            Some refusal => dieMsg refusal
            None => match formattedParseFault formatted
              Some fault => dieMsg (fmtFaultLine file fault)
              None => match rewriteSource file src formatted
                Err msg => dieMsg "\{file}: \{hostTextAt file msg}"
                Ok _ => putStrLn "formatted 1 file"

-- ── codemod ────────────────────────────────────────────────────────────────
-- `medaka codemod <name> [codemod-flags] [--write|--stdout] <paths...>`.
--
-- Registry-driven (tools/codemod.mdk): the first arg names a codemod; the rest
-- splits into mode flags (--write/--stdout), the codemod's OWN value-taking flags
-- (any other `--flag value`, handed to the codemod's `mk`), and file/dir targets
-- (expanded by the SAME `expandLintTarget`/`collectMdkFiles` walk fmt/lint use).
--
-- Modes mirror `fmt`: default is a DRY-RUN that prints `would rewrite: <file>`
-- per changed file and exits 1 if any would change (0 otherwise), so idempotence
-- is a plain exit-code check; `--write` rewrites only files that actually change;
-- `--stdout` prints one file's result (original text if unchanged).  A bare
-- `medaka codemod` lists the registry and exits 2.
codemodHelpText : String
codemodHelpText = stringConcat [
  "medaka codemod — Apply a named source-preserving AST transform\n", "\n",
  "Usage:\n", "  medaka codemod <name> [flags] [--write|--stdout] <paths...>\n",
  "\n",
  "  (default)  dry-run: prints \"would rewrite: <file>\" per changed file,\n",
  "             exits 1 if any file would change. Never writes.\n",
  "  --write    rewrite only the files that actually change\n",
  "  --stdout   print one file's result (single file only)\n", "\n",
  "Any other --flag consumes the next token as its value, passed to the\n",
  "named codemod. Run `medaka codemod` with no arguments to list the\n",
  "available codemods.\n", "\n",
  "NOTE: `--help`/`-h` is only recognized in the FIRST position — as\n",
  "`medaka codemod --help`, before a codemod name. `medaka codemod <name>\n",
  "--help` is NOT special-cased (it is a codemod flag) and codemod-specific\n",
  "help does not exist yet.\n"
]

runCodemodCmd : List String -> <IO> Unit
runCodemodCmd [] = listCodemodsAndExit ()
runCodemodCmd (name :: rest) = match findCodemod name
  -- C3/C4: an unrecognized first token would otherwise produce ONE message — "unknown
  -- codemod '<tok>'" — for two different mistakes, and `medaka codemod <dir>`
  -- got the wrong one: a path was read as a codemod NAME, so a directory (empty
  -- or not) was reported as a typo'd codemod rather than as the missing name it
  -- is.  Discriminate on whether the token names something on disk.  Note this
  -- is deliberately NOT an emptiness check: `medaka codemod src/` is the SAME
  -- mistake whether or not `src/` holds `.mdk` files, and reporting "no .mdk
  -- files found" for a full directory would be a lie.  Both arms land on
  -- (stderr, 1) with the usage listing.
  None =>
    let _ =
      if lintTargetExists name then
        ePutStrLn
          "medaka codemod: missing codemod name; `\{name}` is a path, and the codemod name comes first"
      else
        ePutStrLn "medaka codemod: unknown codemod `\{name}`"
    listCodemodsAndExit ()
  Some cm => match splitCodemodArgv rest CmDry [] []
    Err msg => dieMsg msg
    Ok (mode, cargs, targets) => match codemodMk cm cargs
      Err msg => dieMsg "medaka codemod \{name}: \{msg}"
      Ok xf =>
        let files = flatMap expandLintTarget targets
        match files
          [] => dieMsg "medaka codemod: no .mdk files found"
          _ => match mode
            CmStdout => match files
              [one] => codemodStdout xf (codemodWarnDecls cm cargs) one
              _ =>
                ePutStrLn "medaka codemod: --stdout requires exactly one file"
                stageExit 1
            _ =>
              if codemodFilesGo
                mode
                xf
                (codemodWarnDecls cm cargs)
                files
                False then
                stageExit 1

-- C4: every caller of this is an ERROR path (bare `medaka codemod`, or a first
-- token that is neither a known codemod nor usable as one), so the usage block
-- is a diagnostic, not an answer — stderr, not stdout.  `medaka codemod --help`
-- is handled upstream by `dispatchSub` and still prints help to stdout at exit
-- 0, which is where the "listing as an answer" case lives.
listCodemodsAndExit : Unit -> <IO> Unit
listCodemodsAndExit _ =
  ePutStrLn "Usage: medaka codemod <name> [flags] [--write|--stdout] <paths...>"
  ePutStrLn ""
  ePutStrLn "Available codemods:"
  dieMsg codemodListing

-- Split the post-name argv into (mode, codemod-flags, paths).  --write/--stdout
-- are consumed as modes; any other `--flag` is a codemod flag that consumes the
-- NEXT token as its value (the effect-labels convention: --strip <v>, --rename
-- <v>); everything else is a target path.
splitCodemodArgv : List String ->
  CodeMode ->
  List String ->
  List String ->
  Result String (CodeMode, List String, List String)
splitCodemodArgv [] mode cargs paths = Ok (mode, reverseL cargs, reverseL paths)
splitCodemodArgv ("--write" :: rest) _ cargs paths =
  splitCodemodArgv rest CmWrite cargs paths
splitCodemodArgv ("--stdout" :: rest) _ cargs paths =
  splitCodemodArgv rest CmStdout cargs paths
-- C1: `--strip=<v>` would otherwise be taken as a flag literally NAMED `--strip=<v>`
-- that then ate the next token (a PATH) as its value.  A codemod's flag names
-- are its own (there is no central roster to consult), so the `=` form is
-- split structurally here — `--strip=Log` becomes `--strip`, `Log` in `cargs`
-- and consumes nothing else, which is exactly what the space form produces.
splitCodemodArgv (tok :: rest) mode cargs paths =
  if startsWith "--" tok then match codemodFlagEq tok
    Some (nm, v) => splitCodemodArgv rest mode (v :: nm :: cargs) paths
    None => match rest
      v :: rest2 => splitCodemodArgv rest2 mode (v :: tok :: cargs) paths
      [] => Err "medaka codemod: flag `\{tok}` requires a value"
  else
    splitCodemodArgv rest mode cargs (tok :: paths)

-- `--flag=value` split for a codemod flag: ANY `--`-shaped token with an `=`,
-- since the name set is per-codemod (unlike the shared flag splitter, which is told
-- which names to split).  A leading `=` (`--=v`) is not a flag name; leave it
-- to the codemod's own `mk` to reject by name.
codemodFlagEq : String -> Option (String, String)
codemodFlagEq tok = do
  i <- stringIndexOf "=" tok
  if i <= 2 then
    None
  else
    Some (stringSlice 0 i tok, stringSlice (i + 1) (stringLength tok) tok)

-- --stdout for a single file: parse errors exit 1, otherwise print the rewritten
-- (or, if unchanged, the original) source.  Advisory warnings go to stderr.
codemodStdout : (Decl -> (Decl, Bool)) ->
  (List Decl -> List String) ->
  String ->
  <IO> Unit
codemodStdout xf warnFn file = match readSourceE file
  Err e => dieMsg (sourceReadLine file e)
  Ok src => match codemodSource xf src
    Err e => dieMsg (codemodFaultLine src file e)
    Ok result =>
      emitCodemodWarns warnFn file src
      match result
        None => putStr src
        Some out => putStr out

-- Dry-run / --write fold over an expanded file list.  Returns whether the
-- process should exit 1: for dry-run that is "any file would change"; for
-- --write it is "any read/parse/write error" (a successful rewrite is exit 0).
codemodFilesGo : CodeMode ->
  (Decl -> (Decl, Bool)) ->
  (List Decl -> List String) ->
  List String ->
  Bool ->
  <IO> Bool
codemodFilesGo mode xf warnFn xs0 acc0 = go xs0 acc0
  where
    go [] acc = acc
    go (f :: rest) acc =
      let signal = codemodOneReport mode xf warnFn f
      go rest (acc || signal)

codemodOneReport : CodeMode ->
  (Decl -> (Decl, Bool)) ->
  (List Decl -> List String) ->
  String ->
  <IO> Bool
codemodOneReport mode xf warnFn file = match readSourceE file
  Err e =>
    ePutStrLn (sourceReadLine file e)
    True
  Ok src => match codemodSource xf src
    Err e =>
      ePutStrLn (codemodFaultLine src file e)
      True
    Ok result =>
      emitCodemodWarns warnFn file src
      match result
        None => False
        Some out if out == src => False
        Some out => match mode
          CmWrite => match pinnedRefusal file
            Some refusal =>
              ePutStrLn refusal
              True
            None => match rewriteSource file src out
              Err msg =>
                ePutStrLn "\{file}: \{hostTextAt file msg}"
                True
              Ok _ => False
          _ =>
            putStrLn "would rewrite: \{file}"
            True

codemodFaultLine : String -> String -> CodemodFault -> String
codemodFaultLine src file (Unparsed e) = ppParseError src file e
codemodFaultLine _ file (KeptAsWritten line) =
  "\{file}:\{line}: not rewritten: a comment inside this declaration has no place in its rewritten text. Move the comment out of the declaration, or make this change by hand; the file is unchanged"

-- Emit a codemod's advisory warnings for one file to stderr.  Safe to reparse:
-- the caller only reaches here after `codemodSource` proved the source parses.
emitCodemodWarns : (List Decl -> List String) -> String -> String -> <IO> Unit
emitCodemodWarns warnFn file src =
  let (decls, _) = parseWithPositions src
  emitWarnLines file (warnFn decls)

emitWarnLines : String -> List String -> <IO> Unit
emitWarnLines _ [] = ()
emitWarnLines file (w :: ws) =
  ePutStrLn "\{file}: warning: \{w}"
  emitWarnLines file ws

-- ── fetch ─────────────────────────────────────────────────────────────────
-- `medaka fetch` and `medaka add` are the verbs that run a networked `git` and
-- fill the package cache; check, run, build and test read it and say to run
-- `medaka fetch` when an entry is missing.
runFetchCmd : List String -> <IO> Unit
runFetchCmd argv =
  let a = requireArgs fetchArgSpec argv
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let code = runFetch (root ++ "/stdlib") a.positionals
  if code == 0 then () else stageExit code

-- `medaka add` is the other: it reaches `git` through `tools/fetch_cmd.mdk`.
runAddCmd : List String -> <IO> Unit
runAddCmd argv =
  let a = requireArgs addArgSpec argv
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let code = runAdd (root ++ "/stdlib") a.positionals
  if code == 0 then () else stageExit code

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
        value ["-o"] "PATH" "output path for the binary",
        -- `value`, not `oneOf`: the rejection sentence for a bad target is
        -- `lookupProfile`'s own `unknown target '…' (known: …)`.
        value ["--target"] "PROFILE" "target profile to build for",
        value ["--emit-rt-obj"] "PATH" "precompile the C runtime to an object",
        value
          ["--emit-prelude-obj"]
          "PATH"
          "precompile the prelude to an object",
      ])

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
    let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
    let cc = envOr "CC" "clang"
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
      let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
      let cc = envOr "CC" "clang"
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
    Ok (input, outOpt, _) =>
      if not (fileExists input) then
        dieMsg ("error: no such file: " ++ input)
      else
        if isDir input == Ok True then
          dieMsg "medaka build: \{input}: Is a directory"
        match readOnceFault input
          Some why => dieMsg "medaka build: \{input}: \{why}"
          None => ()
        let target = buildTargetOrDie a input
        perfArm perfT0
        let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
        let medaka = envOr "MEDAKA" "medaka"
        let cc = envOr "CC" "clang"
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
  Ok (input, outOpt, _) => match selectBuildProfile a input
    Err msg =>
      println (cjBuildFailedJson "" msg)
      stageExit 1
    Ok target =>
      let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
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
      "usage: medaka build [--target <profile>] <file.mdk> [-o <out>] [--keep-ir] [--allow-internal] [--json] [--stamp-build] [--no-confine]\n",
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
parseBuildArgs : Args -> Result String (String, Option String, BuildTarget)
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
buildStdlibDir () = envOr "MEDAKA_ROOT" (defaultMedakaRoot ()) ++ "/stdlib"

buildTargetOrDie : Args -> String -> <IO> BuildTarget
buildTargetOrDie a input = match selectBuildProfile a input
  Ok target => target
  Err msg =>
    dieMsg msg
    TNative

finishBuildArgs : List String ->
  Option String ->
  BuildTarget ->
  Result String (String, Option String, BuildTarget)
finishBuildArgs [] _ _ =
  Err "usage: medaka build [--target <profile>] <file.mdk> [-o <out>]"
finishBuildArgs [input] out target = Ok (typedFile input, out, target)
finishBuildArgs _ _ _ = Err "error: medaka build takes exactly one input file"

-- ── test ──────────────────────────────────────────────────────────────────
-- Read <MEDAKA_ROOT>/stdlib/{runtime,core}.mdk, then drive test_cmd.runTest
-- (doctests + prop tests).
-- runTest reads the three sources itself and prints the report in-band; a read
-- error (prelude OR target) makes runTest return False (a file
-- that can't even be opened is a FAILURE, not a vacuous pass — only a file
-- that parses clean with zero doctests/props is vacuously True).  Roots mirror
-- run: the entry's dir (user modules shadow stdlib) then MEDAKA_ROOT/stdlib.
--
-- Target resolution mirrors `medaka lint`/`medaka fmt`: a single literal-file
-- arg is one `runTest` call.  A directory arg, a
-- `medaka.toml` project dir, or multiple args are expanded via the SAME
-- walk lint/fmt use, short of the projects nested in it, and every resolved
-- `.mdk` file is tested in turn, aggregating: exit nonzero iff ANY file's
-- tests failed OR couldn't be read.
-- Bare `medaka test <file>` runs the native engine alone; `--native` is
-- sugar for that same `--engines native`, never an addition to the
-- interpreter. `--engines eval` selects the interpreter, `--engines wasm` the
-- WasmGC backend, and `--engines eval,native` runs both.  An unknown
-- `--engines` name is a hard diagnostic naming the valid set — never a silent
-- drop, which would let a typo run nothing and still exit 0 (the exact "didn't
-- run looks like passed" failure this whole arc exists to close).

-- [held] is the policy a parent run was given (`testChildWords`).
runTestCmd : Option PolicySource -> List String -> <IO> Unit
runTestCmd held argv0 =
  -- Every value flag takes both spellings, so `--filter=zzz` and
  -- `--filter zzz` must both parse; that normalisation and the unknown-flag
  -- check are `args.mdk`'s job.
  let a = requireArgs testArgSpec argv0
  if flag "--eval-worker" a then
    flushStaleNoticeProse ()
    runEvalWorkerCmd a
  else match parseTestEngines a
    Err msg => testDie "medaka test: \{msg}"
    Ok engines => match parseTestCasesFlag a
      Err msg => testDie "medaka test: \{msg}"
      Ok casesOpt => match parseTestIntFlag "--seed" a
        Err msg => testDie "medaka test: \{msg}"
        Ok seedOpt => match parseTestQuiet a
          Err msg => testDie "medaka test: \{msg}"
          Ok report =>
            let _ = match seedOpt
              Some s => seedPropRng s
              None => ()
            let options = TestOptions {
              engines = engines,
              cases = optionOr 100 casesOpt,
              filter = flagValue "--filter" a,
              phases = PropsAndTests,
            }
            let jsonMode = flag "--json" a
            match (initTestSeed (), adoptTestPolicy held a engines)
              (Err msg, _) => testDie "medaka test: \{msg}"
              (_, Err msg) => testDie "medaka test: \{msg}"
              (Ok _, Ok _) => runTestTargets options report seedOpt jsonMode a

runTestTargets : TestOptions ->
  Report ->
  Option Int ->
  Bool ->
  Args ->
  <IO> Unit
runTestTargets options report seedOpt jsonMode a = match a.positionals
  [] =>
    if jsonMode then
      testDie
        "medaka test --json: needs a single file.mdk target; with no target, medaka test runs the whole enclosing project"
    else
      runTestProjectCmd options report seedOpt
  [target] => match listDir target
    Err _ =>
      if jsonMode then
        runTestJsonCmd options (typedFile target)
      else
        runTestOne options report (typedFile target)
    Ok _ =>
      if jsonMode then
        testDie
          "medaka test --json: directory targets are not supported; pass a single file.mdk target"
      else
        runTestManyTargets options report seedOpt [target]
  targets =>
    if jsonMode then
      testDie "medaka test --json: exactly one file.mdk target is supported"
    else
      runTestManyTargets options report seedOpt targets

-- The supervisor sends the target, the `--filter` value (a JSON string, or
-- null for none), the property count N, N JSON-string encoded exact `(name,
-- seed, cases)` triples, then one `(kind, index, name, line)` group per `test`
-- or doctest example: `kind` is "test" or "example" and `index` its position
-- among the file's selected ones. These are
-- internal replay requests, so they do not share normal test's target
-- expansion or user-facing defaulting rules.
runEvalWorkerCmd : Args -> <IO> Unit
runEvalWorkerCmd a = match parseEvalWorkerPositionals a.positionals
  Err message => dieMsg "medaka test --eval-worker: \{message}"
  Ok (target, filterOpt, requests) => runEvalWorker target filterOpt requests

parseEvalWorkerPositionals : List String ->
  Result String (String, Option String, List EvalWorkerRequest)
parseEvalWorkerPositionals (target :: filterText :: countText :: fields) = do
  filterOpt <- parseWorkerFilter filterText
  count <- parseWorkerInt "property count" countText
  requests <- parseEvalWorkerRequests count fields
  Ok (target, filterOpt, requests)
parseEvalWorkerPositionals _ =
  Err "expected a target, a filter, a property count and the requests"

parseWorkerFilter : String -> Result String (Option String)
parseWorkerFilter text = match parseJson text
  Ok JNull => Ok None
  Ok (JString filter) => Ok (Some filter)
  _ => Err "the filter is not a JSON string or null"

-- [count] property triples, then the test and example groups.
parseEvalWorkerRequests : Int ->
  List String ->
  Result String (List EvalWorkerRequest)
parseEvalWorkerRequests 0 fields = parseEvalTestRequests fields
parseEvalWorkerRequests count (nameText :: seedText :: casesText :: rest) = do
  name <- parseWorkerField "name" nameText
  seed <- parseWorkerInt "seed" seedText
  cases <- parseWorkerInt "cases" casesText
  if cases <= 0 then
    Err "property request \{debug name} has a non-positive case budget"
  else do
    requests <- parseEvalWorkerRequests (count - 1) rest
    Ok (EvalPropRequest (PropRequest name seed cases) :: requests)
parseEvalWorkerRequests _ _ =
  Err "property requests must be name, seed, cases triples"

parseEvalTestRequests : List String -> Result String (List EvalWorkerRequest)
parseEvalTestRequests [] = Ok []
parseEvalTestRequests (kindText :: indexText :: nameText :: lineText :: rest) =
  do
    kind <- parseWorkerField "kind" kindText
    index <- parseWorkerInt "test index" indexText
    name <- parseWorkerField "name" nameText
    line <- parseWorkerInt "test line" lineText
    requests <- parseEvalTestRequests rest
    match kind
      "test" => Ok (EvalTestRequest index name line :: requests)
      "example" => Ok (EvalExampleRequest index name line :: requests)
      _ => Err "unknown request kind \{debug kind}"
parseEvalTestRequests _ =
  Err "test and example requests must be kind, index, name, line groups"

parseWorkerInt : String -> String -> Result String Int
parseWorkerInt role text = do
  field <- parseWorkerField role text
  match Int.parse field
    Some value => Ok value
    None => Err "property request \{role} is not an integer: \{debug field}"

parseWorkerField : String -> String -> Result String String
parseWorkerField role text = match parseJson text
  Ok json => match asString json
    Some field => Ok field
    None => Err "property request \{role} is not a JSON string"
  Err _ => Err "property request \{role} is not a JSON string"

-- `medaka test` with no target (#3443): test the project enclosing the current
-- directory exactly as `medaka test <root>` would. The root is the NEAREST
-- `medaka.toml` at or above the cwd, the same walk-up the loader, `medaka build`
-- and a no-target `medaka lint` use. A project under the root is not entered
-- (`expandTestTarget`), and a run from inside it tests it. The chosen root goes
-- to stderr, because a run started in a subdirectory tests more than that
-- subdirectory. With no manifest anywhere above, it refuses; it never falls back
-- to testing the cwd.
runTestProjectCmd : TestOptions -> Report -> Option Int -> <IO> Unit
runTestProjectCmd options report seedOpt =
  let cwd = canonicalOrSelf "."
  match findProjectRoot cwd
    None =>
      dieMsg
        "medaka test: no target given and no medaka.toml in \{cwd} or any directory above it; pass a file.mdk or directory target, or run inside a project"
    Some root =>
      ePutStrLn "medaka test: no target given; testing the project at \{root}"
      runTestManyTargets options report seedOpt [root]

-- ── test --json (#2295 (d)) ──────────────────────────────────────────────────
-- `medaka test --json <file.mdk>`: structured counterpart of the human
-- `medaka test` report, matching `medaka lint --json`'s flag convention (one
-- JSON object to stdout, exit 1 iff the run failed; an aborted run writes its
-- envelope to stderr and leaves stdout empty).  Single-file only for
-- now: the directory/multi-target walk stays human-text-only.
--
-- `mcp.mdk`'s `testReportJson` is a different envelope: medaka_test does not run
-- the `test "…"` phase, and the JSON and human arms of `medaka test` agree on all
-- three phases.  `--seed` reaches this path through `seedPropRng` in `runTestCmd`,
-- before this function is called.
runTestJsonCmd : TestOptions -> String -> <IO> Unit
runTestJsonCmd options path =
  -- An eval-engine panic aborts this process before the report prints; the
  -- panic chokepoint then emits the `run --json` envelope on stderr, so the
  -- seed rides in it.
  runJsonMode := True
  pendingEnvelopeExtras := match !testSeedRef
    Some n => [("seed", JInt n)]
    None => []
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let stdlibDir = root ++ "/stdlib"
  let record = openTestRecord stdlibDir path buildSources
  let outcome = do
    inputs <- readPreludeSources stdlibDir
    let _ = seedCheckPrelude inputs
    match testSourceOrRefusal stdlibDir path
      Err refusal => Ok (Err refusal)
      Ok source => testJsonOutcome options record inputs stdlibDir path source
  let r = map (printTestJson options path) outcome
  closeTestRecord record
  match r
    Err e => testDie e
    Ok ok => if ok then flushStaleNoticeProse () else testExit 1

-- Prints the report of [path] and answers whether it passed.
printTestJson : TestOptions ->
  String ->
  Result TestReportError GradedReport ->
  <IO> Bool
printTestJson options path outcome =
  let report = cliGradedTestReportJson path options.engines outcome
  putStrLn (render (cliSeedOnFailure outcome report))
  cliGradedTestReportOk outcome

-- The report of the target [path] whose text [source] parses, or why no part of it
-- was selected.
testJsonOutcome : TestOptions ->
  Option TestRecord ->
  PreludeInputs ->
  String ->
  String ->
  String ->
  <IO> Result String (Result TestReportError GradedReport)
testJsonOutcome options record inputs stdlibDir path source =
  let target = parsedTarget stdlibDir path source
  recordSelected
    record
    [
      ("\{stdlibDir}/runtime.mdk", inputs.pnRuntimeSrc),
      ("\{stdlibDir}/core.mdk", inputs.pnCoreSrc),
    ]
    source
    (_ => selectedCounts options.filter target)
  if filterMatchedNothing options.filter target then
    Err (filterMatchedNothingText path)
  else
    Ok (runTestGradedReport options inputs target)

-- The text of the test target [path], or the refusal of one that cannot be read or
-- does not parse, in the words the human arm prints (`runTestUnderProfile`).  The
-- report carries it as it carries a failed typecheck.
testSourceOrRefusal : String -> String -> <IO> Result TestReportError String
testSourceOrRefusal stdlibDir path = do
  source <- mapErr TestSetupError (readKeptTarget "test" path)
  match parseTargetResult source
    Err e =>
      Err
        (TestSetupError
          (entryParseErrorText
            stdlibDir
            source
            path
            (targetSearchRoots stdlibDir path)
            e))
    Ok _ => Ok source

-- Directory/project/multi-target path: expand every target to concrete .mdk
-- files (`expandTestTarget`), then run+aggregate.  C3
-- (docs/ops/CLI-CONFORMANCE.md §3): an empty resolved set (empty dir, or a dir
-- with no .mdk files) is a USAGE ERROR — `(stderr, 1)`, the ONE pair every verb
-- uses for "no .mdk files found".  A test command that ran zero tests and exited 0 is precisely the
-- "didn't run looks like passed" failure the test arc exists to close.
-- `runTest`'s single-file zero-doctest pass is a DIFFERENT case and unchanged:
-- there a file was resolved and examined, and it had nothing to assert.
runTestManyTargets : TestOptions ->
  Report ->
  Option Int ->
  List String ->
  <IO> Unit
runTestManyTargets options report seedOpt targets =
  let expanded =
    map
      (target => expandTestTarget (isSome (findProjectRoot target)) target)
      targets
  let files = flatMap fst expanded
  let unentered = flatMap snd expanded
  each ePutStrLn (toList (unenteredNote files unentered))
  match files
    [] => dieMsg "medaka test: no .mdk files found"
    _ =>
      let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
      let rtPath = root ++ "/stdlib/runtime.mdk"
      let corePath = root ++ "/stdlib/core.mdk"
      let stdlibDir = root ++ "/stdlib"
      let rosterOk = checkTestMdkRoster targets unentered files
      reportSupervisedTrees stdlibDir rtPath corePath
      let walk = testFilesGo options report stdlibDir seedOpt files
      if walk.walkFailed || not rosterOk then
        if walk.walkSeed then printTestSeedLine ()
        stageExit 1

-- The trees' verdict for a `test` run that hands every file to a child process:
-- the children hold the trees and a passing child's stderr is not shown, so this
-- process reports it, from the files' header and digest alone.
reportSupervisedTrees : String -> String -> String -> <IO> Unit
reportSupervisedTrees stdlibDir rtPath corePath = match (
  readFile rtPath,
  readFile corePath,
)
  (Ok rsrc, Ok csrc) => reportChildTrees (shippedInputs stdlibDir rsrc csrc)
  _ => ()

-- ── doc ───────────────────────────────────────────────────────────────────
-- The `doc` arm: read the target file, parse
-- (capturing decl positions + comments), typecheck a desugared copy through the
-- single-file path for inferred schemes, extract PUBLIC-decl doc entries, and
-- print Markdown to stdout.  Prelude sources (runtime.mdk/core.mdk) come from
-- MEDAKA_ROOT for scheme inference, exactly as check/run/test do.
--
-- A second mode is gated on `--out DIR`: one or more module positionals become
-- a small generated library — a page per module (`DIR/<module>.md`), an index
-- (`DIR/index.md`), and a machine-readable inventory (`DIR/inventory.json`).
-- Both modes read the same `docArgSpec` (of `tools/doc.mdk`), so the
-- roster/help/rejection can never drift apart.
runDocCmd : List String -> <IO> Unit
runDocCmd argv =
  -- An unknown token must never pass through as the target, and
  -- `--json`/`--types`/`--release` (§5c: "accepted and silently ignored") are
  -- unknown to `doc` and rejected as such.
  let a = requireArgs docArgSpec argv
  match flagValue "--out" a
    Some dir => runDocLibraryTargets dir a.positionals
    None => runDocTargets a.positionals

-- §5f: `medaka doc <a> <b>` would otherwise render <a> and silently ignore every
-- later positional at exit 0.  `doc` is single-file, so a second target is a
-- usage error — mirrors `check`'s own extra-positional arm.
runDocTargets : List String -> <IO> Unit
runDocTargets [] = dieMsg "usage: medaka doc <file.mdk>"
runDocTargets (_ :: _ :: _) =
  dieMsg "usage: medaka doc <file.mdk> (doc takes exactly one file)"
runDocTargets (target :: _) =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let stdlibDir = root ++ "/stdlib"
  carryTargetProfile None stdlibDir target
  let roots = targetSearchRoots stdlibDir target
  let r = do
    prelude <- readPreludeSources stdlibDir
    let _ = seedCheckPrelude prelude
    tsrc <- readKeptTarget "doc" target
    let _ =
      orExit
        (mapErr
          (entryParseErrorText stdlibDir tsrc target roots)
          (parseResult tsrc))
    Ok
      (putStr (runDoc prelude.pnRuntimeSrc prelude.pnCoreSrc tsrc target roots))
  match r
    Err msg => dieMsg msg
    Ok v => v

-- ── doc: library mode (S-doc-library-mode) ──────────────────────────────────
-- `medaka doc --out DIR <file.mdk> [<file.mdk> ...]`: read + doc every target,
-- write one page per module, one index, one inventory.
runDocLibraryTargets : String -> List String -> <IO> Unit
runDocLibraryTargets _ [] =
  dieMsg "usage: medaka doc --out DIR <file.mdk> [<file.mdk> ...]"
runDocLibraryTargets outDir targets =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let stdlibDir = root ++ "/stdlib"
  let r = do
    prelude <- readPreludeSources stdlibDir
    let _ = seedCheckPrelude prelude
    _ <- mapErr (pathFailure "medaka doc: --out" outDir) (ensureOutDir outDir)
    -- A `*_test.mdk` sibling holds a module's tests, not library surface, so
    -- the library reference has no page for it ([P-TEST-SIBLING]).
    mds <- collectModuleDocs
      prelude.pnRuntimeSrc
      prelude.pnCoreSrc
      stdlibDir
      (filter (t => not (endsWith testFileSuffix t)) targets)
    -- `rebucketLibraryImpls` runs at the `List ModuleDoc` level, after
    -- every module is computed and before ANY output is written, so the
    -- pages, the index and the inventory all read the same (already
    -- re-filed) entry lists — an impl cannot be on one page and indexed
    -- under another.
    --
    -- `targets` arrives in whatever order the shell/CLI handed it
    -- (`stdlib/*.mdk` glob expansion), which is locale-dependent —
    -- collation of `.` vs `_` differs across LC_COLLATE settings, so
    -- e.g. `net.mdk`/`net_async.mdk` can swap places between machines.
    -- Sort by module name here so index.md/inventory.json are
    -- byte-identical regardless of invocation order.
    Ok (writeLibraryOutputs outDir (rebucketLibraryImpls (sortOn mdName mds)))
  match r
    Err msg => dieMsg msg
    Ok v => v

-- `EEXIST` is success only when the path is a directory, links followed; the host's text stands otherwise.
ensureOutDir : String -> <FileRead, FileWrite> Result String Unit
ensureOutDir d = match makeDir d
  Ok _ => Ok ()
  Err e => if errCode e == "EEXIST" && isDir d == Ok True then Ok () else Err e

-- Read + doc every kept target, each under its own project's profile,
-- short-circuiting on the first read failure.
collectModuleDocs : String ->
  String ->
  String ->
  List String ->
  <IO> Result String (List ModuleDoc)
collectModuleDocs rsrc csrc stdlibDir xs0 = go xs0
  where
    go [] = Ok []
    go (target :: rest) = do
      tsrc <- readKeptTarget "doc" target
      match docParseError target tsrc
        Some msg => Err msg
        None =>
          carryTargetProfile None stdlibDir target
          let roots = targetSearchRoots stdlibDir target
          let md = computeModuleDoc rsrc csrc tsrc target roots
          map (md :: _) (go rest)

-- A library page is named for its module's DERIVED name (`mdName`: a stdlib
-- module's import id, otherwise the basename minus `.mdk`), so two non-stdlib
-- targets in different directories that share a basename claim the SAME page: `writeLibraryPages` wrote one and then
-- overwrote it with the other, the index grew a dead link plus two
-- identically-titled sections, and `inventory.json` filed both modules' entries
-- under one name — all silently, at exit 0.  Refuse instead, BEFORE writing
-- anything, so a half-written output tree is never left behind.
checkDistinctModuleNames : List ModuleDoc -> <IO> Unit
checkDistinctModuleNames mds = checkDistinctGo mds []

checkDistinctGo : List ModuleDoc -> List String -> <IO> Unit
checkDistinctGo [] _ = ()
checkDistinctGo (md :: rest) seen =
  let n = mdName md
  -- Bound: `seen` gets one name per `medaka doc` target path on the command line; it is as long as the number of targets typed.
  -- lint-disable-next-line rule-list-as-set
  if elemStrCli n seen then
    ePutStrLn
      "medaka doc --out: two targets share the module name `\{n}` and would write the same page `\{n}.md`; rename one"
    stageExit 1
  else
    checkDistinctGo rest (n :: seen)

elemStrCli : String -> List String -> Bool
elemStrCli _ [] = False
elemStrCli x (y :: ys) = x == y || elemStrCli x ys

writeLibraryOutputs : String -> List ModuleDoc -> <IO> Unit
writeLibraryOutputs outDir mds =
  checkDistinctModuleNames mds
  writeLibraryPages outDir mds
  writeLibraryFile outDir "index.md" (renderIndex mds)
  writeLibraryFile outDir "inventory.json" (renderInventory mds)

writeLibraryPages : String -> List ModuleDoc -> <IO> Unit
writeLibraryPages _ [] = ()
writeLibraryPages outDir (md :: rest) =
  writeLibraryFile outDir (mdName md ++ ".md") (renderModulePage md)
  writeLibraryPages outDir rest

writeLibraryFile : String -> String -> String -> <IO> Unit
writeLibraryFile outDir name contents =
  match writeFile (joinPath outDir name) contents
    Ok _ => ()
    Err msg => dieMsg (pathFailure "medaka doc:" (joinPath outDir name) msg)

-- ── check-policy ───────────────────────────────────────────────────────────
-- Parse `--allow L1,L2,… | --policy FILE / --fn name / <file>`, load and analyze the
-- target as `manifest` does (`analyzeTarget`), read the named fn's inferred
-- effect row, and accept (+ run on a sample request) or reject (+ print the
-- call chain) per the policy.  We print the report and exit 0 (accept) / 1
-- (reject).  Defaults are allow "Cache,Log" and fn "transform".
checkPolicyHelpText : String
checkPolicyHelpText = stringConcat [
  "medaka check-policy — Check a plugin's inferred effects against an allow-list\n",
  "\n", "Usage:\n",
  "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]\n",
  "\n",
  "  --allow L1,L2,...  effect labels the plugin is permitted to use, each\n",
  "                     granted whole (default: Cache,Log)\n",
  "  --policy FILE      the policy file the plugin must fit, as `medaka run\n",
  "                     --policy` reads it; a grant with a value goes here\n",
  "  --fn name          the function whose inferred effect row is checked\n",
  "                     (default: transform)\n", "\n",
  "Prints an accept/reject header; on accept, also runs the plugin on a\n",
  "sample request, unless the plugin reaches a function the sample run does\n",
  "not provide. Exit 0 on accept, 1 on reject. A plugin that fails on the\n",
  "sample is still accepted: one line after the header gives its error.\n"
]

-- `--allow`, `--policy` and `--fn` take values; only the space form would be
-- read, so `--allow=IO` would fall through as the first positional and become
-- the filename.  Both spellings reach the same key.
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as the target
-- file; it is rejected as an unknown flag, like `--x`.
policyArgSpec : ArgSpec
policyArgSpec =
  withStrictDash
    (spec "check-policy" [
      value ["--allow"] "L1,L2,..." "effect labels the plugin may use",
      value ["--policy"] "FILE" "the policy file the plugin must fit",
      value ["--fn"] "NAME" "the function whose effect row is checked",
    ])

runCheckPolicyCmd : List String -> <IO> Unit
runCheckPolicyCmd argv0 =
  let a = requireArgs policyArgSpec argv0
  -- Last wins on each value, the first positional is the file, and the
  -- defaults are the documented ones (Cache,Log / transform).
  let fn = optDefault (lastValue "--fn" a) "transform"
  let refuse msg =
    ePutStrLn "medaka check-policy: \{msg}"
    stageExit 1
  match (firstPositional a, flagValues "--allow" a, flagValues "--policy" a)
    (None, _, _) =>
      ePutStrLn
        "usage: medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]"
      stageExit 1
    (_, _ :: _, _ :: _) =>
      refuse "`--allow` and `--policy` each state the whole policy; give one"
    -- One policy is judged: of two, neither is silently the one that counts.
    (_, _, _ :: _ :: _) =>
      refuse "`--policy` is given more than once; give one policy file"
    (_, _ :: _ :: _, _) =>
      refuse
        "`--allow` is given more than once; name every label in one, with commas between them"
    (Some target, _, [path]) =>
      -- The sample run is this command again, and judges the text this one
      -- read: a policy read from a pipe is not there to read twice.
      let text =
        if envOr sampleRunEnv "" == target then
          envOr samplePolicyEnv ""
        else
          readPolicyFile path
      checkPolicyOf
        target
        (["--policy", path], Some text)
        (PolicyFile path text)
        fn
    (Some target, allow, _) =>
      let labels = match allow
        [named] => named
        _ => "Cache,Log"
      checkPolicyOf target (["--allow", labels], None) (AllowLabels labels) fn

-- The first positional, or `None` — keeps the first bare token and ignores
-- every later one.
firstPositional : Args -> Option String
firstPositional a = match a.positionals
  [] => None
  f :: _ => Some f

optDefault : Option String -> String -> String
optDefault (Some v) _ = v
optDefault None d = d

-- Judges [fn] of [target] against the policy [asked], which the flags of
-- [given] state: the sample run is this command again with them, and with the
-- text of a policy file, where one was read, in `samplePolicyEnv`.
checkPolicyOf : String ->
  (List String, Option String) ->
  PolicyAsked ->
  String ->
  <IO> Unit
checkPolicyOf target (given, text) asked fn =
  match analyzeTarget "check-policy" target fn
    Err diags if diags == "no '\{fn}' entry found" =>
      dieMsg ("rejected. " ++ diags)
    -- A target `check` refuses has no row to judge: the refusal names what
    -- failed and carries `check`'s own diagnostics.
    Err diags =>
      ePutStrLn
        "rejected. compiler analysis failed before policy evaluation; `medaka check \{target}` reports:"
      dieMsg diags
    Ok analysis =>
      -- A policy file is read as a run reads it, so what a run would say of
      -- its lines is said here, once: not again by the sample run.
      match (asked, askedPolicy asked)
        (PolicyFile _ _, Ok policy) if envOr sampleRunEnv "" /= target =>
          remarkJudged target analysis.eaTarget.tiModules policy
        _ => ()
      judgedPolicy target given text fn (runCheckPolicy analysis asked fn)

-- Prints the verdict [outcome] and sets the exit status.  C4
-- (docs/ops/CLI-CONFORMANCE.md §4): stdout carries the answer and stderr
-- everything else.  The accept report is the answer; the rejection report is
-- the reason for a nonzero exit, a diagnostic, and goes to stderr, where every
-- sibling verb reports failure.
judgedPolicy : String ->
  List String ->
  Option String ->
  String ->
  PolicyOutcome ->
  <IO> Unit
judgedPolicy _ _ _ _ (PolicyReject report) =
  ePutStr (displayText report)
  stageExit 1
judgedPolicy _ _ _ _ (PolicyAccept header (NoSample why)) =
  putStr (displayText (header ++ why))
judgedPolicy target given text fn (PolicyAccept header (Sample run))
  | envOr sampleRunEnv "" == target =
    currentEvalFile := target
    putStr (run ())
  -- The verdict is on stdout before the sample starts, so a sample that does
  -- not end cannot hide it.
  | otherwise =
    putStr (displayText header)
    flushStdout ()
    let policyText = match text
      Some read => ["\{samplePolicyEnv}=\{read}"]
      None => []
    let ended =
      runCommand
        "env"
        (["\{sampleRunEnv}=\{target}"]
          ++ policyText
          ++ [executablePath (), "check-policy"]
          ++ given
          ++ ["--fn", fn, target])
    putStr (displayText (sampleReport target fn ended))

-- `manifest` and `check-policy` load and analyze their target as `medaka check`
-- does, but for internal primitives, which the project's `allow-internal` does
-- not lift here (`heldTrust`): the multi-file loader (project root, sibling and stdlib
-- imports), `check`'s resolve diagnostics, then one elaboration of the graph
-- (`analyzeProgramReport`), refusing on any error `check` would report for it.  The
-- two verbs therefore read the entry's row from the same analysis, and a
-- manifest's claim is one `check-policy` can verify.
analyzeTarget : String -> String -> String -> <IO> Result String EntryAnalysis
analyzeTarget verb target fn =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let stdlibDir = root ++ "/stdlib"
  carryTargetProfile None stdlibDir target
  let roots = targetSearchRoots stdlibDir target
  -- An unreadable prelude or target is not an analysis result: exit here.
  let prelude = orExit (readPreludeSources stdlibDir)
  let tsrc = orExit (readKeptTarget verb target)
  match loadProgramFilesLocatedE (_ => None) target roots
    Err lerr => Err (loadFailureText stdlibDir tsrc target lerr)
    Ok modsWithPath => do
      linked <- linkedOf stdlibDir target
      analysis <- analyzeLoaded prelude target roots stdlibDir fn modsWithPath
      Ok ({ analysis | eaLinked = linked })

-- The C libraries the program at [target] is linked with: those of a native
-- build of it, and none under a profile of another backend, which links none.
-- The verbs that call this judge the project's profile and take no `--target`,
-- so under such a profile a note names what `build --target native` of the
-- same file would link, which the manifest does not show.
linkedOf : String -> String -> <IO> Result String (List ForeignLib)
linkedOf stdlibDir target = do
  linked <- linkedLibraries stdlibDir target
  match !selectedProfile
    Some profile if profileBackend profile /= BackendLlvm =>
      let _ = match linked
        [] => ()
        _ =>
          ePutStrLn
            (displayText
              "note: judged for this project's profile `\{profileName profile}`, which links no C library; a native build of it (`medaka build --target native`) is linked with \{joinWith ", " (map nativeOnly linked)}, and this verdict does not cover that binary")
      Ok []
    _ => Ok linked

nativeOnly : ForeignLib -> String
nativeOnly lib = "`\{lib.flName}` (\{lib.flManifest}:\{intToString lib.flLine})"

-- The drive's inputs for the entry `fn`.  `main` is the binding `run` and a
-- built binary execute, so its manifest is asked for as they judge it: a `main`
-- that is a value other than `Unit` is printed, and the print is charged.
entryInputs : String -> List (String, List Decl) -> DriveInputs -> DriveInputs
entryInputs "main" modsD inputs =
  executedMainInputs
    inputs
    EntryKey { moduleId = "async", binding = "runMain" }
    modsD
entryInputs _ _ inputs = inputs

-- One front-end run (`frontEnd`) whose drive is the elaboration the verb reads.
-- A graph resolve rejects is refused with its resolve errors and not driven;
-- past resolve, the gate is `run`'s: the per-module diagnostics of the one elaboration, rendered located
-- against each module's own file, then anything only the graph-end drain saw.
analyzeLoaded : PreludeInputs ->
  String ->
  List String ->
  String ->
  String ->
  List (String, String, List Decl) ->
  <IO> Result String EntryAnalysis
analyzeLoaded prelude target roots stdlibDir fn modsWithPath =
  let rsrc = prelude.pnRuntimeSrc
  let csrc = prelude.pnCoreSrc
  let mods = map dropPathTriple modsWithPath
  let pathMap = map modIdToPath modsWithPath
  -- A sample run that fails names the file of the module it failed in.
  modulePathMap := pathMap
  let (trusted, classes) = heldTrust target roots stdlibDir mods
  let (flatStdlib, ownedStdlib) = stdlibOwnership target roots stdlibDir mods
  -- The runtime prelude is desugared (and its ordinals minted) before the core's.
  let _ = desugaredPrelude rsrc
  let coreD = desugaredPrelude csrc
  let modsD = map ((mid, ds) => (mid, desugarIn mid ds)) mods
  takeShippedPrelude unstaged prelude
  let front =
    frontEnd
      (stdlibExportsReader roots)
      (d =>
        analyzeProgramReport
          d.fdInputs
          (valueMainCandidate coreD modsD)
          None
          d.fdResolved)
      FrontInput {
        fiInputs = entryInputs
          fn
          modsD
          { driveInputsFor !selectedProfile flatStdlib ownedStdlib |
            diSibling = siblingPairsOf roots modsWithPath,
            diManifestRequests = [EntryOverPrelude fn HostInvocation],
            diPreludeKey = Some (preludeGeneration rsrc csrc),
          },
        fiAllowInternal = False,
        fiTrusted = trusted,
        fiClasses = classes,
        fiRuntimeSrc = rsrc,
        fiCoreSrc = csrc,
        fiPolicy = NeverDriveRejected,
        fiProgram = FrontGraph modsWithPath modsD,
      }
  match front.foDriven
    None => Err (ppDiagBuckets front.foDiags)
    Some analysis =>
      let residual = analysis.eaElab.erResidual
      let errors = flatMap renderTripleErrors (map readDiagSrc front.foDiags)
      match joinedOrNone errors
        Some errText => Err errText
        None =>
          if isNone
            front.foReport.trChecked then match front.foReport.trResidual
            missing@(_ :: _) if all
              (p => tcCode (snd p) == TManifestEntry)
              missing => Err "no '\{fn}' entry found"
            _ => Err (residualOrGeneric pathMap target residual)
          else
            Ok analysis

-- ── manifest ─────────────────────────────────────────────────────────────────
-- Emit a module's verified capability
-- manifest as a TOML artifact.  Given a source file and an optional --fn name
-- (default "main"), typechecks the file, reads the named fn's inferred effect
-- row, and prints:
--
--   [package.capabilities]
--   Net = "idp.example.com/api"
--   Stdout = true
--
-- Every effect label is a host capability, so the whole verified row is emitted.
-- Labels sorted ascending (stable output).  Prefix-param → string TOML value;
-- ⊤/Unit param → boolean `true`.
--
-- The manifest is not embedded in a Wasm binary (see
-- compiler/tools/check_policy.mdk comment + EFFECTS-SEMANTICS.md §7).
manifestHelpText : String
manifestHelpText = stringConcat [
  "medaka manifest — Emit a module's verified capability manifest as TOML\n",
  "\n",
  "Usage:\n",
  "  medaka manifest <file.mdk> [--fn name]\n",
  "\n",
  "  --fn name  the function whose inferred effect row is emitted\n",
  "             (default: main)\n",
  "\n",
  "Prints a [package.capabilities] TOML block: one entry per effect label\n",
  "in the function's inferred effect row (a prefix-param becomes a string\n",
  "value; a Unit/top param becomes `true`).\n",
]

-- As in check-policy, `--fn=main` would otherwise become the filename.
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as the target
-- file; it is rejected as an unknown flag, like `--x`.
manifestArgSpec : ArgSpec
manifestArgSpec =
  withStrictDash
    (spec "manifest" [
      value ["--fn"] "NAME" "the function whose effect row is emitted",
    ])

runManifestCmd : List String -> <IO> Unit
runManifestCmd argv0 =
  let a = requireArgs manifestArgSpec argv0
  runManifestArgs
    (ManifestArgs (firstPositional a) (optDefault (lastValue "--fn" a) "main"))

-- `medaka manifest` loads and analyzes the target exactly as `medaka check`
-- does (`analyzeTarget`), refusing on anything `check` would refuse — an
-- ill-typed target or import, an unresolvable import, or a missing `--fn`
-- binding — all to STDERR at exit 1, nothing on stdout.
runManifestArgs : ManifestArgs -> <IO> Unit
runManifestArgs (ManifestArgs None _) =
  dieMsg "usage: medaka manifest <file.mdk> [--fn name]"
runManifestArgs (ManifestArgs (Some target) fn) =
  match analyzeTarget "manifest" target fn
    Err diags => dieMsg diags
    -- `main` is judged as `run` judges it: one it would refuse to start has no
    -- manifest to grant.
    Ok analysis =>
      let refused =
        if fn == "main" then
          mainEntryError analysis.eaTarget.tiEntryDecls
        else
          None
      match (refused, runManifest analysis fn)
        (Some d, _) => dieMsg (ppMainEntryError (readFileSafe target) target d)
        (None, Ok toml) =>
          putStr toml
          each
            (remark => ePutStrLn (displayText "note: \{remark}"))
            (linkedRemarks analysis.eaLinked)
          remarkManifest target toml
        (None, Err refusal) => dieMsg refusal

-- Prints what `manifestRemarks` says about the manifest [toml] of the program
-- at [target].  The manifest is the answer and stays alone on standard output;
-- a remark is for whoever reads it, and goes to standard error.
remarkManifest : String -> String -> <IO> Unit
remarkManifest target toml =
  let absolute = match currentDir ()
    Ok cwd => absoluteIn cwd
    Err _ => path => path
  each
    (remark => ePutStrLn "note: \{remark}")
    (manifestRemarks absolute (Some target) toml)

-- ── lint ──────────────────────────────────────────────────────────────────
-- Parse target file(s) and run lint rules over the raw pre-desugar AST.
-- Flags:
--   --fix                rewrite fixable findings in-place
--   --unsafe-fixes       with --fix: also apply the fixes marked Unsafe
--   --json               emit the {"files":[...]} structured-diagnostics
--                        envelope (same schema as `check --json`) instead of
--                        human text; --fix is ignored in this mode (#249,
--                        report-only — autofix is out of scope)
--   --cache              reuse per-file results for files whose CONTENT is
--                        unchanged (#395; opt-in, like ESLint's --cache).  See
--                        `lintCacheCtx` for the exact scope and the two ways it
--                        declines.  Output is byte-identical to a run without it
--                        — test/diff_compiler_lint_cache.sh is the gate.
--   --disable=r1,r2,...  suppress findings from the named rules
--   --only=r1,...        keep only findings from the named rules
--   --deny=r1,...        promote findings from the named rules to SevError
--   --baseline=<file>    promote a rule's findings in a file to SevError only
--                        when that file's count EXCEEDS its row in <file> (a
--                        per-(file, rule) count baseline, #2619).  A file with
--                        findings and no row is an error, not a pass.
--   --write-baseline=<f> regenerate <f> from this run instead of reporting;
--                        the ONLY sanctioned way to move a count
--   --exempt=<file>      drop the findings of each row's rules in that row's
--                        file before --deny and --baseline (a hand-written,
--                        reason-bearing table; see lint_baseline.mdk)
-- Target resolution:
--   ≥1 explicit file args   → lint each in order
--   single directory arg    → lint every .mdk under that dir, recursively (sorted)
--   no file arg             → find medaka.toml project root, lint every .mdk under it
--     (note: recursive — subdirectories are walked; dot-entries are skipped)
-- Exit 0 unless a SevError finding exists (only via --deny in v1 report mode).
-- Declaration order is the roster order, reproducing the old
-- `lintBoolFlags ++ lintValueFlags` rendering.
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as a target
-- path ("these targets do not exist"); it is rejected as an unknown flag.
lintArgSpec : ArgSpec
lintArgSpec =
  withStrictDash
    (spec "lint" [
      switch ["--fix"] "rewrite fixable findings in place",
      switch
        ["--unsafe-fixes"]
        "with --fix: also apply fixes that may change behaviour",
      switch ["--json"] "emit the structured-diagnostics envelope",
      switch ["--cache"] "reuse per-file results for unchanged files",
      value ["--disable"] "r1,r2,..." "suppress findings from the named rules",
      value ["--only"] "r1,..." "keep only findings from the named rules",
      value
        ["--deny"]
        "r1,..."
        "promote findings from the named rules to error",
      value
        ["--baseline"]
        "<file>"
        "error only where a file's per-rule count exceeds its row in <file>",
      value
        ["--write-baseline"]
        "<file>"
        "regenerate <file> from this run instead of reporting",
      value
        ["--exempt"]
        "<file>"
        "drop each listed file's findings of its listed rules",
      switch ["--list-rules"] "list every rule with its metadata",
      switch ["--markdown"] "with --list-rules: render docs/ops/LINT-RULES.md",
      value
        ["--scope"]
        "universal|internal"
        "with --list-rules: keep one scope",
      value
        ["--ratchet"]
        "gated|baselined"
        "with --list-rules: keep one ratchet",
      value ["--tier"] "file|cross" "with --list-rules: keep one rule tier",
      switch ["--names"] "with --list-rules: print only the rule names",
      value ["--explain"] "<rule>" "print a rule's summary and documentation",
      switch
        ["--internal"]
        "run the internal-scope rules on every target, manifest or not",
    ])

runLintCmd : List String -> <IO> Unit
runLintCmd argv0 =
  let a = requireArgs lintArgSpec argv0
  if flag "--list-rules" a then
    assertRegistryViewFlags "--list-rules" listRulesBannedFlags a
    runLintListRules a
  else if isSome (flagValue "--explain" a) then
    assertRegistryViewFlags "--explain" explainBannedFlags a
    runLintExplain a
  else
    assertNoListOnlyFlags a
    runLintTargets a

-- Flags that mean nothing to a registry view are rejected rather than accepted
-- and ignored.  `--json` is meaningful to `--list-rules` only, and `--markdown`
-- is the page renderer, so it takes no filter or format flag.
lintRunFlags : List String
lintRunFlags = [
  "--fix",
  "--unsafe-fixes",
  "--cache",
  "--internal",
  "--disable",
  "--only",
  "--deny",
  "--baseline",
  "--write-baseline",
  "--exempt",
]

listRulesBannedFlags : List String
listRulesBannedFlags = ["--explain"] ++ lintRunFlags

explainBannedFlags : List String
explainBannedFlags =
  [
      "--json",
      "--markdown",
      "--names",
      "--scope",
      "--ratchet",
      "--tier",
    ]
    ++ lintRunFlags

flagGiven : Args -> String -> Bool
flagGiven a n = flag n a || isSome (flagValue n a)

assertRegistryViewFlags : String -> List String -> Args -> <IO> Unit
assertRegistryViewFlags mode banned a =
  let bad = filter (flagGiven a) banned
  if not (isEmpty a.positionals) then
    dieMsg "medaka lint: \{mode} takes no target paths"
  else if not (isEmpty bad) then
    dieMsg "medaka lint: \{joinWith ", " bad} cannot be combined with \{mode}"
  else if mode == "--list-rules" && flag "--markdown" a then
    assertMarkdownTakesNoFilter a

assertMarkdownTakesNoFilter : Args -> <IO> Unit
assertMarkdownTakesNoFilter a =
  let bad =
    filter (flagGiven a) ["--json", "--names", "--scope", "--ratchet", "--tier"]
  if not (isEmpty bad) then
    dieMsg
      "medaka lint: \{joinWith ", " bad} cannot be combined with --markdown"

-- `--list-rules` and `--explain` print the registry and read no files; a
-- list-only filter given without `--list-rules` would otherwise be accepted
-- and ignored.
assertNoListOnlyFlags : Args -> <IO> Unit
assertNoListOnlyFlags a =
  if flag "--markdown" a
    || flag "--names" a
    || isSome (flagValue "--scope" a)
    || isSome (flagValue "--ratchet" a)
    || isSome (flagValue "--tier" a) then
    dieMsg
      "medaka lint: --markdown/--names/--scope/--ratchet/--tier require --list-rules"

runLintListRules : Args -> <IO> Unit
runLintListRules a =
  if flag "--markdown" a then
    putStr rulesPageMarkdown
  else
    let picked =
      selectRuleRows
        (flagValue "--scope" a)
        (flagValue "--ratchet" a)
        (flagValue "--tier" a)
    match picked
      Err msg => dieMsg "medaka lint: \{msg}"
      Ok rows =>
        if flag "--json" a then
          putStr (renderRuleRowsJson rows)
        else if flag "--names" a then
          putStr (renderRuleRowsNames rows)
        else
          putStr (renderRuleRowsText rows)

runLintExplain : Args -> <IO> Unit
runLintExplain a = match optDefault (flagValue "--explain" a) ""
  "" => dieMsg "medaka lint: --explain needs a rule name"
  name => match explainRule name
    Err msg => dieMsg "medaka lint: \{msg}"
    Ok text => putStrLn text

runLintTargets : Args -> <IO> Unit
runLintTargets a =
  -- C1: `parseLintFlagList` keys on the `--flag=` prefix (the spelling the
  -- pre-commit hook uses).  Rewriting the space form INTO that prefix instead
  -- leaves `--deny rule-x`'s `rule-x` behind as an ordinary
  -- lint TARGET with the flag applied to nothing.  `args.mdk` accepts BOTH
  -- spellings and hands back one value, so no rewrite is needed and the split
  -- goes straight through `splitLintNames` (the same splitter
  -- `parseLintFlagList` used, so the comma handling is unchanged, empty-string
  -- edge included).  `.githooks/pre-commit:164` uses `--deny=…` and
  -- `test/snapshot_bless.sh` uses the space form `--stages …`; both
  -- still land on the same names.
  -- An unknown `--`-shaped token must be rejected: skipping it would make
  -- `medaka lint --zzz ok.mdk` print nothing and exit 0, indistinguishable
  -- from a clean run.
  let disableNames = lintNamesOf "--disable" a
  let onlyNames = lintNamesOf "--only" a
  let denyNames = lintNamesOf "--deny" a
  assertLintRuleNames (disableNames ++ onlyNames ++ denyNames)
  let fixMode = flag "--fix" a
  assertUnsafeFixesNeedFix a
  let jsonMode = flag "--json" a
  let baselineArg = flagValue "--baseline" a
  let writeBaselineArg = flagValue "--write-baseline" a
  assertBaselineFlagsCoherent baselineArg writeBaselineArg fixMode
  let exemptArg = flagValue "--exempt" a
  let fileArgs = a.positionals
  assertLintTargetsExist fileArgs
  let files = resolveLintTargets fileArgs
  -- C3 (docs/ops/CLI-CONFORMANCE.md §3): `lint`'s empty-target cell was the
  -- worst of the three — it printed NOTHING and exited 0, so a directory that
  -- resolved to no .mdk files was byte-indistinguishable from a clean lint of a
  -- real corpus.  Converge on the one pair every verb uses: (stderr, 1).  This
  -- sits BEFORE the `--json` branch deliberately: a machine consumer must learn
  -- that its target set was empty too, and an error on stderr leaves stdout's
  -- one-JSON-document rule intact (C4).
  assertLintTargetsNonEmpty files
  assertInternalRulesReachable
    (flag "--internal" a)
    (onlyNames ++ denyNames)
    files
  -- The declaration index the rules query: the stdlib's rows, and the
  -- project's too when a project rule is active.  Built at most ONCE per
  -- `medaka lint` invocation and threaded down — a rule's `check` is pure, and
  -- rebuilding it per target file would re-read every shard once per file.
  -- `indexForRun` builds it from the needs of the rules that survive
  -- `--only`/`--disable`, and it self-disables to empty when the stdlib cannot
  -- be read.  `--cache` builds for the whole roster: it persists
  -- the entry's full-roster findings past this process's flag choices
  -- (under `--cache` the entry is computed with `allRules`, unfiltered), so an entry
  -- computed from a degraded index would silently omit a rule's findings for
  -- every later `--cache` read.
  let indexResult = indexForRun (flag "--cache" a) onlyNames disableNames files
  match indexResult
    Err faults =>
      if jsonMode then
        putStr
          (cjAllToJson
            (map
              ((StdlibIndexError { path, source, diagnostic }) =>
                (path, source, [diagnostic]))
              faults))
      else
        each
          ((StdlibIndexError { path, source, diagnostic }) =>
            ePutStrLn (lintIndexErrorText source path diagnostic))
          faults
      stageExit 1
    Ok stdlibIdx =>
      runLintWithIndex
        stdlibIdx
        a
        disableNames
        onlyNames
        denyNames
        fixMode
        jsonMode
        baselineArg
        writeBaselineArg
        exemptArg
        files

-- A package fault found for the linted paths prints as `medaka check` prints it.
lintIndexErrorText : String -> String -> Diag -> String
lintIndexErrorText source path d = ppDiagOrBare (ppDiagCliSrc source path) d

runLintWithIndex : StdlibIndex ->
  Args ->
  List String ->
  List String ->
  List String ->
  Bool ->
  Bool ->
  Option String ->
  Option String ->
  Option String ->
  List String ->
  <IO> Unit
runLintWithIndex stdlibIdx a disableNames onlyNames denyNames fixMode jsonMode baselineArg writeBaselineArg exemptArg files =
  -- The baseline keys on paths relative to the process's working directory (see
  -- lint_baseline.mdk's header), so the anchor is resolved once, here, and
  -- handed down alongside the parsed rows.
  let cwd = canonicalOrSelf "."
  let baseCtx = loadLintBaselineCtx cwd baselineArg
  let exempt = loadLintExempt cwd exemptArg
  let internalFlag = flag "--internal" a
  if isSome writeBaselineArg then
    runLintWriteBaselineCmd
      stdlibIdx
      internalFlag
      exempt
      disableNames
      onlyNames
      denyNames
      cwd
      (optDefault writeBaselineArg "")
      files
  else if jsonMode then
    runLintJsonCmd
      stdlibIdx
      internalFlag
      exempt
      disableNames
      onlyNames
      denyNames
      baseCtx
      files
  else
    let multiFile = match files
      _ :: _ :: _ => True
      _ => False
    let cacheCtx = lintCacheCtx (flag "--cache" a) fixMode
    let run = LintRun {
      lrInternal = internalFlag,
      lrExempt = exempt,
      lrFix = fixMode,
      lrUnsafe = flag "--unsafe-fixes" a,
      lrMulti = multiFile,
    }
    let (perFileErr, entries) =
      lintFilesGo
        stdlibIdx
        run
        disableNames
        onlyNames
        denyNames
        baseCtx
        cacheCtx
        files
        False
    -- Project rules only run in the multi-file REPORT path; a single target or
    -- --fix produces nothing (need ≥2 files), keeping single-file output identical.
    let crossErr =
      if multiFile && not fixMode then
        runProjectReport
          stdlibIdx
          internalFlag
          exempt
          disableNames
          onlyNames
          denyNames
          entries
      else
        False
    -- Persist AFTER reporting: the cache is an optimisation, so a failure to
    -- write one must never change what a run says or whether it exits 0.
    let _ = match cacheCtx
      Some (cacheDir, stamp) => storeEntries cacheDir stamp entries
      None => ()
    if perFileErr || crossErr then stageExit 1

-- ── the lint baseline (#2619) ────────────────────────────────────────────────
--
-- `--baseline` is the third promotion channel after `--deny` and inline
-- directives, and the only one whose answer depends on HOW MANY findings a file
-- has: a rule the tree cannot yet be clean of is still enforceable if its
-- per-file count may only fall.  Everything the decision needs lives in
-- tools/lint_baseline.mdk; this layer resolves the flags, reads the file, and
-- puts the "which count moved" line on stderr next to the promoted findings.

-- The three flags name incompatible jobs — reading a baseline, rewriting one,
-- and rewriting source — and `--fix`'s path never consulted `--baseline` at
-- all (S3-2): it applied every fixable finding regardless of what the
-- baseline would have allowed to pass, so `--fix --baseline=<f>` silently
-- promoted nothing while still exiting 0. Reject every pairing rather than
-- silently letting one win or fixing past what the baseline permits.
assertBaselineFlagsCoherent : Option String ->
  Option String ->
  Bool ->
  <IO> Unit
assertBaselineFlagsCoherent baselineArg writeArg fixMode
  | isSome baselineArg && isSome writeArg =
    dieMsg "medaka lint: --baseline and --write-baseline are mutually exclusive"
  | isSome writeArg && fixMode =
    dieMsg "medaka lint: --write-baseline cannot be combined with --fix"
  | isSome baselineArg && fixMode =
    dieMsg "medaka lint: --baseline cannot be combined with --fix"
  | otherwise = ()

-- `--unsafe-fixes` widens what `--fix` applies; alone it would be accepted and
-- do nothing, which reads as a clean run.
assertUnsafeFixesNeedFix : Args -> <IO> Unit
assertUnsafeFixesNeedFix a =
  if flag "--unsafe-fixes" a && not (flag "--fix" a) then
    dieMsg "medaka lint: --unsafe-fixes requires --fix"

-- An unreadable or malformed baseline is fatal, never an empty one: a baseline
-- that answers "no rows, so nothing exceeds" reports green for every file in the
-- tree (lint_baseline.mdk's invariant).
loadLintBaselineCtx : String ->
  Option String ->
  <IO> Option (String, LintBaseline)
loadLintBaselineCtx _ None = None
loadLintBaselineCtx cwd (Some path) = match readLintBaseline path
  Err msg =>
    dieMsg "medaka lint: \{msg}"
    None
  Ok base => Some (cwd, base)

-- Same rule for the exemption table: a table that cannot be read or has a row
-- it cannot justify ends the run, rather than exempting nothing.
loadLintExempt : String -> Option String -> <IO> LintExempt
loadLintExempt _ None = noExempt
loadLintExempt cwd (Some path) = match readLintExempt allRuleNames cwd path
  Err msg =>
    dieMsg "medaka lint: \{msg}"
    noExempt
  Ok table => table

-- `--write-baseline`: regenerate the file from THIS run rather than reporting
-- against it.  Counts are read off the same per-file diagnostic triples the
-- `--json` surface emits, so what gets pinned is exactly what a report would
-- have found — a baseline can never be written from a different derivation than
-- the one that checks it.
runLintWriteBaselineCmd : StdlibIndex ->
  Bool ->
  LintExempt ->
  List String ->
  List String ->
  List String ->
  String ->
  String ->
  List String ->
  <IO> Unit
runLintWriteBaselineCmd idx internalFlag exempt disableNames onlyNames denyNames cwd out files =
  let triples =
    lintFilesToDiagTriples
      idx
      internalFlag
      exempt
      disableNames
      onlyNames
      denyNames
      None
      files
  let parseFailures = flatMap lintBaselineParseFailures triples
  if listLen parseFailures > 0 then
    emitWarningLines parseFailures
    stageExit 1
  else
    let perFile = map (t => baselineFileCodes cwd t) triples
    match writeFile out (renderLintBaseline perFile)
      Err msg =>
        dieMsg "medaka lint: cannot write `\{out}`: \{hostTextAt out msg}"
      Ok _ =>
        ePutStrLn
          "medaka lint: wrote \{out} from \{intToString (listLen files)} file(s)"

lintBaselineParseFailures : (String, String, List Diag) -> List String
lintBaselineParseFailures (path, src, diags) =
  map (ppDiagCliSrc src path) (filter isLintParseDiagnostic diags)

isLintParseDiagnostic : Diag -> Bool
isLintParseDiagnostic (Diag _ code _ _ _ _) = diagIdIsSyntax code

-- #1173 rejected the SPACE form of `--disable`/`--only`/`--deny` outright,
-- because a target scan that skips any `--`-prefixed token without
-- consuming a following value leaves `rule-name` behind after `--deny rule-name`
-- as an ordinary lint TARGET with the flag applied to nothing and no
-- diagnostic saying so.  CLI-CONFORMANCE.md C1 supersedes that ruling: BOTH
-- spellings are accepted by every value-taking flag of every verb, and
-- `lintArgSpec` declares all three as value-taking, so neither spelling can
-- leave a value behind as a target.  #1173's actual harm — the silent drop —
-- is what C1 forbids; the one-spelling rule was only ever the cheap way to
-- prevent it.
--
-- The comma split is `splitLintNames`, the SAME splitter `parseLintFlagList`
-- applied to the text after `--flag=`, so `--disable=` (empty value) still
-- yields `[""]` and is still rejected by name — unchanged, deliberately.
lintNamesOf : String -> Args -> List String
lintNamesOf nm a = match flagValue nm a
  None => []
  Some v => splitLintNames v

-- §5f: an unknown rule name in `--only=`/`--disable=`/`--deny=` would otherwise be
-- accepted silently.  `--only=rule-nosuchrule` then matched NO rule, filtered
-- every finding away, and exited 0 — a typo that reads exactly like a clean
-- file.  Name the offender and the known set, same shape as an unknown flag.
assertLintRuleNames : List String -> <IO> Unit
assertLintRuleNames names =
  let bad = filterList (n => not (contains n allRuleNames)) names
  if isEmpty bad then
    ()
  else
    ePutStrLn
      "medaka lint: unknown rule \{joinWith ", " bad} (known: \{joinWith ", " allRuleNames})"
    stageExit 1

assertInternalRulesReachable : Bool -> List String -> List String -> <IO> Unit
assertInternalRulesReachable internalFlag names files =
  match inactiveInternalRuleUse internalFlag names files
    Some msg => dieMsg "medaka lint: \{msg}"
    None => ()

-- C3's "found nothing is a failure" arm for `lint`, mirroring `fmt`'s and
-- `codemod`'s wording exactly so the three verbs answer the empty case with one
-- message as well as one (stream, code) pair.  Distinct from
-- `assertLintTargetsExist`, which rejects a target that does not exist at all:
-- this one fires when every named target DID exist and simply held no `.mdk`.
assertLintTargetsNonEmpty : List String -> <IO> Unit
assertLintTargetsNonEmpty (_ :: _) = ()
assertLintTargetsNonEmpty [] = dieMsg "medaka lint: no .mdk files found"

assertLintTargetsExist : List String -> <IO> Unit
assertLintTargetsExist [] = ()
assertLintTargetsExist targets =
  let missing = filter (t => not (lintTargetExists t)) targets
  if isEmpty missing then
    ()
  else
    ePutStrLn "medaka lint: these targets do not exist:"
    dieMsg (joinNl (map (m => "  \{m}") missing))

-- ── snapshot ──────────────────────────────────────────────────────────────
-- `medaka snapshot [--check | --new | --bless] [--out <dir>] [--isolate] <paths...>`
--
-- Directory targets are expanded by the SAME `expandLintTarget`/`collectMdkFiles`
-- pair `medaka lint` and `medaka fmt` already use — dir-vs-file discrimination,
-- dotfile skipping and recursion all live in one place.
--
-- `--worker` is INTERNAL: the supervisor re-spawns this same binary with it (that is
-- the whole crash-resume mechanism, see tools/snapshot.mdk).  `--isolate` forces one
-- process per fixture and is a DEBUG aid only — the steady-state answer to a known
-- crasher is `isolate=true` in its `# META`.
--
-- The three modes are mutually exclusive and one is REQUIRED (an unqualified `medaka
-- snapshot <paths>` exits): "what do you want me to do with these files" has no safe
-- default when one of the answers is "rewrite the expectations".
--
--   --check  compare; write nothing.                                    (the gate)
--   --new    create a MISSING snapshot; never touch an existing one.
--   --bless  rewrite an EXISTING snapshot; never create one; and REFUSE outright if any
--            differing section carries diagnostic prose.  The three locks are argued in
--            tools/snapshot.mdk's header block; the SCOPE lock is enforced right here.
--
-- SCOPE (lock 1).  `--bless` requires explicit targets, and `assertBlessIsScoped` below
-- is the enforcement.  Yes, `files == []` already exits on the usage line — but that is
-- an accident of "no targets means nothing to do", and a later refactor that gave the
-- command a default corpus would silently turn `medaka snapshot --bless` into
-- bless-the-world.  Naming what you approve is the ONLY friction that survives with no CI in the loop, so it gets
-- its own guard with its own reason attached, not a side effect of another check.
--
-- Targets are FIXTURES (`.mdk`), never snapshot `.md` files — in either direction, for
-- every mode.  `--out` flattens fixtures from five different roots into one snapshot
-- dir by basename, so the `.md` -> fixture map is not invertible and a `.md` target
-- could not be resolved back to the source it must re-render.
--
-- A snapshot target that does not exist is a HARNESS error, not a fixture outcome.
--
-- Without this guard, an unreadable path was RENDERED as a snapshot whose entire
-- body was `# CRASH: cannot read fixture` — and `--check` then compared that section
-- against itself, matched, and reported PASS. Forever. So a typo'd path, or a
-- DELETED fixture, silently became a permanently-passing snapshot that tested
-- nothing.
--
-- That is exactly the silent-green bug class this whole harness was built to
-- REPLACE (see TESTING-DESIGN.md §2.3: a missing oracle exiting 2 = SKIP let
-- a fresh clone run zero tests and print "0 failed"). Never let "I could not read
-- it" become an expected output. Fail loudly, up front.
assertSnapshotTargetsExist : List String -> <IO> Unit
assertSnapshotTargetsExist files =
  let missing = filter (f => not (fileExists f)) files
  if isEmpty missing then
    ()
  else
    ePutStrLn "medaka snapshot: these targets do not exist:"
    dieMsg (joinNl (map (m => "  \{m}") missing))

-- Lock 1, on its own, with its own message.  A `--bless` naming nothing is refused BEFORE
-- target expansion, so the refusal cannot be confused with "your glob matched no files".
assertBlessIsScoped : Bool -> List String -> <IO> Unit
assertBlessIsScoped blessOn targets =
  if not blessOn || not (isEmpty targets) then
    ()
  else
    ePutStrLn
      "medaka snapshot: --bless requires explicit targets; there is no whole-suite bless"
    ePutStrLn "  name what you are approving, such as:"
    ePutStrLn
      "    medaka snapshot --bless --out test/snapshots/compiler compiler/frontend/lexer.mdk"
    ePutStrLn
      "  or, family-aware: sh test/snapshot_bless.sh --bless compiler/frontend/lexer.mdk"
    stageExit 1

snapshotHelpText : String
snapshotHelpText = stringConcat [
  "medaka snapshot — Per-stage snapshot tests\n", "\n", "Usage:\n",
  "  medaka snapshot [--check | --new | --bless] <paths...>\n",
  "                  [--out <dir>] [--stages <a,b,...>] [--isolate]\n", "\n",
  "One mode is REQUIRED, and the three are mutually exclusive:\n",
  "  --check   compare against the existing snapshot; write nothing\n",
  "  --new     create a MISSING snapshot; never touch an existing one\n",
  "  --bless   rewrite an EXISTING snapshot; never create one; requires\n",
  "            explicit targets (no whole-suite bless)\n", "\n",
  "  --out <dir>       snapshot directory (default derived from MEDAKA_ROOT)\n",
  "  --root <dir>      compiler/stdlib root, overriding MEDAKA_ROOT\n",
  "  --stages a,b,...  restrict to the named stages (default: every stage)\n",
  "  --isolate         run one process per fixture (debug aid for a crasher)\n",
  "\n",
  "  --worker          INTERNAL, not for direct use: the supervisor re-spawns\n",
  "                    this binary with --worker to render one batch in a child\n",
  "                    process, so a fixture that crashes the renderer does not\n",
  "                    take the run down. Documented because the verb parses it\n",
  "                    (an undocumented arm is a lie by omission), not because\n",
  "                    you should type it.\n", "\n",
  "A path may be a file or directory (recursively expanded).\n"
]

-- `--worker` is INTERNAL (the supervisor re-spawns this binary with it) but it
-- is still a flag this verb parses, so it belongs in the known set — omitting
-- it would make the crash-resume mechanism reject itself.
-- Declaration order is the roster order, reproducing the old
-- `snapshotBoolFlags ++ snapshotValueFlags` rendering.  `--worker` is marked
-- `internal`: it is a flag this verb genuinely parses (so it must stay in the
-- roster — omitting it would make the crash-resume mechanism reject itself)
-- but it is not for direct use.
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as a target
-- path ("these targets do not exist"); it is rejected as an unknown flag.
snapshotArgSpec : ArgSpec
snapshotArgSpec =
  withStrictDash
    (spec "snapshot" [
      switch ["--check"] "compare against the existing snapshot; write nothing",
      switch ["--new"] "create a MISSING snapshot; never touch an existing one",
      switch
        ["--bless"]
        "rewrite an EXISTING snapshot; requires explicit targets",
      switch ["--isolate"] "run one process per fixture",
      internal
        (switch ["--worker"] "INTERNAL: render one batch in a child process"),
      value ["--out"] "DIR" "snapshot directory",
      value ["--root"] "DIR" "compiler/stdlib root, overriding MEDAKA_ROOT",
      value ["--stages"] "a,b,..." "restrict to the named stages",
    ])

runSnapshotCmd : List String -> <IO> Unit
runSnapshotCmd argv0 =
  -- Both `--stages=parse` and `--stages parse` must take effect (dropping the
  -- `=` form would render every stage and say nothing), and an unrecognized
  -- `--`-shaped token must be rejected (otherwise it is swallowed by the
  -- mode-missing usage line or, WITH a mode present, dropped without a word).
  let a = requireArgs snapshotArgSpec argv0
  let root = match flagValue "--root" a
    Some r => r
    None => envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let sel = snapshotStages a
  let targets = a.positionals
  assertBlessIsScoped (flag "--bless" a) targets
  let files = flatMap expandLintTarget targets
  assertSnapshotTargetsExist files
  if isEmpty files then
    ePutStrLn
      "usage: medaka snapshot [--check|--new|--bless] [--out <dir>] [--stages <a,b,…>] <paths...>"
    stageExit 1
  else if flag "--worker" a then
    runSnapshotWorker root sel files
  else match snapshotMode a
    None =>
      ePutStrLn
        "medaka snapshot: pass --check, --new or --bless; exactly one mode is required"
      stageExit 1
    Some mode =>
      let ok =
        runSnapshotSupervisor
          root
          mode
          (flag "--isolate" a)
          (flagValue "--out" a)
          sel
          files
      if ok then () else stageExit 1

-- Exactly one mode, and it is mandatory.  Two modes at once is a hard error rather than
-- a precedence rule: `--check --bless` is a person who does not know which one they
-- meant, and guessing for them is how a verify run turns into a rewrite run.
snapshotMode : Args -> <IO> Option SnapMode
snapshotMode a =
  let modes = filterList (f => flag f a) ["--check", "--new", "--bless"]
  match modes
    ["--check"] => Some SnapCheck
    ["--new"] => Some SnapNew
    ["--bless"] => Some SnapBless
    [] => None
    many =>
      ePutStrLn
        "medaka snapshot: \{joinWith " " many} are mutually exclusive; pass one"
      stageExit 1
      None

-- `--stages parse,desugar,mark` restricts which sections a fixture renders (see
-- tools/snapshot.mdk).  Absent == every stage.  A typo'd stage name EXITS rather than
-- being dropped: silently rendering fewer sections than asked for would report a clean
-- pass over a stage that never ran.
snapshotStages : Args -> <IO> List String
snapshotStages a = match flagValue "--stages" a
  None => []
  Some spec => match parseStages spec
    Ok names => names
    Err msg =>
      ePutStrLn "medaka snapshot: \{msg}"
      stageExit 1
      []

-- `Args.positionals` is exactly the non-flag args minus every value-taking
-- flag's VALUE, and `flagValue` reads the first occurrence.

-- ── repl ──────────────────────────────────────────────────────────────────
-- Read MEDAKA_ROOT/stdlib/{runtime,core}.mdk, init the session, then run the
-- interactive REPL loop.
--
-- Usage text for `medaka repl --help` / `-h` — mirrors lspUsageLine's shape
-- (#321), adapted to describe the interactive session instead of a stdio
-- protocol server.
-- `repl` takes one flag and no positional argument.
replArgSpec : ArgSpec
replArgSpec = spec "repl" [
  oneOf ["--engine"] ["eval", "vm"] "evaluation engine (default: vm)",
]

replUsageLine : String
replUsageLine = stringConcat [
  "medaka repl — Start the interactive REPL\n", "\n", "Usage:\n",
  "  medaka repl     Start an interactive session that reads expressions\n",
  "                 from stdin, evaluates them, and prints results until\n",
  "                 stdin closes (EOF) or you enter :quit.\n", "\n",
  "Options:\n", "  --engine eval|vm   evaluation engine (default: vm)\n"
]

-- The working directory's project, judged before the prompt: a fault stops
-- the start as `check` words it, and the bit says whether the session may
-- reference internal-only externs (`judgeReplProject`).
judgeReplCwd : String -> <IO> EntryTrust
judgeReplCwd stdlibDir = orExit (judgeReplProject stdlibDir)

-- #657: discarding argv (`runReplCmd _ = ...`) lets `--help`/`-h`/any
-- bogus arg fall silently into the interactive read loop — which blocks on
-- stdin forever if stdin is an open terminal, the same shape as the bug
-- fixed in runLspCmd, runMcpCmd, and runNewCmd (`tools/new_cmd.mdk`). Blocking
-- on stdin with NO args is correct (that's the actual REPL); only an
-- explicit/unknown arg needs handling before the loop starts.
runReplCmd : List String -> <IO> Unit
runReplCmd ("--help" :: _) =
  putStrLn replUsageLine
  stageExit 0
runReplCmd ("-h" :: _) =
  putStrLn replUsageLine
  stageExit 0
runReplCmd argv =
  let a = requireArgs replArgSpec argv
  match a.positionals
    [] => startRepl (lastValue "--engine" a /= Some "eval")
    stray :: _ =>
      ePutStrLn (unknownFlagMessage replArgSpec stray)
      dieMsg replUsageLine

-- The prompt over a VM session of the linked standard library when [session],
-- else over the tree evaluator, which re-runs the accumulated declarations for
-- each input.
startRepl : Bool -> <IO> Unit
startRepl session =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let trusted = judgeReplCwd (root ++ "/stdlib")
  let r = do
    prelude <- readPreludeSources (root ++ "/stdlib")
    -- S-1/#2234 (F-converge): content-keyed prelude memo, same as every other
    -- verb's route; consumed live by `initSession` below.
    let runtimeDecls = desugaredPrelude prelude.pnRuntimeSrc
    let preludeDecls = desugaredPrelude prelude.pnCoreSrc
    let _ = initSession (root ++ "/stdlib") runtimeDecls preludeDecls trusted
    let _ = takeShippedPrelude unstaged prelude
    if session then do
      host <- openHost (root ++ "/stdlib") prelude trusted
      opened <- newSession host
      Ok (sessionLoop host opened)
    else
      Ok (replLoop ())
  match r
    Err msg => dieMsg msg
    Ok v => v

-- ── lsp ───────────────────────────────────────────────────────────────────
-- Read MEDAKA_ROOT/stdlib/{runtime,core}.mdk, then run the JSON-RPC-over-stdio
-- loop (initialize handshake + publishDiagnostics on didOpen/didChange).
--
-- Usage text for `medaka lsp --help` / `-h` — mirrors mcpUsageLine's one-line
-- description plus the stdio-blocking reminder, adapted for the Language
-- Server Protocol. A plain String (not a function) so it can be printed to
-- either stdout (help) or stderr (error).
-- `lsp` takes no flags either; same shape as `replArgSpec`.
lspArgSpec : ArgSpec
lspArgSpec = spec "lsp" []

lspUsageLine : String
lspUsageLine = stringConcat [
  "medaka lsp — Run the Language Server Protocol server over stdio\n", "\n",
  "Usage:\n",
  "  medaka lsp     Start the server; it reads JSON-RPC requests from stdin\n",
  "                 and writes responses to stdout until stdin closes (EOF).\n",
  "                 This is the normal, correct behavior for an LSP stdio\n",
  "                 server — it is not supposed to be interactive.\n"
]

-- #321: discarding argv (`runLspCmd _ = ...`) lets `--help`/`-h`/any
-- bogus arg fall silently into the JSON-RPC read loop — which blocks on stdin
-- forever if stdin is an open terminal. Blocking on stdin with NO args is
-- correct (that's the actual protocol); only an explicit/unknown arg needs
-- handling before the server starts. Structurally mirrors runMcpCmd (#299,
-- same file) since lsp — like mcp — takes no positional arguments in normal
-- use; the rejection wording is the shared C2 one (`unknownFlagMessage`), as
-- `runNewCmd` (`tools/new_cmd.mdk`) is too.
runLspCmd : List String -> <IO> Unit
runLspCmd [] = runLspServerFromEnv ()
runLspCmd ("--help" :: _) =
  putStrLn lspUsageLine
  stageExit 0
runLspCmd ("-h" :: _) =
  putStrLn lspUsageLine
  stageExit 0
runLspCmd (bad :: _) =
  -- C2: `lsp` takes no flags either.
  ePutStrLn (unknownFlagMessage lspArgSpec bad)
  dieMsg lspUsageLine

runLspServerFromEnv : Unit -> <IO> Unit
runLspServerFromEnv _ =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let stdlibDir = root ++ "/stdlib"
  let r = do
    prelude <- readPreludeSources stdlibDir
    let _ = loadCheckPrelude prelude
    Ok
      (runServer prelude.pnRuntimeSrc prelude.pnCoreSrc stdlibDir medakaVersion)
  match r
    Err msg => dieMsg msg
    Ok v => v

-- `mcp` takes no flags; same shape as `lspArgSpec`.
mcpArgSpec : ArgSpec
mcpArgSpec = spec "mcp" []

-- Usage text for `medaka mcp --help` / `-h`: the one-line description the
-- top-level help gives mcp, plus the reminder that it's a stdio server (so a
-- reader knows why it blocks).
mcpUsageLine : String
mcpUsageLine = stringConcat [
  "medaka mcp — Run the MCP server over stdio (JSON-RPC for agents)\n", "\n",
  "Usage:\n",
  "  medaka mcp     Start the server; it reads JSON-RPC requests from stdin\n",
  "                 and writes responses to stdout until stdin closes (EOF).\n",
  "                 This is the normal, correct behavior for an MCP stdio\n",
  "                 server — it is not supposed to be interactive.\n"
]

-- `medaka mcp`: the MCP (Model Context Protocol) stdio server.  Mirrors
-- runLspCmd exactly — load MEDAKA_ROOT/stdlib/{runtime,core}.mdk and hand the
-- prelude sources to the tools.mcp entry point (they're threaded through so the
-- tools added by later issues can run the compiler pipeline).  Same `<IO>`
-- effect row as runLspCmd (the `Mut`/`Panic` class the issue cited was cut
-- 2026-07-14 — effects are capabilities only).
--
-- #299: discarding argv (`runMcpCmd _ = ...`) lets `--help`/`-h`/any
-- bogus arg fall silently into the JSON-RPC read loop — which blocks on stdin
-- forever if stdin is an open terminal. Blocking on stdin with NO args is
-- correct (that's the actual protocol); only an explicit/unknown arg needs
-- handling before the server starts.
runMcpCmd : List String -> <IO> Unit
runMcpCmd [] = runMcpServerFromEnv ()
runMcpCmd ("--help" :: _) =
  putStrLn mcpUsageLine
  stageExit 0
runMcpCmd ("-h" :: _) =
  putStrLn mcpUsageLine
  stageExit 0
runMcpCmd (bad :: _) =
  -- C2: `mcp` takes no flags either.
  ePutStrLn (unknownFlagMessage mcpArgSpec bad)
  dieMsg mcpUsageLine

runMcpServerFromEnv : Unit -> <IO> Unit
runMcpServerFromEnv _ =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let stdlibDir = root ++ "/stdlib"
  let r = do
    prelude <- readPreludeSources stdlibDir
    let _ = loadCheckPrelude prelude
    Ok
      (runMcpServer
        prelude.pnRuntimeSrc
        prelude.pnCoreSrc
        stdlibDir
        buildSources
        medakaVersion)
  match r
    Err msg => dieMsg msg
    Ok v => v
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "run_cmd") ((mem "runRunCmd" false) (mem "runHelpText" false) (mem "runVmProbeCmd" false) (mem "readPolicyFile" false) (mem "remarkJudged" false))))
(DUse false (UseGroup ("tools" "emitter_cmd") ((mem "runEmitter" false))))
(DUse false (UseGroup ("driver" "version") ((mem "medakaVersion" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "reportTrees" false) (mem "reportDecls" false) (mem "takeShippedPrelude" false) (mem "flushStaleNoticeProse" false) (mem "dieMsg" false) (mem "orExit" false) (mem "emitWarningLines" false) (mem "locatedProjectDiags" false))))
(DUse false (UseGroup ("tools" "run_args") ((mem "runFlagGiven" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestSelector" true) (mem "InvocationProtocol" true))))
(DUse false (UseGroup ("tools" "check") ((mem "checkModulesReport" false))))
(DUse false (UseGroup ("tools" "snapshot") ((mem "runSnapshotWorker" false) (mem "runSnapshotSupervisor" false) (mem "parseStages" false) (mem "SnapMode" true))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false) (mem "FmtMode" true))))
(DUse false (UseGroup ("tools" "gate_cmd") ((mem "gateHelpText" false) (mem "runGateCmd" false))))
(DUse false (UseGroup ("tools" "interface_cmd") ((mem "interfaceHelpText" false) (mem "runInterfaceCmd" false))))
(DUse false (UseGroup ("tools" "new_cmd") ((mem "runNewCmd" false))))
(DUse false (UseGroup ("tools" "fetch_cmd") ((mem "runFetch" false) (mem "fetchHelpText" false) (mem "fetchArgSpec" false))))
(DUse false (UseGroup ("tools" "add_cmd") ((mem "runAdd" false) (mem "addHelpText" false) (mem "addArgSpec" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "BuildTarget" true) (mem "BuildPaths" true) (mem "BuildOptions" true) (mem "defaultBuildOptions" false) (mem "ppBuildReport" false) (mem "runBuild" false) (mem "emitRtObj" false) (mem "emitPreludeObj" false) (mem "defaultMedakaRoot" false) (mem "readPreludeSources" false) (mem "linkedLibraries" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "PreludeInputs" true) (mem "SideFile" true) (mem "staleLine" false) (mem "shippedInputs" false) (mem "checkPreludeElab" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false) (mem "seedCheckedLibraries" false) (mem "seedNamedLibraries" false) (mem "stdlibModuleParser" false) (mem "stdlibPartParser" false) (mem "servedFromHeads" false) (mem "readAsLoaded" false) (mem "noticeOnce" false) (mem "newPartLoad" false) (mem "loadAfter" false) (mem "PartLoad" true) (mem "servedHeadsUnlessProfile" false) (mem "partialPaths" false) (mem "noStoredHeads" false) (mem "headedAmong" false) (mem "headsBefore" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "SyntaxPart" true))))
(DUse false (UseGroup ("driver" "module_store") ((mem "ModuleStore" true) (mem "CheckPending" true) (mem "checkMadeBy" false) (mem "checkStoreOfEnv" false) (mem "seedCheckStore" false) (mem "persistChecked" false) (mem "persistBodies" false) (mem "keepHeads" false) (mem "storedHeads" false) (mem "savedObserved" false) (mem "ObservedAsk" true))))
(DUse false (UseGroup ("driver" "source_closure") ((mem "noteMakers" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "dedup" false) (mem "initList" false) (mem "reverseL" false) (mem "testFileSuffix" false) (mem "joinNl" false) (mem "joinWith" false) (mem "splitNl" false) (mem "startsWith" false) (mem "endsWith" false) (mem "filterList" false) (mem "contains" false) (mem "listLen" false) (mem "schemeLineName" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageCountInit" false) (mem "stageDump" false) (mem "stageExit" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omLookup" false) (mem "omKeys" false) (mem "omSize" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" false))))
(DUse false (UseGroup ("support" "path") ((mem "asArgument" false) (mem "baseOf" false) (mem "chopExt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false) (mem "hostTextAt" false) (mem "pathFailure" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false) (mem "emitTotal" false) (mem "perfArm" false) (mem "emitAbortTotal" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "last" false) (mem "zipWith" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false) (mem "selectProjectProfile" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true) (mem "sourceFingerprint" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "Backend" true) (mem "buildableNames" false) (mem "lookupProfile" false) (mem "profileBackend" false) (mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "ppTargetDiag" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "checkTargetJson" false) (mem "checkTargetRefusal" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "trimAscii" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "internal" false) (mem "oneOf" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false) (mem "lastValue" false) (mem "flagValues" false) (mem "unknownFlagMessage" false) (mem "usageExitCode" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "letBindName" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "Expr" true) (mem "Loc" true) (mem "LetBind" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositions" false) (mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "TrustClasses" false) (mem "moduleTrusted" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "parsedTarget" false) (mem "parseTargetResult" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false) (mem "loadProgramFilesUsing" false) (mem "heldSourceOverride" false) (mem "readOnceFault" false) (mem "readSourceE" false) (mem "readTargetE" false) (mem "readKeptTarget" false) (mem "typedFile" false) (mem "targetSearchRoots" false) (mem "sourceNotUtf8Message" false) (mem "dropPathTriple" false) (mem "modIdToPath" false) (mem "findProjectRoot" false) (mem "foreignFiles" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "stdlibOwnership" false) (mem "EntryTrust" false) (mem "loadedSourceOf" false) (mem "loadedSourceDigest" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" true) (mem "envelopeWithNotes" false) (mem "entryParseErrorText" false) (mem "loadFailureText" false) (mem "ppParseError" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckFiles" true) (mem "ppDiagOrBare" false) (mem "frontProgramOf" false) (mem "CheckDrive" true) (mem "CheckDump" true) (mem "frontEnd" false) (mem "checkFrontDrive" false) (mem "checkFrontDriveWith" false) (mem "ChainSteps" true) (mem "rawPassRows" false) (mem "FrontProgram" true) (mem "FrontInput" true) (mem "FrontPolicy" true) (mem "FrontOutput" true) (mem "StoredModules" true) (mem "noStoredModules" false) (mem "FrontDriveIn" true) (mem "ppDiagCliSrc" false) (mem "ppDiagCliLines" false) (mem "mainEntryError" false) (mem "ppMainEntryError" false) (mem "readFileSafe" false) (mem "ppDiagBuckets" false) (mem "stdlibExportsReader" false) (mem "srcLinesArr" false) (mem "Diag" true) (mem "DiagId" true) (mem "diagIdIsSyntax" false) (mem "Severity" true) (mem "Severity" true) (mem "cjAllToJson" false) (mem "pendingStaleNotice" false) (mem "sourceReadDiag" false) (mem "pendingEnvelopeExtras" false) (mem "checkJsonFileParts" false) (mem "emitOverrideNotes" false) (mem "siblingPairsOf" false) (mem "CheckJson" true) (mem "ppCheckJson" false) (mem "diagIsError" false) (mem "diagIsWarn" false) (mem "joinedOrNone" false) (mem "readDiagSrc" false) (mem "renderTripleErrors" false) (mem "renderTripleWarnings" false) (mem "residualOrGeneric" false) (mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false) (mem "parse" false "parseJson") (mem "asString" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" true) (mem "tcCode" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" true))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedMainInputs" false) (mem "valueMainCandidate" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "currentEvalFile" false) (mem "modulePathMap" false) (mem "runJsonMode" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReport" false) (mem "runTestOne" false))))
(DUse false (UseGroup ("tools" "test_json") ((mem "cliGradedTestReportOk" false) (mem "cliGradedTestReportJson" false) (mem "cliSeedOnFailure" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "testHelpText" false) (mem "testArgSpec" false) (mem "parseTestEngines" false) (mem "parseTestCasesFlag" false) (mem "parseTestIntFlag" false) (mem "parseTestQuiet" false) (mem "adoptTestPolicy" false) (mem "Report" true) (mem "PhaseScope" true) (mem "TestOptions" true))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "initTestSeed" false) (mem "printTestSeedLine" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterMatchedNothing" false) (mem "filterMatchedNothingText" false) (mem "selectedCounts" false))))
(DUse false (UseGroup ("tools" "test_walk") ((mem "checkTestMdkRoster" false) (mem "testFilesGo" false) (mem "unenteredNote" false) (mem "WalkOutcome" true))))
(DUse false (UseGroup ("tools" "test_worker") ((mem "runEvalWorker" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true) (mem "testSeedRef" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "seedPropRng" false) (mem "PropRequest" true))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRequest" true))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true))))
(DUse false (UseGroup ("tools" "repl") ((mem "initSession" false) (mem "judgeReplProject" false) (mem "replLoop" false))))
(DUse false (UseGroup ("tools" "repl_vm") ((mem "openHost" false) (mem "newSession" false) (mem "sessionLoop" false))))
(DUse false (UseGroup ("tools" "lsp") ((mem "runServer" false))))
(DUse false (UseGroup ("tools" "mcp") ((mem "checkChangedText" false) (mem "runMcpServer" false))))
(DUse false (UseGroup ("tools" "index_maker") ((mem "indexMadeBy" false))))
(DUse false (UseGroup ("tools" "test_record") ((mem "TestRecord" false) (mem "closeTestRecord" false) (mem "openTestRecord" false) (mem "recordSelected" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "runDoc" false) (mem "docHelpText" false) (mem "docArgSpec" false) (mem "ModuleDoc" false) (mem "computeModuleDoc" false) (mem "docParseError" false) (mem "mdName" false) (mem "renderModulePage" false) (mem "renderIndex" false) (mem "renderInventory" false) (mem "rebucketLibraryImpls" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "StdlibIndex" false) (mem "StdlibIndexError" true) (mem "indexForRun" false) (mem "allRuleNames" false) (mem "splitLintNames" false))))
(DUse false (UseGroup ("tools" "lint_cache") ((mem "storeEntries" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "LintBaseline" false) (mem "LintExempt" false) (mem "noExempt" false) (mem "readLintBaseline" false) (mem "readLintExempt" false) (mem "renderLintBaseline" false))))
(DUse false (UseGroup ("tools" "codemod") ((mem "findCodemod" false) (mem "codemodMk" false) (mem "codemodWarnDecls" false) (mem "codemodListing" false) (mem "codemodSource" false) (mem "CodeMode" true) (mem "CodemodFault" true))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "explainRule" false) (mem "lintCacheCtx" false) (mem "lintHelpText" false) (mem "renderRuleRowsJson" false) (mem "renderRuleRowsNames" false) (mem "renderRuleRowsText" false) (mem "rulesPageMarkdown" false) (mem "selectRuleRows" false) (mem "runLintJsonCmd" false) (mem "lintFilesToDiagTriples" false) (mem "baselineFileCodes" false) (mem "runProjectReport" false) (mem "resolveLintTargets" false) (mem "lintFilesGo" false) (mem "LintRun" true) (mem "inactiveInternalRuleUse" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "lintTargetExists" false) (mem "expandLintTarget" false) (mem "expandTestTarget" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DUse false (UseGroup ("tools" "probe_group") ((mem "runGroupBuildCmd" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "absoluteIn" false) (mem "manifestRemarks" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "runCheckPolicy" false) (mem "PolicyAsked" true) (mem "PolicyOutcome" true) (mem "Sample" true) (mem "sampleReport" false) (mem "sampleRunEnv" false) (mem "samplePolicyEnv" false) (mem "askedPolicy" false) (mem "runManifest" false) (mem "ManifestArgs" true) (mem "analyzeProgramReport" false) (mem "EntryAnalysis" true) (mem "linkedRemarks" false))))
(DTypeSig false "medakaVersionString" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "medakaVersionString" (PWild) (EBlock (DoLet false false (PVar "commit") (EApp (EVar "buildCommit") (ELit LUnit))) (DoLet false false (PVar "date") (EApp (EVar "buildDate") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "commit") (ELit (LString ""))) (EBinOp "==" (EVar "date") (ELit (LString "")))) (EBinOp "++" (ELit (LString "medaka ")) (EVar "medakaVersion")) (EIf (EBinOp "==" (EVar "commit") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " (built "))) (EApp (EVar "$core.display") (EVar "date"))) (ELit (LString ")"))) (EIf (EBinOp "==" (EVar "date") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ", built "))) (EApp (EVar "$core.display") (EVar "date"))) (ELit (LString ")")))))))))
(DTypeSig false "printVersion" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVersion" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "medakaVersionString") (ELit LUnit))))
(DTypeSig false "liveSourceFingerprint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "liveSourceFingerprint" ((PVar "root")) (EBlock (DoLet false false (PVar "script") (EApp (EVar "stringConcat") (EListLit (ELit (LString "command -v perl >/dev/null 2>&1 || exit 7; cd \"")) (EVar "root") (ELit (LString "\" && { find -H compiler -name '*.mdk' -not -name '*_test.mdk' -print;")) (ELit (LString " find -H stdlib -name '*.mdk' -not -name '*_test.mdk' -print; } | LC_ALL=C sort")) (ELit (LString " | perl -ne 'chomp; print \"$_\\n\"; open F,\"<\",$_ or next; local $/; my $c=<F>; print $c if defined $c; close F' 2>/dev/null")) (ELit (LString " | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; elif command -v shasum >/dev/null 2>&1; then shasum -a 256; else cksum; fi; }")) (ELit (LString " | cut -d' ' -f1"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "h") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "h") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "h")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "buildSources" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))))
(DFunDef false "buildSources" (PWild) (EBlock (DoLet false false (PVar "baked") (EApp (EVar "buildFingerprint") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "baked") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "compilerDir")))) (EVar "UnknownSources") (EMatch (EApp (EApp (EVar "sourceFingerprint") (EVar "root")) (EVar "liveSourceFingerprint")) (arm (PCon "None") () (EVar "UnknownSources")) (arm (PCon "Some" (PVar "live")) () (EIf (EBinOp "==" (EVar "live") (EVar "baked")) (EVar "MatchingSources") (EApp (EVar "StaleSources") (EVar "compilerDir")))))))))
(DTypeSig false "checkSourceStaleness" (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--eval-worker")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--vm-probe")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--group-probe")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" ((PCon "StaleSources" (PVar "compilerDir")) (PVar "argv")) (EBlock (DoLet false false (PVar "msg") (EBinOp "++" (EBinOp "++" (ELit (LString "warning: this ./medaka was built from compiler source that differs from ")) (EVar "compilerDir")) (ELit (LString "; rebuild with `make medaka`")))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "dieMsg") (EVar "msg")) (EIf (EApp (EVar "envelopeOnStderrInvocation") (EVar "argv")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingStaleNotice")) (EApp (EVar "Some") (EVar "msg")))) (DoExpr (EApp (EApp (EVar "registerEarlyNotice") (EVar "argv")) (EVar "msg")))) (EApp (EVar "ePutStrLn") (EVar "msg")))))))
(DFunDef false "checkSourceStaleness" (PWild PWild) (ELit LUnit))
(DTypeSig false "loadCheckPrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "loadCheckPrelude" ((PVar "prelude")) (EBlock (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EVar "None")) (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))))
(DTypeSig false "seedCheckPrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedCheckPrelude" ((PVar "prelude")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (ELit LUnit))))
(DTypeSig false "unstaged" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "unstaged" (PWild) (EVar "None"))
(DTypeSig false "reportChildTrees" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportChildTrees" ((PVar "prelude")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportTrees") (EVar "None")) (EVar "dieMsg")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))))
(DTypeSig false "envelopeOnStderrInvocation" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "envelopeOnStderrInvocation" ((PCons (PLit (LString "run")) (PVar "rest"))) (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--json"))) (EVar "rest")))
(DFunDef false "envelopeOnStderrInvocation" ((PCons (PLit (LString "test")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "parse") (EVar "testArgSpec")) (EVar "rest")) (arm (PCon "Ok" (PVar "a")) () (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DFunDef false "envelopeOnStderrInvocation" (PWild) (EVar "False"))
(DTypeSig false "registerEarlyNotice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "registerEarlyNotice" ((PCons (PLit (LString "test")) PWild) (PVar "msg")) (EApp (EApp (EVar "setAbortReport") (EVar "msg")) (ELit (LString ""))))
(DFunDef false "registerEarlyNotice" (PWild PWild) (ELit LUnit))
(DTypeSig false "testDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "testDie" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "dieMsg") (EVar "msg")))))
(DTypeSig false "testExit" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "testExit" ((PVar "code")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "stageExit") (EVar "code")))))
(DTypeSig false "main" (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))
(DFunDef false "main" () (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMITTER_MODE"))) (arm (PCon "Some" (PLit (LString "1"))) () (EApp (EVar "runEmitter") (ELit LUnit))) (arm PWild () (EApp (EVar "runNamedVerb") (ELit LUnit)))))
(DTypeSig false "runNamedVerb" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runNamedVerb" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "stageCountInit") (ELit LUnit))) (DoLet false false (PVar "sources") (EApp (EVar "buildSources") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "checkSourceStaleness") (EVar "sources")) (EApp (EVar "args") (ELit LUnit)))) (DoExpr (EIf (EBinOp "==" (EVar "sources") (EVar "MatchingSources")) (EApp (EApp (EVar "noteMakers") (EListLit (EVar "indexMadeBy") (EVar "checkMadeBy"))) (EApp (EVar "buildFingerprint") (ELit LUnit))) (ELit LUnit))) (DoExpr (EApp (EVar "runCli") (EVar "sources"))) (DoExpr (EApp (EVar "stageDump") (ELit LUnit)))))
(DTypeSig false "runCli" (TyFun (TyCon "BuildSources") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runCli" ((PVar "sources")) (EMatch (EApp (EVar "args") (ELit LUnit)) (arm (PList) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "help")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "--help")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "-h")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "--version")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "-v")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "version")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "check")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "checkHelpText")) (EVar "runCheckCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "fmt")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "fmtHelpText")) (EVar "runFmtCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "new")) (PVar "rest")) () (EApp (EVar "runNewCmd") (EVar "rest"))) (arm (PCons (PLit (LString "fetch")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "fetchHelpText")) (EVar "runFetchCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "add")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "addHelpText")) (EVar "runAddCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "build")) (PVar "rest")) () (EApp (EVar "runBuildCmd") (EVar "rest"))) (arm (PCons (PLit (LString "run")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "runHelpText")) (EApp (EVar "runRunCmd") (EBinOp "==" (EVar "sources") (EVar "MatchingSources")))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--vm-probe")) (PVar "rest"))) () (EApp (EApp (EVar "runVmProbeCmd") (EBinOp "==" (EVar "sources") (EVar "MatchingSources"))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--group-probe")) (PVar "rest"))) () (EApp (EVar "runGroupBuildCmd") (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--held")) (PCons (PVar "file") (PCons (PVar "text") (PVar "rest"))))) () (EApp (EApp (EVar "runTestCmd") (EApp (EVar "Some") (ERecordCreate "PolicySource" ((fa "psFile" (EVar "file")) (fa "psText" (EVar "text")))))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "testHelpText")) (EApp (EVar "runTestCmd") (EVar "None"))) (EVar "rest"))) (arm (PCons (PLit (LString "snapshot")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "snapshotHelpText")) (EVar "runSnapshotCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "doc")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "docHelpText")) (EVar "runDocCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "lint")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "lintHelpText")) (EVar "runLintCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "codemod")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "codemodHelpText")) (EVar "runCodemodCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "check-policy")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "checkPolicyHelpText")) (EVar "runCheckPolicyCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "manifest")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "manifestHelpText")) (EVar "runManifestCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "gate")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "gateHelpText")) (EVar "runGateCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "interface")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "interfaceHelpText")) (EVar "runInterfaceCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "repl")) (PVar "rest")) () (EApp (EVar "runReplCmd") (EVar "rest"))) (arm (PCons (PLit (LString "lsp")) (PVar "rest")) () (EApp (EVar "runLspCmd") (EVar "rest"))) (arm (PCons (PLit (LString "mcp")) (PVar "rest")) () (EApp (EVar "runMcpCmd") (EVar "rest"))) (arm (PCons (PVar "sub") PWild) () (EApp (EVar "unknownSubcommand") (EVar "sub")))))
(DTypeSig false "dispatchSub" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))
(DFunDef false "dispatchSub" ((PVar "help") PWild (PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EVar "help"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "dispatchSub" ((PVar "help") PWild (PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EVar "help"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "dispatchSub" (PWild (PVar "run") (PVar "rest")) (EApp (EVar "run") (EVar "rest")))
(DTypeSig false "usage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "usage" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka. A functional language compiler\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka                    Show this message\n")) (ELit (LString "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] <file.mdk | -> [args...]   Type-check and run a program\n")) (ELit (LString "  medaka build <file.mdk> [-o <out>] [--keep-ir]  Compile to a native binary (LLVM + clang)\n")) (ELit (LString "  medaka check [--json] [--types] [--allow-internal] <file.mdk>    Type-check without running\n")) (ELit (LString "  medaka test [--native | --engines eval,native,wasm,vm] [--filter <substring>] [--seed <n>] [--cases <n>] [file.mdk]    Run doctests + prop tests (--native runs doctests through a compiled native binary INSTEAD of the interpreter; --engines runs the listed set, exit is the AND; wasm needs MEDAKA_WASM_EMITTER, wasm-tools and node)\n")) (ELit (LString "  medaka doc <file.mdk>     Generate Markdown documentation (one file; required)\n")) (ELit (LString "  medaka lint [paths...]    Lint files/dirs (style rules; --fix, --cache, --disable/--only/--deny=<rules,...>)\n")) (ELit (LString "  medaka codemod <name> [flags] [paths...]  Apply a named source-preserving AST transform (--write/--stdout)\n")) (ELit (LString "  medaka snapshot [--check|--new|--bless] [paths...]  Per-stage snapshot tests (--out <dir>, --stages <a,b,..>)\n")) (ELit (LString "  medaka fmt [paths...]     Report unformatted files (default; use --write to rewrite in place)\n")) (ELit (LString "  medaka new <name>         Scaffold a new project directory\n")) (ELit (LString "  medaka fetch [<path>]     Fetch the git dependencies of a project into the package cache\n")) (ELit (LString "  medaka add <url>[@<ref>]  Pin a git dependency in the project's medaka.toml and fetch it\n")) (ELit (LString "  medaka repl               Start an interactive REPL (reads stdin until EOF or :quit)\n")) (ELit (LString "  medaka lsp                Run the language server over stdio\n")) (ELit (LString "  medaka mcp                Run the MCP server over stdio (JSON-RPC for agents)\n")) (ELit (LString "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]  Check a plugin's inferred effects against a policy\n")) (ELit (LString "  medaka manifest <file.mdk> [--fn name]  Emit the verified capability manifest as TOML\n")) (ELit (LString "  medaka gate list [<selector>...] [--json]  Query the gate registry (test/gates.toml)\n")) (ELit (LString "  medaka gate run [<selector>...] [--dry-run]  Run the selected gates\n")) (ELit (LString "  medaka interface write|verify <module.mdk>, show <file.mdki>  Write, show or verify the prelude interface file\n")) (ELit (LString "  medaka help               Show this message\n")) (ELit (LString "  medaka --version          Show the compiler version\n"))))))
(DTypeSig false "unknownSubcommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "unknownSubcommand" ((PVar "sub")) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka: unknown subcommand `")) (EApp (EVar "$core.display") (EVar "sub"))) (ELit (LString "`; run `medaka help` for the list of subcommands")))))
(DTypeSig false "checkHelpText" (TyCon "String"))
(DFunDef false "checkHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka check — Type-check a file without running it\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka check [--json] [--types] [--allow-internal] <file.mdk>\n")) (ELit (LString "  medaka check --changed [--since <rev>]\n")) (ELit (LString "\n")) (ELit (LString "  --json            emit the {\"files\":[...]} structured-diagnostics\n")) (ELit (LString "                    envelope instead of human text\n")) (ELit (LString "  --types           show the full inferred-scheme dump, prelude included\n")) (ELit (LString "                    (default: only your own top-level bindings; no effect\n")) (ELit (LString "                    under --json — the envelope carries diagnostics, not\n")) (ELit (LString "                    scheme dumps)\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --target <name>   refuse a program whose `main` performs a label this\n")) (ELit (LString "                    target profile does not grant (default: [target] in\n")) (ELit (LString "                    medaka.toml, else no target check)\n")) (ELit (LString "  --changed         check the .mdk files under this directory that differ\n")) (ELit (LString "                    from the last commit or are untracked, each with the\n")) (ELit (LString "                    files of its project that depend on it; takes no file\n")) (ELit (LString "                    and no other flag than --since\n")) (ELit (LString "  --since <rev>     with --changed: the commit to compare with (default:\n")) (ELit (LString "                    HEAD)\n")) (ELit (LString "\n")) (ELit (LString "A check of one file keeps what it found of each module that checked clean,\n")) (ELit (LString "and the next check does not check that module again while its text and what\n")) (ELit (LString "it reads of its imports are unchanged. The store is check/ under\n")) (ELit (LString "$MEDAKA_CACHE_DIR, else $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka;\n")) (ELit (LString "MEDAKA_CHECK_STORE=<dir> names another, MEDAKA_NO_CHECK_STORE=1 turns it off.\n")))))
(DTypeSig false "checkArgSpec" (TyCon "ArgSpec"))
(DFunDef false "checkArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "check"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--types")))) (ELit (LString "show the full inferred-scheme dump"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile `main` must fit"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--changed")))) (ELit (LString "check the files that differ from the last commit, with the files that depend on them"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--since")))) (ELit (LString "REV"))) (ELit (LString "with --changed: the commit to compare with")))))))
(DTypeSig false "runCheckChangedCmd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckChangedCmd" ((PVar "since")) (EBlock (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (ELit (LString "stdlib")))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EApp (EApp (EApp (EVar "checkChangedText") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EVar "since")))))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check --changed: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "hasError"))) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "text"))) (DoExpr (EIf (EVar "hasError") (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig false "runCheckCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "checkArgSpec")) (EVar "argv"))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoLet false false (PVar "typesMode") (EApp (EApp (EVar "flag") (ELit (LString "--types"))) (EVar "a"))) (DoLet false false (PVar "manyFlags") (ERecordCreate "CheckFlags" ((fa "cfTypes" (EVar "typesMode")) (fa "cfArgs" (EBinOp "++" (EBinOp "++" (EIf (EVar "typesMode") (EListLit (ELit (LString "--types"))) (EListLit)) (EIf (EVar "allowInternal") (EListLit (ELit (LString "--allow-internal"))) (EListLit))) (EMatch (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")) (arm (PCon "Some" (PVar "t")) () (EListLit (ELit (LString "--target")) (EVar "t"))) (arm (PCon "None") () (EListLit)))))))) (DoLet false false (PVar "since") (EApp (EApp (EVar "lastValue") (ELit (LString "--since"))) (EVar "a"))) (DoLet false false (PVar "changedMode") (EApp (EApp (EVar "flag") (ELit (LString "--changed"))) (EVar "a"))) (DoLet false false (PVar "hasOther") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "jsonMode") (EVar "typesMode")) (EVar "allowInternal")) (EApp (EVar "isSome") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "a") "positionals"))))) (DoExpr (EMatch (EFieldAccess (EVar "a") "positionals") (arm PWild ((GBool (EBinOp "&&" (EApp (EVar "isSome") (EVar "since")) (EApp (EVar "not") (EVar "changedMode"))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --since goes with --changed")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EBinOp "&&" (EVar "changedMode") (EVar "hasOther")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --changed takes no file and no other flag than --since")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EVar "changedMode"))) (EApp (EVar "runCheckChangedCmd") (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EVar "since")))) (arm (PList) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EVar "runCheckProjectCmd") (EVar "manyFlags"))) (arm (PList (PVar "target")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "jsonMode")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "target")))))) (EApp (EApp (EVar "runCheckManyTargets") (EVar "manyFlags")) (EListLit (EVar "target")))) (arm (PCons PWild (PCons PWild PWild)) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EApp (EVar "runCheckManyTargets") (EVar "manyFlags")) (EFieldAccess (EVar "a") "positionals"))) (arm (PList (PVar "typed")) () (EBlock (DoLet false false (PVar "target") (EApp (EVar "typedFile") (EVar "typed"))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a"))) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoExpr (EApp (EVar "loadCheckPrelude") (EVar "prelude"))) (DoLet false false (PVar "notice") (EApp (EVar "noticeOnce") (ELam ((PVar "msg")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EVar "None")) (EApp (EVar "Some") (EVar "msg")))))) (DoLet false false (PVar "parseModule") (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (DoExpr (EIf (EVar "jsonMode") (EBlock (DoLet false false PWild (EIf (EVar "typesMode") (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --types has no effect under --json; the envelope carries no scheme dump"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runCheckJsonCmd") (ERecordCreate "CheckFiles" ((fa "cfParse" (EVar "parseModule")) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (EApp (EApp (EVar "seedCheckedLibraries") (EVar "dieMsg")) (EVar "prelude"))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (EVar "perfOn")) (EVar "perfT0")) (EVar "allowInternal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir")))) (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "check"))) (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "tsrc")) () (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "tsrc"))) (DoLet false false (PVar "parts") (EApp (EVar "newPartLoad") (ELit LUnit))) (DoLet false false (PVar "kept") (EMatch (EApp (EVar "checkStoreOfEnv") (ELit LUnit)) (arm (PCon "Ok" (PVar "found")) () (EIf (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EVar "found") (EVar "None"))) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EVar "msg"))) (DoExpr (EVar "None")))))) (DoLet false false (PVar "missed") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "headsParser") (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stdlibPartParser") (EVar "HeadsPart")) (EApp (EApp (EApp (EVar "option") (EVar "noStoredHeads")) (ELam ((PVar "store")) (EApp (EApp (EVar "storedHeads") (EVar "store")) (EVar "missed")))) (EVar "kept"))) (EVar "target")) (EVar "parts")) (EVar "notice")) (EVar "prelude"))) (arm (PCon "Some" PWild) () (EVar "parseModule")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EVar "headsParser")) (EVar "held")) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (arm (PCon "Ok" (PTuple (PVar "first") (PVar "notes"))) () (EBlock (DoExpr (EApp (EVar "emitOverrideNotes") (EVar "notes"))) (DoLet false false (PVar "mods") (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "first"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "first")))))) (DoLet false true (PVar "again") (ELam ((PVar "keep")) (ELam ((PVar "from")) (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EApp (EApp (EApp (EVar "loadAfter") (EVar "parts")) (EVar "keep")) (EVar "parseModule"))) (EApp (EApp (EVar "readAsLoaded") (EVar "from")) (EVar "held"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (DoExpr (EVar "from")))) (arm (PCon "Ok" (PTuple (PVar "whole") PWild)) () (EVar "whole")))))) (DoLet false false (PVar "plan") (EMatch (EVar "kept") (arm (PCon "Some" (PVar "store")) () (EBlock (DoLet false false (PTuple (PVar "libraries") (PVar "named")) (EApp (EApp (EApp (EApp (EApp (EVar "seedNamedLibraries") (EVar "dieMsg")) (EFieldAccess (EVar "store") "stCompiler")) (EVar "prelude")) (EVar "ownedStdlib")) (EVar "first"))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "initList") (EVar "first"))) (EApp (EApp (EApp (EApp (EApp (EVar "librariesPlan") (EVar "inputs")) (EVar "libraries")) (EVar "parts")) (EVar "again")) (EVar "first")) (EApp (EApp (EApp (EVar "storePlan") (ERecordCreate "StoreAsk" ((fa "saStore" (EVar "store")) (fa "saPrelude" (EVar "prelude")) (fa "saInputs" (EVar "inputs")) (fa "saLibraries" (EVar "libraries")) (fa "saNamed" (EVar "named")) (fa "saTrusted" (EApp (EApp (EVar "moduleTrusted") (EVar "allowInternal")) (EVar "trusted"))) (fa "saParts" (EVar "parts")) (fa "saMissed" (EVar "missed"))))) (EVar "again")) (EVar "first")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "librariesPlan") (EVar "inputs")) (EApp (EApp (EApp (EApp (EVar "seedCheckedLibraries") (EVar "dieMsg")) (EVar "prelude")) (EVar "ownedStdlib")) (EVar "first"))) (EVar "parts")) (EVar "again")) (EVar "first"))))) (DoLet false false (PVar "perfTLoad") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "load"))) (EBinOp "-" (EVar "perfTLoad") (EVar "perfT0"))) (EVar "target"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkRoute") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "foreignFiles") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EFieldAccess (EVar "plan") "ckLoaded")))) (EVar "plan")) (EVar "inputs")) (EVar "typesMode")) (EVar "allowInternal")) (EVar "trusted")) (EVar "classes")) (EVar "roots")) (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target"))) (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfTLoad"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0"))))))))))))))))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka check [--json] [--types] [--allow-internal] [--target <profile>] [<file.mdk> | <dir> ...]; --json takes one file.mdk")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "runCheckProjectCmd" (TyFun (TyCon "CheckFlags") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckProjectCmd" ((PVar "flags")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given; checking the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "runCheckManyTargets") (EVar "flags")) (EListLit (EVar "root"))))))))))
(DData Private "CheckFlags" () ((variant "CheckFlags" (ConNamed (field "cfTypes" (TyCon "Bool")) (field "cfArgs" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "runCheckManyTargets" (TyFun (TyCon "CheckFlags") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runCheckManyTargets" ((PVar "flags") (PVar "targets")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets")) (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka check: no .mdk files found")))) (arm (PVar "files") () (EBlock (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (EApp (EVar "executablePath") (ELit LUnit))) (EApp (EVar "testJobs") (ELit LUnit))) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "check"))) (EFieldAccess (EVar "flags") "cfArgs")) (EListLit (EVar "f"))))) (EVar "files")))) (DoLet false false (PVar "failed") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "not")) (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "checkChildReport") (EFieldAccess (EVar "flags") "cfTypes"))) (EVar "files")) (EVar "results"))))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "files"))) (DoExpr (EIf (EBinOp "==" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): all ok")))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " with errors"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))
(DTypeSig false "checkChildReport" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "checkChildReport" ((PVar "types") (PVar "file") (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err")))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "err"))) (DoLet false false (PVar "okLines") (EApp (EApp (EVar "filterList") (EApp (EVar "startsWith") (ELit (LString "-- ")))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EVar "types")) (EApp (EVar "putStr") (EVar "out")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ok")))) (EApp (EVar "last") (EVar "okLines")))))) (DoExpr (EBinOp "==" (EVar "code") (ELit (LInt 0))))))
(DFunDef false "checkChildReport" (PWild (PVar "file") (PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False"))))
(DTypeSig false "checkRoute" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "CheckPlan") (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TrustClasses") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))))))))
(DFunDef false "checkRoute" ((PVar "foreignOf") (PVar "plan") (PVar "inputs") (PVar "typesMode") (PVar "allowInternal") (PVar "trusted") (PVar "classes") (PVar "roots") (PVar "rsrc") (PVar "csrc") (PVar "tsrc") (PVar "target")) (EBlock (DoLet false false (PVar "program") (EFieldAccess (EVar "plan") "ckProgram")) (DoLet false false (PVar "drive") (EMatch (EFieldAccess (EVar "plan") "ckPending") (arm (PCon "Some" (PVar "seeded")) () (EApp (EApp (EApp (EVar "checkFrontDriveWith") (EApp (EApp (EVar "StoreSteps") (EFieldAccess (EVar "seeded") "cpSeeded")) (EFieldAccess (EVar "seeded") "cpContent"))) (EVar "target")) (EVar "roots"))) (arm (PCon "None") () (EApp (EApp (EVar "checkFrontDrive") (EVar "target")) (EVar "roots"))))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EVar "drive")) (ERecordCreate "FrontInput" ((fa "fiInputs" (EVar "inputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EApp (EApp (EVar "CheckServedLibraries") (EFieldAccess (EVar "plan") "ckServed")) (EFieldAccess (EVar "plan") "ckStored"))) (fa "fiProgram" (EVar "program")))))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "ckPending") (arm (PCon "Some" (PVar "seeded")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "checkedRows") (EFieldAccess (EVar "plan") "ckLoaded")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EApp (EApp (EVar "persistChecked") (EVar "seeded")) (EVar "rows"))) (DoExpr (EApp (EApp (EFieldAccess (EVar "plan") "ckKeep") (EVar "seeded")) (EVar "rows"))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EVar "program") (arm (POr (PCon "FrontFile" (PTuple PWild (PVar "file") (PVar "decls"))) (PCon "FrontNamedFile" PWild (PTuple PWild (PVar "file") (PVar "decls")))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkFileReport") (EVar "typesMode")) (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EVar "file")) (EVar "decls")) (EVar "front"))) (arm (PCon "FrontGraph" (PVar "mods") (PVar "modPairs")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkProjectReport") (EVar "foreignOf")) (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EFieldAccess (EVar "inputs") "diSibling")) (EVar "mods")) (EVar "modPairs")) (EVar "front")))))))
(DData Private "CheckPlan" () ((variant "CheckPlan" (ConNamed (field "ckLoaded" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "ckProgram" (TyCon "FrontProgram")) (field "ckServed" (TyCon "ServedLibraries")) (field "ckStored" (TyCon "StoredModules")) (field "ckPending" (TyApp (TyCon "Option") (TyCon "CheckPending"))) (field "ckKeep" (TyFun (TyCon "CheckPending") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "TcDiag")))) (TyEffect ("IO") None (TyCon "Unit")))))))) ())
(DTypeSig false "librariesPlan" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyCon "PartLoad") (TyFun (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPlan"))))))))
(DFunDef false "librariesPlan" ((PVar "inputs") (PVar "served") (PVar "parts") (PVar "again") (PVar "first")) (EBlock (DoLet false true (PVar "asServed") (ELam ((PVar "whole")) (EApp (EApp (EVar "optionOr") (EVar "whole")) (EApp (EApp (EApp (EVar "servedHeadsUnlessProfile") (EVar "inputs")) (EVar "served")) (EVar "whole"))))) (DoLet false false (PVar "asHeads") (EApp (EVar "partialPaths") (EVar "parts"))) (DoLet false false (PVar "loaded") (EMatch (EApp (EApp (EApp (EApp (EVar "servedFromHeads") (EVar "inputs")) (EVar "served")) (EVar "asHeads")) (EVar "first")) (arm (PCon "Some" (PVar "heads")) () (EVar "heads")) (arm (PCon "None") ((GBool (EApp (EVar "isEmpty") (EVar "asHeads")))) (EApp (EVar "asServed") (EVar "first"))) (arm (PCon "None") () (EApp (EVar "asServed") (EApp (EApp (EVar "again") (ELam (PWild) (EVar "False"))) (EVar "first")))))) (DoExpr (ERecordCreate "CheckPlan" ((fa "ckLoaded" (EVar "loaded")) (fa "ckProgram" (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EListLit))) (fa "ckServed" (EVar "served")) (fa "ckStored" (EVar "noStoredModules")) (fa "ckPending" (EVar "None")) (fa "ckKeep" (ELam (PWild PWild) (ELit LUnit))))))))
(DData Private "StoreAsk" () ((variant "StoreAsk" (ConNamed (field "saStore" (TyCon "ModuleStore")) (field "saPrelude" (TyCon "PreludeInputs")) (field "saInputs" (TyCon "DriveInputs")) (field "saLibraries" (TyCon "ServedLibraries")) (field "saNamed" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "saTrusted" (TyFun (TyCon "String") (TyCon "Bool"))) (field "saParts" (TyCon "PartLoad")) (field "saMissed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig false "storePlan" (TyFun (TyCon "StoreAsk") (TyFun (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPlan"))))))
(DFunDef false "storePlan" ((PVar "ask") (PVar "again") (PVar "first")) (EBlock (DoLet false false (PVar "inputs") (EFieldAccess (EVar "ask") "saInputs")) (DoLet false false (PVar "named") (EFieldAccess (EVar "ask") "saNamed")) (DoLet false false (PVar "loadedIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "first"))) (EVar "omEmpty"))) (DoLet false true (PVar "askOf") (ELam ((PTuple (PVar "mid") (PVar "path") (PVar "decls"))) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (ERecordCreate "ObservedAsk" ((fa "oaModule" (EVar "mid")) (fa "oaSource" (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (fa "oaImports" (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls")))) (fa "oaOwned" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (fa "oaSibling" (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test")))) (EVar "loadedIds"))) (fa "oaTrusted" (EApp (EFieldAccess (EVar "ask") "saTrusted") (EVar "mid"))))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (DoLet false true (PVar "inPart") (ELam (PWild) (EApp (EApp (EVar "omFromNames") (EApp (EVar "partialPaths") (EFieldAccess (EVar "ask") "saParts"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "keepHeads") (EFieldAccess (EVar "ask") "saStore")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "ask") "saMissed"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))))) (EMatch (ETuple (EApp (EVar "loadedSourceOf") (EVar "path")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "ask") "saParts") "plWhole")))) (arm (PTuple (PCon "Some" (PVar "src")) (PCon "Some" (PTuple PWild (PVar "decls")))) () (EListLit (ETuple (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src")) (EVar "decls")))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))) (EApp (EVar "initList") (EVar "first"))))) (DoLet false false (PVar "stored") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "digests") (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "stored")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))))) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "mid") (EApp (EApp (EVar "flatMap") (ELam ((PVar "asked")) (EIf (EFieldAccess (EVar "asked") "oaOwned") (EVar "None") (EApp (EApp (EApp (EVar "savedObserved") (EFieldAccess (EVar "ask") "saStore")) (EFieldAccess (EVar "ask") "saPrelude")) (EVar "asked"))))) (EApp (EVar "askOf") (EVar "m")))))) (arm PWild () (EVar "None"))))) (EVar "first"))) (DoLet false false (PVar "saved") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "filterMap") (ELam ((PTuple PWild (PVar "mid") (PVar "digest"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "mid") (EVar "d")))) (EVar "digest")))) (EVar "digests"))) (EVar "omEmpty"))) (DoLet false false (PVar "undigested") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "path") PWild (PVar "digest"))) (EIf (EApp (EVar "isNone") (EVar "digest")) (EApp (EVar "Some") (EVar "path")) (EVar "None")))) (EVar "digests"))) (EVar "omEmpty"))) (DoLet false false (PVar "second") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "undigested")) (ELit (LInt 0))) (EVar "first") (EApp (EApp (EVar "again") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "undigested"))))) (EVar "first")))) (DoLet false true (PVar "inPartIds") (ELam ((PVar "loaded")) (EBlock (DoLet false false (PVar "part") (EApp (EVar "inPart") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "loaded")))))) (DoLet false false (PVar "program") (EApp (EApp (EVar "frontProgramOf") (EVar "second")) (EApp (EVar "inPartIds") (EVar "second")))) (DoLet false false (PVar "pending") (EMatch (EVar "program") (arm (PCon "FrontGraph" (PVar "loaded") (PVar "pairs")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedCheckStore") (EFieldAccess (EVar "ask") "saStore")) (EFieldAccess (EVar "ask") "saPrelude")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EVar "named")) (EVar "saved")) (EFieldAccess (EVar "ask") "saTrusted")) (EVar "loaded")) (EVar "pairs")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (ELam ((PVar "seeded")) (EFieldAccess (EVar "seeded") "cpBodies"))) (EVar "pending"))) (DoLet false false (PVar "headed") (EApp (EApp (EApp (EVar "headedAmong") (EVar "inputs")) (ELam ((PVar "mid")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "bodies")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned"))))))) (EVar "second"))) (DoLet false false (PVar "part") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "unserved") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (EApp (EVar "Some") (EVar "path")) (EVar "None")))) (EApp (EVar "initList") (EVar "second"))) (EMatch (EApp (EVar "last") (EVar "second")) (arm (PCon "Some" (PTuple PWild (PVar "path") PWild)) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")))) (EListLit (EVar "path"))) (arm PWild () (EListLit))))) (EVar "omEmpty"))) (DoLet false false (PVar "third") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "unserved")) (ELit (LInt 0))) (EVar "second") (EApp (EApp (EVar "again") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "unserved"))))) (EVar "second")))) (DoLet false false (PVar "read") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "cut") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EApp (EVar "initList") (EVar "third")))) (DoLet false false (PVar "loaded") (EApp (EApp (EApp (EVar "headsBefore") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (ELam ((PVar "path")) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EVar "third"))) (DoLet false false (PVar "asks") (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))))) (EApp (EVar "askOf") (EVar "m"))) (arm PWild () (EVar "None"))))) (EApp (EVar "initList") (EVar "third")))) (DoExpr (ERecordCreate "CheckPlan" ((fa "ckLoaded" (EVar "loaded")) (fa "ckProgram" (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EVar "unserved")) (ELit (LInt 0))) (EApp (EVar "isEmpty") (EVar "cut"))) (EVar "program") (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EBinOp "++" (EApp (EVar "inPartIds") (EVar "loaded")) (EVar "cut"))))) (fa "ckServed" (EFieldAccess (EVar "ask") "saLibraries")) (fa "ckStored" (ERecordCreate "StoredModules" ((fa "smRows" (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (ELam ((PVar "seeded")) (EFieldAccess (EVar "seeded") "cpCarried"))) (EVar "pending"))) (fa "smHeaded" (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named"))))) (EApp (EVar "omKeys") (EVar "headed"))))))) (fa "ckPending" (EVar "pending")) (fa "ckKeep" (ELam ((PVar "seeded") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "persistBodies") (EVar "seeded")) (EFieldAccess (EVar "ask") "saPrelude")) (EVar "rows")) (EVar "asks")))))))))
(DTypeSig false "checkedRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "TcDiag")))))))
(DFunDef false "checkedRows" ((PVar "mods") (PVar "buckets")) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "omFromPairs") (EVar "buckets")) (EVar "omEmpty"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "file") PWild)) (ETuple (EVar "mid") (EVar "file")))) (EVar "mods"))) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "mid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files"))) (ELam ((PVar "file")) (ELet false (PVar "diags") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "file")) (EVar "byFile"))) (EIf (EApp (EApp (EVar "any") (EVar "diagIsError")) (EVar "diags")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "rawPassRows") (EVar "diags")))))))))))
(DTypeSig false "checkFileReport" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "checkFileReport" ((PVar "typesMode") (PVar "rsrc") (PVar "csrc") (PVar "tsrc") (PVar "target") (PVar "file") (PVar "decls") (PVar "front")) (EBlock (DoLet false false (PVar "diags") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoLet false false (PVar "errs") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EVar "diags"))) (DoLet false false (PVar "dumpLines") (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "Some" (PVar "d")) () (EFieldAccess (EVar "d") "cdLines")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "dump") (EApp (EVar "stripWarningLines") (EApp (EVar "joinNl") (EVar "dumpLines")))) (DoLet false false (PVar "filtered") (EApp (EApp (EVar "userSchemeLines") (EVar "decls")) (EVar "dump"))) (DoLet false false (PVar "report") (EIf (EVar "typesMode") (EVar "dump") (EVar "filtered"))) (DoLet false false PWild (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetGate") (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EFieldAccess (EVar "d") "cdDrive"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "report")))) (DoLet false false PWild (EIf (EVar "typesMode") (ELit LUnit) (EApp (EVar "putStrLn") (EApp (EApp (EVar "checkOkLine") (EVar "target")) (EVar "filtered"))))) (DoLet false false (PVar "mainWarns") (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "emitLocatedWarnings") (EVar "tsrc")) (EVar "file")) (EBinOp "++" (EVar "warns") (EVar "mainWarns")))) (DoExpr (ELit LUnit)))) (arm PWild () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "tsrc"))) (EVar "file"))) (EVar "errs"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "checkProjectReport" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "checkProjectReport" ((PVar "foreignOf") (PVar "rsrc") (PVar "csrc") (PVar "tsrc") (PVar "target") (PVar "_sibling") (PVar "mods") (PVar "_modPairs") (PVar "front")) (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EApp (EVar "dieMsg") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))) (arm (PCon "Some" (PVar "dump")) () (EMatch (EApp (EApp (EVar "locatedProjectDiags") (EVar "foreignOf")) (EFieldAccess (EVar "front") "foDiags")) (arm (PTuple (PCon "Some" (PVar "errText")) PWild PWild) () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "errText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple (PCon "None") (PVar "projWarns") (PVar "hiddenCount")) () (EBlock (DoLet false false (PVar "report") (EApp (EVar "stripWarningLines") (EApp (EVar "checkModulesReport") (EFieldAccess (EVar "front") "foReport")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetGate") (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EFieldAccess (EVar "dump") "cdDrive"))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "report")))) (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "checkOkLine") (EVar "target")) (EVar "report")))) (DoExpr (EApp (EVar "emitWarningLines") (EApp (EApp (EVar "flatMap") (EVar "renderTripleWarnings")) (EVar "projWarns")))) (DoExpr (EApp (EVar "emitHiddenDiagNote") (EVar "hiddenCount"))) (DoLet false false (PVar "mainWarns") (EMatch (EApp (EVar "last") (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods"))) (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "edecls"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "emitLocatedWarnings") (EVar "tsrc")) (EVar "target")) (EVar "mainWarns")))))))))
(DTypeSig false "checkTargetGate" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CheckDrive") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "checkTargetGate" ((PVar "rsrc") (PVar "csrc") (PVar "tsrc") (PVar "target") (PVar "drive")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetRefusal") (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EFieldAccess (EVar "drive") "cdPaths")) (EVar "drive")) (arm (PList) () (ELit LUnit)) (arm (PVar "ds") () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppTargetDiag") (EVar "target")) (EVar "tsrc"))) (EVar "ds"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DTypeSig false "carryTargetProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "carryTargetProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry")))
(DTypeSig false "requireArgs" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Args")))))
(DFunDef false "requireArgs" ((PVar "sp") (PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "sp")) (EVar "argv")) (arm (PCon "Ok" (PVar "a")) () (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "stageExit") (EVar "usageExitCode"))) (DoExpr (ERecordCreate "Args" ((fa "given" (EListLit)) (fa "positionals" (EListLit)) (fa "rest" (EListLit)) (fa "aliases" (EListLit)))))))))
(DTypeSig false "runCheckJsonCmd" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "runCheckJsonCmd" ((PVar "files") (PVar "perfOn") (PVar "perfT0") (PVar "allowInternal") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "stdlibDir")) (EMatch (EApp (EVar "readTargetE") (EVar "target")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjSourceReadJson") (EVar "target")) (EVar "e")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "tsrc")) () (EBlock (DoLet false false (PVar "held") (ERecordUpdate (EVar "files") ((fa "cfRead" (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "tsrc")))))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr") (PVar "drive")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "held")) (EVar "allowInternal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "refused") (EIf (EVar "hasErr") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetJson") (EVar "checkTargetRefusal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir")) (EVar "cj")) (EVar "drive")))) (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0")))) (DoExpr (EMatch (EVar "refused") (arm (PCon "Some" (PVar "refusedCj")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EVar "ppCheckJson") (EVar "refusedCj")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "println") (EApp (EVar "ppCheckJson") (EVar "cj")))) (DoExpr (EIf (EVar "hasErr") (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))))
(DTypeSig false "cjBuildFailedJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "cjBuildFailedJson" ((PVar "target") (PVar "msg")) (EApp (EVar "cjAllToJson") (EListLit (ETuple (EVar "target") (ELit (LString "")) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "RBuildFailed"))) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "None")))))))
(DTypeSig false "runBuildJsonCmd" (TyFun (TyCon "Args") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "BuildTarget") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runBuildJsonCmd" ((PVar "a") (PVar "allowInternal") (PVar "root") (PVar "stdlibDir") (PVar "input") (PVar "outOpt") (PVar "target")) (EMatch (EApp (EVar "readTargetE") (EVar "input")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjSourceReadJson") (EVar "input")) (EVar "e")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "entrySrc")) () (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoLet false false (PVar "notices") (EApp (EApp (EVar "jsonPreludeNotices") (EVar "target")) (EVar "prelude"))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (DoLet false false (PVar "cc") (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (DoLet false false (PVar "keepIrCli") (EApp (EApp (EVar "flag") (ELit (LString "--keep-ir"))) (EVar "a"))) (DoLet false false (PVar "stampBuild") (EApp (EApp (EVar "flag") (ELit (LString "--stamp-build"))) (EVar "a"))) (DoLet false false (PVar "outPath") (EApp (EVar "asArgument") (EMatch (EVar "outOpt") (arm (PCon "Some" (PVar "o")) () (EVar "o")) (arm (PCon "None") () (EApp (EApp (EVar "defaultOutPath") (EVar "target")) (EVar "input")))))) (DoLet false false (PVar "ask") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EVar "allowInternal")) (fa "askDiagJson" (EVar "True"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "target")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EVar "medaka")) (fa "bpCc" (EVar "cc")) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "outPath"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EVar "keepIrCli")) (fa "boQuietEmit" (EVar "True")) (fa "boStamp" (EVar "stampBuild")) (fa "boConfine" (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--no-confine"))) (EVar "a"))))))) (EApp (EVar "Some") (EVar "ask"))) (arm (PCon "Ok" (PVar "rep")) () (EMatch (EFieldAccess (EVar "rep") "diagEnvelope") (arm (PCon "Some" (PTuple (PVar "entry") (PVar "envelope"))) () (EApp (EVar "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "entry")) (EFieldAccess (EVar "rep") "notes")) (EVar "envelope"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (ELit (LString "error: the emitter wrote no diagnostics envelope; an emitter built from an older medaka does not write one")))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (arm (PCon "Err" (PVar "rep")) () (EMatch (EFieldAccess (EVar "rep") "diagEnvelope") (arm (PCon "Some" (PTuple (PVar "entry") (PVar "envelope"))) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "entry")) (EFieldAccess (EVar "rep") "notes")) (EVar "envelope"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "failure") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EApp (EVar "ppBuildReport") (ERecordUpdate (EVar "rep") ((fa "notes" (EListLit))))))) (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "input")) (EFieldAccess (EVar "rep") "notes")) (EVar "failure"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))))))))
(DTypeSig false "jsonPreludeNotices" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "jsonPreludeNotices" ((PVar "target") (PVar "prelude")) (EBlock (DoLet false false (PVar "staged") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stage") (ELam ((PVar "field")) (EApp (EVar "Some") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "staged")) (EBinOp "++" (EFieldAccess (EVar "staged") "value") (EListLit (ETuple (EVar "field") (EVar "msg"))))))))) (DoLet false false (PVar "trees") (EMatch (EVar "target") (arm (PCon "TNative") () (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (arm (PCon "TWasm") () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EApp (EVar "stage") (ELit (LString "stalePreludeTrees")))) (EVar "trees"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EApp (EVar "stage") (ELit (LString "stalePreludeDecls")))) (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "prelude"))))) (DoExpr (EFieldAccess (EVar "staged") "value"))))
(DTypeSig false "withPreludeFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withPreludeFields" ((PList) (PVar "envelope")) (EVar "envelope"))
(DFunDef false "withPreludeFields" ((PVar "notices") (PVar "envelope")) (EMatch (EApp (EVar "parseJson") (EVar "envelope")) (arm (PCon "Ok" (PCon "JObject" (PVar "pairs"))) () (EApp (EVar "render") (EApp (EVar "jObject") (EBinOp "++" (EApp (EVar "toList") (EVar "pairs")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "field") (PVar "msg"))) (ETuple (EVar "field") (EApp (EVar "JString") (EVar "msg"))))) (EVar "notices")))))) (arm PWild () (EVar "envelope"))))
(DTypeSig false "cjSourceReadJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "cjSourceReadJson" ((PVar "target") (PVar "why")) (EApp (EVar "cjAllToJson") (EListLit (ETuple (EVar "target") (ELit (LString "")) (EListLit (EApp (EApp (EVar "sourceReadDiag") (EVar "target")) (EVar "why")))))))
(DTypeSig false "stripWarningLines" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripWarningLines" ((PVar "s")) (EApp (EVar "joinNl") (EApp (EApp (EVar "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "Warning: "))) (EVar "l"))))) (EApp (EVar "splitNl") (EVar "s")))))
(DTypeSig false "userSchemeLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "userSchemeLines" ((PVar "decls") (PVar "report")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EApp (EVar "topLevelNames") (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "joinNl") (EApp (EApp (EVar "filter") (EApp (EVar "namesUserBinding") (EVar "names"))) (EApp (EVar "splitNl") (EVar "report")))))))
(DTypeSig false "checkOkLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "checkOkLine" ((PVar "target") (PVar "filtered")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "filtered")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": ok ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " declaration(s) checked, 0 errors)"))))))
(DTypeSig false "namesUserBinding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "namesUserBinding" ((PVar "names") (PVar "l")) (EMatch (EApp (EVar "schemeLineName") (EVar "l")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "topLevelNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topLevelNames" ((PList)) (EListLit))
(DFunDef false "topLevelNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "topLevelNames") (EListLit (EVar "d"))) (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons (PCon "DTypeSig" PWild (PVar "n") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds")) (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "topLevelNames") (EVar "rest")))
(DTypeSig false "emitLocatedWarnings" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitLocatedWarnings" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitLocatedWarnings" ((PVar "src") (PVar "file") (PVar "ws")) (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file"))) (EVar "ws")))))
(DTypeSig false "emitHiddenDiagNote" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitHiddenDiagNote" ((PLit (LInt 0))) (ELit LUnit))
(DFunDef false "emitHiddenDiagNote" ((PLit (LInt 1))) (EApp (EVar "ePutStrLn") (ELit (LString "1 further diagnostic in imported modules; rerun with --json to see it"))))
(DFunDef false "emitHiddenDiagNote" ((PVar "n")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " further diagnostics in imported modules; rerun with --json to see them")))))
(DTypeSig false "fmtHelpText" (TyCon "String"))
(DFunDef false "fmtHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka fmt — Format .mdk file(s)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka fmt [--check | --stdout | --write] <path>...\n")) (ELit (LString "\n")) (ELit (LString "Read-only unless --write is given.\n")) (ELit (LString "\n")) (ELit (LString "  (default)    same as --check: reports files that are not formatted\n")) (ELit (LString "               (exit 1 if any); prints nothing when already formatted.\n")) (ELit (LString "               Never writes.\n")) (ELit (LString "  --check      explicit form of the default\n")) (ELit (LString "  --stdout     print the formatted result to stdout (single file only);\n")) (ELit (LString "               never writes\n")) (ELit (LString "  --write, -w  rewrite the file(s) in place and print a one-line summary\n")) (ELit (LString "               (\"formatted N file(s)\" / \"already formatted\")\n")) (ELit (LString "\n")) (ELit (LString "A path may be a file or a directory (recursively expanded; dotfiles and\n")) (ELit (LString "dot-dirs are skipped).\n")))))
(DTypeSig false "runFmtCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFmtCmd" ((PVar "argv")) (EBlock (DoExpr (EApp (EVar "assertFmtOneMode") (EVar "argv"))) (DoExpr (EApp (EVar "runFmtArgs") (EApp (EApp (EVar "requireArgs") (EVar "fmtArgSpec")) (EVar "argv"))))))
(DTypeSig false "assertFmtOneMode" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertFmtOneMode" ((PVar "argv")) (EMatch (EApp (EVar "fmtModeConflict") (EVar "argv")) (arm (PList) () (ELit LUnit)) (arm (PList PWild) () (ELit LUnit)) (arm (PVar "many") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fmt: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "many")))) (ELit (LString " are mutually exclusive; pass one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DTypeSig false "runFmtArgs" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFmtArgs" ((PVar "a")) (EBlock (DoExpr (EApp (EVar "assertFmtNoDashTargets") (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EMatch (ETuple (EApp (EVar "fmtModeOf") (EVar "a")) (EFieldAccess (EVar "a") "positionals")) (arm (PTuple PWild (PList)) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka fmt [--check | --stdout | --write] <path>...")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple (PVar "mode") (PList (PVar "target"))) () (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "fmtOne") (EVar "mode")) (EVar "target"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "fmtManyTargets") (EVar "mode")) (EListLit (EVar "target")))))) (arm (PTuple (PVar "mode") (PVar "targets")) () (EApp (EApp (EVar "fmtManyTargets") (EVar "mode")) (EVar "targets")))))))
(DTypeSig false "assertFmtNoDashTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertFmtNoDashTargets" ((PList)) (ELit LUnit))
(DFunDef false "assertFmtNoDashTargets" ((PCons (PVar "x") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "x")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "x")) (ELit (LString "-")))) (EApp (EVar "dieMsg") (EApp (EApp (EVar "unknownFlagMessage") (EVar "fmtArgSpec")) (EVar "x"))) (EApp (EVar "assertFmtNoDashTargets") (EVar "rest"))))
(DTypeSig false "fmtModeOf" (TyFun (TyCon "Args") (TyCon "FmtMode")))
(DFunDef false "fmtModeOf" ((PVar "a")) (EApp (EApp (EVar "fmtModeGo") (EFieldAccess (EVar "a") "given")) (EVar "FmtCheck")))
(DTypeSig false "fmtModeGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "FmtMode") (TyCon "FmtMode"))))
(DFunDef false "fmtModeGo" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "fmtModeGo" ((PCons (PTuple (PVar "k") PWild) (PVar "rest")) (PVar "m")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--check"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtCheck")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--stdout"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtStdout")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--write"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtWrite")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "fmtManyTargets" (TyFun (TyCon "FmtMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "fmtManyTargets" ((PCon "FmtStdout") PWild) (EApp (EVar "dieMsg") (ELit (LString "medaka fmt: --stdout requires exactly one file"))))
(DFunDef false "fmtManyTargets" ((PVar "mode") (PVar "targets")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka fmt: no .mdk files found")))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "failed") (PVar "changed")) (EApp (EApp (EApp (EVar "fmtFilesGo") (EVar "mode")) (EVar "files")) (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (DoLet false false PWild (EMatch (EVar "mode") (arm (PCon "FmtWrite") () (EApp (EVar "putStrLn") (EApp (EApp (EVar "fmtWriteSummaryLine") (EVar "changed")) (EVar "failed")))) (arm PWild () (ELit LUnit)))) (DoExpr (EIf (EBinOp ">" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig false "fmtFilesGo" (TyFun (TyCon "FmtMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "fmtFilesGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fmtFilesGo" ((PVar "mode") (PCons (PVar "f") (PVar "rest")) (PTuple (PVar "failedAcc") (PVar "changedAcc"))) (EBlock (DoLet false false (PTuple (PVar "hadErr") (PVar "changed")) (EApp (EApp (EVar "fmtOneReport") (EVar "mode")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "fmtFilesGo") (EVar "mode")) (EVar "rest")) (ETuple (EBinOp "+" (EVar "failedAcc") (EIf (EVar "hadErr") (ELit (LInt 1)) (ELit (LInt 0)))) (EBinOp "+" (EVar "changedAcc") (EIf (EVar "changed") (ELit (LInt 1)) (ELit (LInt 0)))))))))
(DTypeSig false "fmtWriteSummaryLine" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "fmtWriteSummaryLine" ((PLit (LInt 0)) (PLit (LInt 0))) (ELit (LString "already formatted")))
(DFunDef false "fmtWriteSummaryLine" ((PLit (LInt 1)) (PLit (LInt 0))) (ELit (LString "formatted 1 file")))
(DFunDef false "fmtWriteSummaryLine" ((PVar "n") (PLit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files"))))
(DFunDef false "fmtWriteSummaryLine" ((PVar "n") (PVar "failed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "file")) (ELit (LString "files"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " not rewritten (see above)"))))
(DTypeSig false "sourceReadLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "sourceReadLine" ((PVar "file") (PCon "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "file")))) (ELit (LString ""))))
(DFunDef false "sourceReadLine" ((PVar "file") (PCon "Some" (PVar "msg"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))
(DTypeSig false "fmtOneReport" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "fmtOneReport" ((PVar "mode") (PVar "file")) (EMatch (EApp (EApp (EVar "readForFmt") (EVar "mode")) (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" (PVar "formatted")) () (EMatch (EVar "mode") (arm (PCon "FmtStdout") () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "formatted"))) (DoExpr (ETuple (EVar "False") (EVar "False"))))) (arm (PCon "FmtCheck") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ETuple (EVar "False") (EVar "False")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "notFormattedMsg") (EVar "file")) (EVar "src")) (EVar "formatted")))) (DoExpr (ETuple (EVar "True") (EVar "False")))))) (arm (PCon "FmtWrite") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ETuple (EVar "False") (EVar "False")) (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "None") () (EMatch (EApp (EVar "formattedParseFault") (EVar "formatted")) (arm (PCon "Some" (PVar "fault")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "fmtFaultLine") (EVar "file")) (EVar "fault")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" PWild) () (ETuple (EVar "False") (EVar "True"))))))))))))))))))
(DTypeSig false "fmtFaultLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fmtFaultLine" ((PVar "file") (PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": not rewritten: the formatted text does not parse ("))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString "). This is a fault in `medaka fmt`, and the file is unchanged; `medaka fmt --stdout "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` prints the text"))))
(DTypeSig false "fmtArgSpec" (TyCon "ArgSpec"))
(DFunDef false "fmtArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "report unformatted files; write nothing"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stdout")))) (ELit (LString "print the formatted source of one file"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--write")) (ELit (LString "-w")))) (ELit (LString "rewrite the file in place"))))))
(DTypeSig false "fmtModeConflict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fmtModeConflict" ((PVar "argv")) (EBlock (DoLet false false (PVar "writeOn") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "--write"))) (EVar "argv")) (EApp (EApp (EVar "contains") (ELit (LString "-w"))) (EVar "argv")))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "contains") (EVar "f")) (EVar "argv")))) (EListLit (ELit (LString "--check")) (ELit (LString "--stdout"))))) (DoExpr (EIf (EVar "writeOn") (EBinOp "++" (EVar "named") (EListLit (ELit (LString "--write")))) (EVar "named")))))
(DTypeSig false "notFormattedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "notFormattedMsg" ((PVar "file") (PVar "src") (PVar "formatted")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "firstChangedLine") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "src"))) (EApp (EVar "lines") (EVar "formatted"))))) (ELit (LString ": not formatted"))))
(DTypeSig false "firstChangedLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "firstChangedLine" ((PVar "n") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EApp (EVar "firstChangedLine") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "xs")) (EVar "ys")) (EVar "n")))
(DFunDef false "firstChangedLine" ((PVar "n") PWild PWild) (EVar "n"))
(DTypeSig false "readForFmt" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String"))))))
(DFunDef false "readForFmt" ((PCon "FmtWrite") (PVar "file")) (EApp (EVar "readTargetE") (EVar "file")))
(DFunDef false "readForFmt" (PWild (PVar "file")) (EApp (EVar "readSourceE") (EVar "file")))
(DTypeSig false "fmtOne" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "fmtOne" ((PVar "mode") (PVar "file")) (EMatch (EApp (EApp (EVar "readForFmt") (EVar "mode")) (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "formatted")) () (EMatch (EVar "mode") (arm (PCon "FmtStdout") () (EApp (EVar "putStr") (EVar "formatted"))) (arm (PCon "FmtCheck") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ELit LUnit) (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "notFormattedMsg") (EVar "file")) (EVar "src")) (EVar "formatted"))))) (arm (PCon "FmtWrite") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (EApp (EVar "putStrLn") (ELit (LString "already formatted"))) (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "dieMsg") (EVar "refusal"))) (arm (PCon "None") () (EMatch (EApp (EVar "formattedParseFault") (EVar "formatted")) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "fmtFaultLine") (EVar "file")) (EVar "fault")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "putStrLn") (ELit (LString "formatted 1 file")))))))))))))))))))
(DTypeSig false "codemodHelpText" (TyCon "String"))
(DFunDef false "codemodHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka codemod — Apply a named source-preserving AST transform\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka codemod <name> [flags] [--write|--stdout] <paths...>\n")) (ELit (LString "\n")) (ELit (LString "  (default)  dry-run: prints \"would rewrite: <file>\" per changed file,\n")) (ELit (LString "             exits 1 if any file would change. Never writes.\n")) (ELit (LString "  --write    rewrite only the files that actually change\n")) (ELit (LString "  --stdout   print one file's result (single file only)\n")) (ELit (LString "\n")) (ELit (LString "Any other --flag consumes the next token as its value, passed to the\n")) (ELit (LString "named codemod. Run `medaka codemod` with no arguments to list the\n")) (ELit (LString "available codemods.\n")) (ELit (LString "\n")) (ELit (LString "NOTE: `--help`/`-h` is only recognized in the FIRST position — as\n")) (ELit (LString "`medaka codemod --help`, before a codemod name. `medaka codemod <name>\n")) (ELit (LString "--help` is NOT special-cased (it is a codemod flag) and codemod-specific\n")) (ELit (LString "help does not exist yet.\n")))))
(DTypeSig false "runCodemodCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCodemodCmd" ((PList)) (EApp (EVar "listCodemodsAndExit") (ELit LUnit)))
(DFunDef false "runCodemodCmd" ((PCons (PVar "name") (PVar "rest"))) (EMatch (EApp (EVar "findCodemod") (EVar "name")) (arm (PCon "None") () (EBlock (DoLet false false PWild (EIf (EApp (EVar "lintTargetExists") (EVar "name")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: missing codemod name; `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a path, and the codemod name comes first")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: unknown codemod `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))) (DoExpr (EApp (EVar "listCodemodsAndExit") (ELit LUnit))))) (arm (PCon "Some" (PVar "cm")) () (EMatch (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmDry")) (EListLit)) (EListLit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PTuple (PVar "mode") (PVar "cargs") (PVar "targets"))) () (EMatch (EApp (EApp (EVar "codemodMk") (EVar "cm")) (EVar "cargs")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "xf")) () (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka codemod: no .mdk files found")))) (arm PWild () (EMatch (EVar "mode") (arm (PCon "CmStdout") () (EMatch (EVar "files") (arm (PList (PVar "one")) () (EApp (EApp (EApp (EVar "codemodStdout") (EVar "xf")) (EApp (EApp (EVar "codemodWarnDecls") (EVar "cm")) (EVar "cargs"))) (EVar "one"))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka codemod: --stdout requires exactly one file")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (arm PWild () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "codemodFilesGo") (EVar "mode")) (EVar "xf")) (EApp (EApp (EVar "codemodWarnDecls") (EVar "cm")) (EVar "cargs"))) (EVar "files")) (EVar "False")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))))))))
(DTypeSig false "listCodemodsAndExit" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "listCodemodsAndExit" (PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka codemod <name> [flags] [--write|--stdout] <paths...>")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Available codemods:")))) (DoExpr (EApp (EVar "dieMsg") (EVar "codemodListing")))))
(DTypeSig false "splitCodemodArgv" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CodeMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "CodeMode") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "splitCodemodArgv" ((PList) (PVar "mode") (PVar "cargs") (PVar "paths")) (EApp (EVar "Ok") (ETuple (EVar "mode") (EApp (EVar "reverseL") (EVar "cargs")) (EApp (EVar "reverseL") (EVar "paths")))))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--write")) (PVar "rest")) PWild (PVar "cargs") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmWrite")) (EVar "cargs")) (EVar "paths")))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--stdout")) (PVar "rest")) PWild (PVar "cargs") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmStdout")) (EVar "cargs")) (EVar "paths")))
(DFunDef false "splitCodemodArgv" ((PCons (PVar "tok") (PVar "rest")) (PVar "mode") (PVar "cargs") (PVar "paths")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "tok")) (EMatch (EApp (EVar "codemodFlagEq") (EVar "tok")) (arm (PCon "Some" (PTuple (PVar "nm") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "mode")) (EBinOp "::" (EVar "v") (EBinOp "::" (EVar "nm") (EVar "cargs")))) (EVar "paths"))) (arm (PCon "None") () (EMatch (EVar "rest") (arm (PCons (PVar "v") (PVar "rest2")) () (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest2")) (EVar "mode")) (EBinOp "::" (EVar "v") (EBinOp "::" (EVar "tok") (EVar "cargs")))) (EVar "paths"))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: flag `")) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "` requires a value")))))))) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "mode")) (EVar "cargs")) (EBinOp "::" (EVar "tok") (EVar "paths")))))
(DTypeSig false "codemodFlagEq" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "codemodFlagEq" ((PVar "tok")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "tok"))) (ELam ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 2))) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "tok")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "tok"))) (EVar "tok"))))))))
(DTypeSig false "codemodStdout" (TyFun (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "codemodStdout" ((PVar "xf") (PVar "warnFn") (PVar "file")) (EMatch (EApp (EVar "readSourceE") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "codemodSource") (EVar "xf")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "codemodFaultLine") (EVar "src")) (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitCodemodWarns") (EVar "warnFn")) (EVar "file")) (EVar "src"))) (DoExpr (EMatch (EVar "result") (arm (PCon "None") () (EApp (EVar "putStr") (EVar "src"))) (arm (PCon "Some" (PVar "out")) () (EApp (EVar "putStr") (EVar "out")))))))))))
(DTypeSig false "codemodFilesGo" (TyFun (TyCon "CodeMode") (TyFun (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "codemodFilesGo" ((PVar "mode") (PVar "xf") (PVar "warnFn") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "signal") (EApp (EApp (EApp (EApp (EVar "codemodOneReport") (EVar "mode")) (EVar "xf")) (EVar "warnFn")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "||" (EVar "acc") (EVar "signal")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "codemodOneReport" (TyFun (TyCon "CodeMode") (TyFun (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "codemodOneReport" ((PVar "mode") (PVar "xf") (PVar "warnFn") (PVar "file")) (EMatch (EApp (EVar "readSourceE") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "codemodSource") (EVar "xf")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "codemodFaultLine") (EVar "src")) (EVar "file")) (EVar "e")))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitCodemodWarns") (EVar "warnFn")) (EVar "file")) (EVar "src"))) (DoExpr (EMatch (EVar "result") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "out")) ((GBool (EBinOp "==" (EVar "out") (EVar "src")))) (EVar "False")) (arm (PCon "Some" (PVar "out")) () (EMatch (EVar "mode") (arm (PCon "CmWrite") () (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "out")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (EVar "True")))) (arm (PCon "Ok" PWild) () (EVar "False")))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "would rewrite: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (DoExpr (EVar "True"))))))))))))))
(DTypeSig false "codemodFaultLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CodemodFault") (TyCon "String")))))
(DFunDef false "codemodFaultLine" ((PVar "src") (PVar "file") (PCon "Unparsed" (PVar "e"))) (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))
(DFunDef false "codemodFaultLine" (PWild (PVar "file") (PCon "KeptAsWritten" (PVar "line"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ": not rewritten: a comment inside this declaration has no place in its rewritten text. Move the comment out of the declaration, or make this change by hand; the file is unchanged"))))
(DTypeSig false "emitCodemodWarns" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitCodemodWarns" ((PVar "warnFn") (PVar "file") (PVar "src")) (EBlock (DoLet false false (PTuple (PVar "decls") PWild) (EApp (EVar "parseWithPositions") (EVar "src"))) (DoExpr (EApp (EApp (EVar "emitWarnLines") (EVar "file")) (EApp (EVar "warnFn") (EVar "decls"))))))
(DTypeSig false "emitWarnLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitWarnLines" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitWarnLines" ((PVar "file") (PCons (PVar "w") (PVar "ws"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": warning: "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emitWarnLines") (EVar "file")) (EVar "ws")))))
(DTypeSig false "runFetchCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFetchCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "fetchArgSpec")) (EVar "argv"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runFetch") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "runAddCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runAddCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "addArgSpec")) (EVar "argv"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runAdd") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "buildArgSpec" (TyCon "ArgSpec"))
(DFunDef false "buildArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "build"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--keep-ir")))) (ELit (LString "keep the emitted IR beside the output"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stamp-build")))) (ELit (LString "stamp the commit, compiler fingerprint and build date into the binary"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-confine")))) (ELit (LString "build a binary that does not hold itself to its manifest with the kernel"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "output path for the binary"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "PROFILE"))) (ELit (LString "target profile to build for"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--emit-rt-obj")))) (ELit (LString "PATH"))) (ELit (LString "precompile the C runtime to an object"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--emit-prelude-obj")))) (ELit (LString "PATH"))) (ELit (LString "precompile the prelude to an object")))))))
(DTypeSig false "runBuildCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildCmd" ((PVar "argv")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "--help"))) (EVar "argv")) (EApp (EApp (EVar "contains") (ELit (LString "-h"))) (EVar "argv"))) (EApp (EVar "buildUsage") (ELit LUnit)) (EApp (EVar "runBuildModes") (EApp (EApp (EVar "requireArgs") (EVar "buildArgSpec")) (EVar "argv")))))
(DTypeSig false "runBuildModes" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildModes" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--emit-rt-obj"))) (EVar "a")) (arm (PCon "Some" (PVar "objPath")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "cc") (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "emitRtObj") (EVar "cc")) (EVar "root")) (EVar "objPath")) (arm (PCon "Ok" (PVar "rep")) () (EApp (EVar "println") (EApp (EVar "ppBuildReport") (EVar "rep")))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--emit-prelude-obj"))) (EVar "a")) (arm (PCon "Some" (PVar "objPath")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "cc") (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "./medaka")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "emitPreludeObj") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "objPath")) (arm (PCon "Ok" (PVar "rep")) () (EApp (EVar "println") (EApp (EVar "ppBuildReport") (EVar "rep")))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a")) (EApp (EVar "runBuildJsonEntry") (EVar "a")) (EApp (EVar "runBuildPlainCmd") (EVar "a"))))))))
(DTypeSig false "runBuildPlainCmd" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildPlainCmd" ((PVar "a")) (EBlock (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "parseBuildArgs") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PTuple (PVar "input") (PVar "outOpt") PWild)) () (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "input"))) (EApp (EVar "dieMsg") (EBinOp "++" (ELit (LString "error: no such file: ")) (EVar "input"))) (EBlock (DoExpr (EIf (EBinOp "==" (EApp (EVar "isDir") (EVar "input")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: ")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": Is a directory")))) (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "readOnceFault") (EVar "input")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: ")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "target") (EApp (EApp (EVar "buildTargetOrDie") (EVar "a")) (EVar "input"))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (DoLet false false (PVar "cc") (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (DoLet false false (PVar "inputAbs") (EVar "input")) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoLet false false (PVar "keepIrCli") (EApp (EApp (EVar "flag") (ELit (LString "--keep-ir"))) (EVar "a"))) (DoLet false false (PVar "stampBuild") (EApp (EApp (EVar "flag") (ELit (LString "--stamp-build"))) (EVar "a"))) (DoLet false false (PVar "outPath") (EApp (EVar "asArgument") (EMatch (EVar "outOpt") (arm (PCon "Some" (PVar "o")) () (EVar "o")) (arm (PCon "None") () (EApp (EApp (EVar "defaultOutPath") (EVar "target")) (EVar "input")))))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoExpr (EApp (EApp (EVar "nativeTreesReport") (EVar "target")) (EVar "prelude"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "target")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EVar "medaka")) (fa "bpCc" (EVar "cc")) (fa "bpInput" (EVar "inputAbs")) (fa "bpOut" (EVar "outPath"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EVar "keepIrCli")) (fa "boStamp" (EVar "stampBuild")) (fa "boConfine" (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--no-confine"))) (EVar "a"))))))) (EApp (EVar "Some") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EVar "allowInternal")) (fa "askDiagJson" (EVar "False")))))) (arm (PCon "Ok" (PVar "rep")) () (EBlock (DoLet false false (PVar "perfTEmit") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit"))) (EBinOp "-" (EVar "perfTEmit") (EVar "perfT0"))) (EVar "input"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTEmit") (EVar "perfT0")))) (DoExpr (EApp (EVar "println") (EApp (EVar "ppBuildReport") (EVar "rep")))))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))))))))))))
(DTypeSig false "nativeTreesReport" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "nativeTreesReport" ((PCon "TNative") (PVar "prelude")) (EApp (EVar "reportChildTrees") (EVar "prelude")))
(DFunDef false "nativeTreesReport" ((PCon "TWasm") (PVar "prelude")) (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))
(DTypeSig false "runBuildJsonEntry" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildJsonEntry" ((PVar "a")) (EMatch (EApp (EVar "parseBuildArgs") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjBuildFailedJson") (ELit (LString ""))) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PTuple (PVar "input") (PVar "outOpt") PWild)) () (EMatch (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjBuildFailedJson") (ELit (LString ""))) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "target")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runBuildJsonCmd") (EVar "a")) (EVar "allowInternal")) (EVar "root")) (EVar "stdlibDir")) (EVar "input")) (EVar "outOpt")) (EVar "target")))))))))
(DTypeSig false "buildUsage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildUsage" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "usage: medaka build [--target <profile>] <file.mdk> [-o <out>] [--keep-ir] [--allow-internal] [--json] [--stamp-build] [--no-confine]\n")) (ELit (LString "\n")) (ELit (LString "  -o <out>          output path for the binary (default: <file> with its extension dropped)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  --target <profile> target profile, one of: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "buildableNames")))) (ELit (LString "\n"))) (ELit (LString "                    (default: [target] profile in medaka.toml, else llvm/native-posix).\n")) (ELit (LString "                    The program is checked against the profile before it is lowered;\n")) (ELit (LString "                    its backend picks the emitter (LLVM + clang, or WasmGC + wasm-tools)\n")) (ELit (LString "  --json            emit the {\"files\":[...]} structured-diagnostics envelope (same\n")) (ELit (LString "                    schema as `medaka check --json`) instead of human text; a genuine\n")) (ELit (LString "                    build-stage (emitter/clang) failure carries code R-BUILD-FAILED\n")) (ELit (LString "  --keep-ir         keep the emitted IR (.ll for native, .wat for wasm) at <out>.ll/.wat\n")) (ELit (LString "                    instead of discarding it with the build's scratch directory; the\n")) (ELit (LString "                    kept path is printed. A native build split over several objects\n")) (ELit (LString "                    (MEDAKA_PRELUDE_OBJ, MEDAKA_BUILD_UNITS=1) keeps only the entry's\n")) (ELit (LString "                    part; the printed line and the file say which. Env var\n")) (ELit (LString "                    MEDAKA_KEEP_IR=1 does the same for a build invoked by something\n")) (ELit (LString "                    else (e.g. a test harness)\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --stamp-build     bake build provenance into the binary: the project's git commit\n")) (ELit (LString "                    (with a -dirty suffix on a modified tree), the fingerprint of\n")) (ELit (LString "                    the compiler that built it, and the UTC build date, read back at\n")) (ELit (LString "                    run time through buildCommit/buildFingerprint/buildDate. Without\n")) (ELit (LString "                    it those three read \"\", which is what every other build path\n")) (ELit (LString "                    links; a field that cannot be derived is stamped empty\n")) (ELit (LString "  --no-confine      build a binary that does not hold itself with the kernel. By\n")) (ELit (LString "                    default a native binary gives the kernel, before `main` runs,\n")) (ELit (LString "                    what its `main` is checked to perform, and the kernel holds the\n")) (ELit (LString "                    program, the programs it starts and the foreign code it calls to that\n")) (ELit (LString "                    (Linux 6.2 or later; elsewhere the binary runs without it).\n")) (ELit (LString "                    MEDAKA_CONFINE=off does the same for one run of a binary, and\n")) (ELit (LString "                    MEDAKA_CONFINE=require makes it refuse to run where the kernel\n")) (ELit (LString "                    cannot hold it. A binary built with this flag reads neither\n")) (ELit (LString "  --emit-rt-obj <p> compile only runtime/medaka_rt.c to a reusable object at <p> (with\n")) (ELit (LString "                    the same flags a normal link uses, including ThinLTO bitcode by\n")) (ELit (LString "                    default) and exit; point MEDAKA_RT_OBJ at it to skip recompiling\n")) (ELit (LString "                    the runtime on every subsequent build. MEDAKA_RT_OBJ must be paired\n")) (ELit (LString "                    with the matching link mode (MEDAKA_NO_LTO set for both, or for\n")) (ELit (LString "                    neither) — a mismatch either fails to link or silently loses\n")) (ELit (LString "                    ThinLTO's inlining\n")) (ELit (LString "  --emit-prelude-obj <p>\n")) (ELit (LString "                    compile only stdlib/core.mdk to a reusable object at <p> (with the\n")) (ELit (LString "                    same flags a normal link uses) and exit; point MEDAKA_PRELUDE_OBJ at\n")) (ELit (LString "                    it to skip re-optimising the prelude on every subsequent build.\n")) (ELit (LString "                    Opt-in: separate objects cannot inline the prelude into user code\n")) (ELit (LString "\n")) (ELit (LString "runtime object cache (ON by default):\n")) (ELit (LString "  Every native build links a compiled runtime/medaka_rt.c. Rather than recompile\n")) (ELit (LString "  it each time (~0.76s), build caches the object, keyed on a hash of the .c\n")) (ELit (LString "  source, the C compiler and its version, and the exact compile flags, so a\n")) (ELit (LString "  changed runtime or compiler never reuses a stale object.\n")) (ELit (LString "  Location (first that applies): $MEDAKA_CACHE_DIR, else\n")) (ELit (LString "  $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka.\n")) (ELit (LString "  MEDAKA_NO_OBJ_CACHE=1  disable the cache; compile medaka_rt.c inline every build\n")) (ELit (LString "  MEDAKA_CACHE_DIR=<d>   put the cache somewhere else (e.g. a per-CI-job scratch dir)\n")) (ELit (LString "  An explicit MEDAKA_RT_OBJ still wins over the cache. Every cache failure is\n")) (ELit (LString "  fail-open: build falls back to the inline compile, never to an error.\n")) (ELit (LString "  The same directory's `pkg/` holds the git dependencies `medaka fetch` fills; build only reads it.\n")) (ELit (LString "\n")) (ELit (LString "MEDAKA_NO_LTO=1 (any non-empty value): force the plain link instead of the\n")) (ELit (LString "  default ThinLTO link. For a consumer that needs a NATIVE runtime object\n")) (ELit (LString "  (which `ld -r` can merge and ThinLTO bitcode cannot), e.g.\n")) (ELit (LString "  test/diff_compiler_llvm_ffi.sh and the memcheck probe in\n")) (ELit (LString "  pds/test/constant_time_signing.sh. Set it for both the build that emits\n")) (ELit (LString "  the object and the build that links it.\n"))))))
(DTypeSig false "defaultOutPath" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defaultOutPath" ((PCon "TNative") (PVar "input")) (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "input"))))
(DFunDef false "defaultOutPath" ((PCon "TWasm") (PVar "input")) (EBinOp "++" (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "input"))) (ELit (LString ".wasm"))))
(DTypeSig false "parseBuildArgs" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "BuildTarget")))))
(DFunDef false "parseBuildArgs" ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "buildTargetOf") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "finishBuildArgs") (EFieldAccess (EVar "a") "positionals")) (EApp (EApp (EVar "lastValue") (ELit (LString "-o"))) (EVar "a"))) (EVar "target")))))
(DTypeSig false "buildTargetOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))
(DFunDef false "buildTargetOf" ((PCon "None")) (EApp (EVar "Ok") (EVar "TNative")))
(DFunDef false "buildTargetOf" ((PCon "Some" (PVar "v"))) (EApp (EVar "parseTarget") (EVar "v")))
(DTypeSig false "parseTarget" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))
(DFunDef false "parseTarget" ((PVar "name")) (EMatch (EApp (EVar "lookupProfile") (EVar "name")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "error: ")) (EVar "m")))) (arm (PCon "Ok" (PVar "p")) () (EMatch (EApp (EVar "profileBackend") (EVar "p")) (arm (PCon "BackendLlvm") () (EApp (EVar "Ok") (EVar "TNative"))) (arm (PCon "BackendWasmgc") () (EApp (EVar "Ok") (EVar "TWasm"))) (arm (PCon "BackendEval") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is not buildable (buildable: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "buildableNames")))) (ELit (LString ")")))))))))
(DTypeSig false "selectBuildProfile" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))))
(DFunDef false "selectBuildProfile" ((PVar "a") (PVar "input")) (ELet false (PVar "flag") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flag")) (EApp (EVar "buildStdlibDir") (ELit LUnit))) (EVar "input"))) (ELam ((PVar "selected")) (ELet false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString "llvm/native-posix"))) (EApp (EApp (EVar "map") (EVar "profileName")) (EVar "selected"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "error: ")) (EVar "$sec$s")))) (EApp (EVar "lookupProfile") (EVar "name")))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTarget") (EVar "name"))) (ELam ((PVar "target")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EApp (EVar "Some") (EVar "p"))) (EApp (EVar "Ok") (EVar "target"))))))))))))
(DTypeSig false "buildStdlibDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "buildStdlibDir" ((PLit LUnit)) (EBinOp "++" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))) (ELit (LString "/stdlib"))))
(DTypeSig false "buildTargetOrDie" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildTarget")))))
(DFunDef false "buildTargetOrDie" ((PVar "a") (PVar "input")) (EMatch (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input")) (arm (PCon "Ok" (PVar "target")) () (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EVar "msg"))) (DoExpr (EVar "TNative"))))))
(DTypeSig false "finishBuildArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "BuildTarget") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "BuildTarget")))))))
(DFunDef false "finishBuildArgs" ((PList) PWild PWild) (EApp (EVar "Err") (ELit (LString "usage: medaka build [--target <profile>] <file.mdk> [-o <out>]"))))
(DFunDef false "finishBuildArgs" ((PList (PVar "input")) (PVar "out") (PVar "target")) (EApp (EVar "Ok") (ETuple (EApp (EVar "typedFile") (EVar "input")) (EVar "out") (EVar "target"))))
(DFunDef false "finishBuildArgs" (PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "error: medaka build takes exactly one input file"))))
(DTypeSig false "runTestCmd" (TyFun (TyApp (TyCon "Option") (TyCon "PolicySource")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestCmd" ((PVar "held") (PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "testArgSpec")) (EVar "argv0"))) (DoExpr (EIf (EApp (EApp (EVar "flag") (ELit (LString "--eval-worker"))) (EVar "a")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "runEvalWorkerCmd") (EVar "a")))) (EMatch (EApp (EVar "parseTestEngines") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "engines")) () (EMatch (EApp (EVar "parseTestCasesFlag") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "casesOpt")) () (EMatch (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--seed"))) (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "seedOpt")) () (EMatch (EApp (EVar "parseTestQuiet") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "report")) () (EBlock (DoLet false false PWild (EMatch (EVar "seedOpt") (arm (PCon "Some" (PVar "s")) () (EApp (EVar "seedPropRng") (EVar "s"))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "options") (ERecordCreate "TestOptions" ((fa "engines" (EVar "engines")) (fa "cases" (EApp (EApp (EVar "optionOr") (ELit (LInt 100))) (EVar "casesOpt"))) (fa "filter" (EApp (EApp (EVar "flagValue") (ELit (LString "--filter"))) (EVar "a"))) (fa "phases" (EVar "PropsAndTests"))))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoExpr (EMatch (ETuple (EApp (EVar "initTestSeed") (ELit LUnit)) (EApp (EApp (EApp (EVar "adoptTestPolicy") (EVar "held")) (EVar "a")) (EVar "engines"))) (arm (PTuple (PCon "Err" (PVar "msg")) PWild) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "msg"))) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EApp (EApp (EApp (EApp (EVar "runTestTargets") (EVar "options")) (EVar "report")) (EVar "seedOpt")) (EVar "jsonMode")) (EVar "a"))))))))))))))))))
(DTypeSig false "runTestTargets" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Bool") (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runTestTargets" ((PVar "options") (PVar "report") (PVar "seedOpt") (PVar "jsonMode") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: needs a single file.mdk target; with no target, medaka test runs the whole enclosing project"))) (EApp (EApp (EApp (EVar "runTestProjectCmd") (EVar "options")) (EVar "report")) (EVar "seedOpt")))) (arm (PList (PVar "target")) () (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Err" PWild) () (EIf (EVar "jsonMode") (EApp (EApp (EVar "runTestJsonCmd") (EVar "options")) (EApp (EVar "typedFile") (EVar "target"))) (EApp (EApp (EApp (EVar "runTestOne") (EVar "options")) (EVar "report")) (EApp (EVar "typedFile") (EVar "target"))))) (arm (PCon "Ok" PWild) () (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: directory targets are not supported; pass a single file.mdk target"))) (EApp (EApp (EApp (EApp (EVar "runTestManyTargets") (EVar "options")) (EVar "report")) (EVar "seedOpt")) (EListLit (EVar "target"))))))) (arm (PVar "targets") () (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: exactly one file.mdk target is supported"))) (EApp (EApp (EApp (EApp (EVar "runTestManyTargets") (EVar "options")) (EVar "report")) (EVar "seedOpt")) (EVar "targets"))))))
(DTypeSig false "runEvalWorkerCmd" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runEvalWorkerCmd" ((PVar "a")) (EMatch (EApp (EVar "parseEvalWorkerPositionals") (EFieldAccess (EVar "a") "positionals")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "target") (PVar "filterOpt") (PVar "requests"))) () (EApp (EApp (EApp (EVar "runEvalWorker") (EVar "target")) (EVar "filterOpt")) (EVar "requests")))))
(DTypeSig false "parseEvalWorkerPositionals" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))
(DFunDef false "parseEvalWorkerPositionals" ((PCons (PVar "target") (PCons (PVar "filterText") (PCons (PVar "countText") (PVar "fields"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseWorkerFilter") (EVar "filterText"))) (ELam ((PVar "filterOpt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "property count"))) (EVar "countText"))) (ELam ((PVar "count")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseEvalWorkerRequests") (EVar "count")) (EVar "fields"))) (ELam ((PVar "requests")) (EApp (EVar "Ok") (ETuple (EVar "target") (EVar "filterOpt") (EVar "requests"))))))))))
(DFunDef false "parseEvalWorkerPositionals" (PWild) (EApp (EVar "Err") (ELit (LString "expected a target, a filter, a property count and the requests"))))
(DTypeSig false "parseWorkerFilter" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "parseWorkerFilter" ((PVar "text")) (EMatch (EApp (EVar "parseJson") (EVar "text")) (arm (PCon "Ok" (PCon "JNull")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PCon "JString" (PVar "filter"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "filter")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the filter is not a JSON string or null"))))))
(DTypeSig false "parseEvalWorkerRequests" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))
(DFunDef false "parseEvalWorkerRequests" ((PLit (LInt 0)) (PVar "fields")) (EApp (EVar "parseEvalTestRequests") (EVar "fields")))
(DFunDef false "parseEvalWorkerRequests" ((PVar "count") (PCons (PVar "nameText") (PCons (PVar "seedText") (PCons (PVar "casesText") (PVar "rest"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "name"))) (EVar "nameText"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "seed"))) (EVar "seedText"))) (ELam ((PVar "seed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "cases"))) (EVar "casesText"))) (ELam ((PVar "cases")) (EIf (EBinOp "<=" (EVar "cases") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "name")))) (ELit (LString " has a non-positive case budget")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseEvalWorkerRequests") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EVar "rest"))) (ELam ((PVar "requests")) (EApp (EVar "Ok") (EBinOp "::" (EApp (EVar "EvalPropRequest") (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))) (EVar "requests")))))))))))))
(DFunDef false "parseEvalWorkerRequests" (PWild PWild) (EApp (EVar "Err") (ELit (LString "property requests must be name, seed, cases triples"))))
(DTypeSig false "parseEvalTestRequests" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")))))
(DFunDef false "parseEvalTestRequests" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "parseEvalTestRequests" ((PCons (PVar "kindText") (PCons (PVar "indexText") (PCons (PVar "nameText") (PCons (PVar "lineText") (PVar "rest")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "kind"))) (EVar "kindText"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "test index"))) (EVar "indexText"))) (ELam ((PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "name"))) (EVar "nameText"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "test line"))) (EVar "lineText"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseEvalTestRequests") (EVar "rest"))) (ELam ((PVar "requests")) (EMatch (EVar "kind") (arm (PLit (LString "test")) () (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EApp (EVar "EvalTestRequest") (EVar "index")) (EVar "name")) (EVar "line")) (EVar "requests")))) (arm (PLit (LString "example")) () (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EApp (EVar "EvalExampleRequest") (EVar "index")) (EVar "name")) (EVar "line")) (EVar "requests")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown request kind ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "kind")))) (ELit (LString "")))))))))))))))))
(DFunDef false "parseEvalTestRequests" (PWild) (EApp (EVar "Err") (ELit (LString "test and example requests must be kind, index, name, line groups"))))
(DTypeSig false "parseWorkerInt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "parseWorkerInt" ((PVar "role") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (EVar "role")) (EVar "text"))) (ELam ((PVar "field")) (EMatch (EApp (EVar "Int.parse") (EVar "field")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not an integer: "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "field")))) (ELit (LString "")))))))))
(DTypeSig false "parseWorkerField" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "parseWorkerField" ((PVar "role") (PVar "text")) (EMatch (EApp (EVar "parseJson") (EVar "text")) (arm (PCon "Ok" (PVar "json")) () (EMatch (EApp (EVar "asString") (EVar "json")) (arm (PCon "Some" (PVar "field")) () (EApp (EVar "Ok") (EVar "field"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not a JSON string"))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not a JSON string")))))))
(DTypeSig false "runTestProjectCmd" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestProjectCmd" ((PVar "options") (PVar "report") (PVar "seedOpt")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: no target given; testing the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runTestManyTargets") (EVar "options")) (EVar "report")) (EVar "seedOpt")) (EListLit (EVar "root"))))))))))
(DTypeSig false "runTestJsonCmd" (TyFun (TyCon "TestOptions") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestJsonCmd" ((PVar "options") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runJsonMode")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingEnvelopeExtras")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))) (arm (PCon "None") () (EListLit))))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "record") (EApp (EApp (EApp (EVar "openTestRecord") (EVar "stdlibDir")) (EVar "path")) (EVar "buildSources"))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "inputs")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "inputs")) (EMatch (EApp (EApp (EVar "testSourceOrRefusal") (EVar "stdlibDir")) (EVar "path")) (arm (PCon "Err" (PVar "refusal")) () (EApp (EVar "Ok") (EApp (EVar "Err") (EVar "refusal")))) (arm (PCon "Ok" (PVar "source")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testJsonOutcome") (EVar "options")) (EVar "record")) (EVar "inputs")) (EVar "stdlibDir")) (EVar "path")) (EVar "source")))))))) (DoLet false false (PVar "r") (EApp (EApp (EVar "map") (EApp (EApp (EVar "printTestJson") (EVar "options")) (EVar "path"))) (EVar "outcome"))) (DoExpr (EApp (EVar "closeTestRecord") (EVar "record"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "testDie") (EVar "e"))) (arm (PCon "Ok" (PVar "ok")) () (EIf (EVar "ok") (EApp (EVar "flushStaleNoticeProse") (ELit LUnit)) (EApp (EVar "testExit") (ELit (LInt 1)))))))))
(DTypeSig false "printTestJson" (TyFun (TyCon "TestOptions") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printTestJson" ((PVar "options") (PVar "path") (PVar "outcome")) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EApp (EVar "cliGradedTestReportJson") (EVar "path")) (EFieldAccess (EVar "options") "engines")) (EVar "outcome"))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "render") (EApp (EApp (EVar "cliSeedOnFailure") (EVar "outcome")) (EVar "report"))))) (DoExpr (EApp (EVar "cliGradedTestReportOk") (EVar "outcome")))))
(DTypeSig false "testJsonOutcome" (TyFun (TyCon "TestOptions") (TyFun (TyApp (TyCon "Option") (TyCon "TestRecord")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))))))
(DFunDef false "testJsonOutcome" ((PVar "options") (PVar "record") (PVar "inputs") (PVar "stdlibDir") (PVar "path") (PVar "source")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EApp (EVar "parsedTarget") (EVar "stdlibDir")) (EVar "path")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSelected") (EVar "record")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/runtime.mdk"))) (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/core.mdk"))) (EFieldAccess (EVar "inputs") "pnCoreSrc")))) (EVar "source")) (ELam (PWild) (EApp (EApp (EVar "selectedCounts") (EFieldAccess (EVar "options") "filter")) (EVar "target"))))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EApp (EVar "Err") (EApp (EVar "filterMatchedNothingText") (EVar "path"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "runTestGradedReport") (EVar "options")) (EVar "inputs")) (EVar "target")))))))
(DTypeSig false "testSourceOrRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "String"))))))
(DFunDef false "testSourceOrRefusal" ((PVar "stdlibDir") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EApp (EVar "readKeptTarget") (ELit (LString "test"))) (EVar "path")))) (ELam ((PVar "source")) (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "source")) (EVar "path")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "path"))) (EVar "e"))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "source")))))))
(DTypeSig false "runTestManyTargets" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runTestManyTargets" ((PVar "options") (PVar "report") (PVar "seedOpt") (PVar "targets")) (EBlock (DoLet false false (PVar "expanded") (EApp (EApp (EVar "map") (ELam ((PVar "target")) (EApp (EApp (EVar "expandTestTarget") (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "target")))) (EVar "target")))) (EVar "targets"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (EVar "fst")) (EVar "expanded"))) (DoLet false false (PVar "unentered") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "expanded"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EApp (EVar "toList") (EApp (EApp (EVar "unenteredNote") (EVar "files")) (EVar "unentered"))))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka test: no .mdk files found")))) (arm PWild () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "rosterOk") (EApp (EApp (EApp (EVar "checkTestMdkRoster") (EVar "targets")) (EVar "unentered")) (EVar "files"))) (DoExpr (EApp (EApp (EApp (EVar "reportSupervisedTrees") (EVar "stdlibDir")) (EVar "rtPath")) (EVar "corePath"))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EVar "testFilesGo") (EVar "options")) (EVar "report")) (EVar "stdlibDir")) (EVar "seedOpt")) (EVar "files"))) (DoExpr (EIf (EBinOp "||" (EFieldAccess (EVar "walk") "walkFailed") (EApp (EVar "not") (EVar "rosterOk"))) (EBlock (DoExpr (EIf (EFieldAccess (EVar "walk") "walkSeed") (EApp (EVar "printTestSeedLine") (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (ELit LUnit)))))))))
(DTypeSig false "reportSupervisedTrees" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportSupervisedTrees" ((PVar "stdlibDir") (PVar "rtPath") (PVar "corePath")) (EMatch (ETuple (EApp (EVar "readFile") (EVar "rtPath")) (EApp (EVar "readFile") (EVar "corePath"))) (arm (PTuple (PCon "Ok" (PVar "rsrc")) (PCon "Ok" (PVar "csrc"))) () (EApp (EVar "reportChildTrees") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "runDocCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "docArgSpec")) (EVar "argv"))) (DoExpr (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a")) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EVar "runDocLibraryTargets") (EVar "dir")) (EFieldAccess (EVar "a") "positionals"))) (arm (PCon "None") () (EApp (EVar "runDocTargets") (EFieldAccess (EVar "a") "positionals")))))))
(DTypeSig false "runDocTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocTargets" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk>"))))
(DFunDef false "runDocTargets" ((PCons PWild (PCons PWild PWild))) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk> (doc takes exactly one file)"))))
(DFunDef false "runDocTargets" ((PCons (PVar "target") PWild)) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EVar "carryTargetProfile") (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (ELet false PWild (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (EApp (EVar "parseResult") (EVar "tsrc")))) (EApp (EVar "Ok") (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EApp (EVar "runDoc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "runDocLibraryTargets" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runDocLibraryTargets" (PWild (PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc --out DIR <file.mdk> [<file.mdk> ...]"))))
(DFunDef false "runDocLibraryTargets" ((PVar "outDir") (PVar "targets")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc: --out"))) (EVar "outDir"))) (EApp (EVar "ensureOutDir") (EVar "outDir")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "collectModuleDocs") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "t"))))) (EVar "targets")))) (ELam ((PVar "mds")) (EApp (EVar "Ok") (EApp (EApp (EVar "writeLibraryOutputs") (EVar "outDir")) (EApp (EVar "rebucketLibraryImpls") (EApp (EApp (EVar "sortOn") (EVar "mdName")) (EVar "mds"))))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "ensureOutDir" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "ensureOutDir" ((PVar "d")) (EMatch (EApp (EVar "makeDir") (EVar "d")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST"))) (EBinOp "==" (EApp (EVar "isDir") (EVar "d")) (EApp (EVar "Ok") (EVar "True")))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EVar "e"))))))
(DTypeSig false "collectModuleDocs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ModuleDoc")))))))))
(DFunDef false "collectModuleDocs" ((PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "target") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (EMatch (EApp (EApp (EVar "docParseError") (EVar "target")) (EVar "tsrc")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "carryTargetProfile") (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "md") (EApp (EApp (EApp (EApp (EApp (EVar "computeModuleDoc") (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "md") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkDistinctModuleNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "checkDistinctModuleNames" ((PVar "mds")) (EApp (EApp (EVar "checkDistinctGo") (EVar "mds")) (EListLit)))
(DTypeSig false "checkDistinctGo" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkDistinctGo" ((PList) PWild) (ELit LUnit))
(DFunDef false "checkDistinctGo" ((PCons (PVar "md") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "mdName") (EVar "md"))) (DoExpr (EIf (EApp (EApp (EVar "elemStrCli") (EVar "n")) (EVar "seen")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka doc --out: two targets share the module name `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` and would write the same page `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".md`; rename one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EApp (EApp (EVar "checkDistinctGo") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "seen")))))))
(DTypeSig false "elemStrCli" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "elemStrCli" (PWild (PList)) (EVar "False"))
(DFunDef false "elemStrCli" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EBinOp "||" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "elemStrCli") (EVar "x")) (EVar "ys"))))
(DTypeSig false "writeLibraryOutputs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeLibraryOutputs" ((PVar "outDir") (PVar "mds")) (EBlock (DoExpr (EApp (EVar "checkDistinctModuleNames") (EVar "mds"))) (DoExpr (EApp (EApp (EVar "writeLibraryPages") (EVar "outDir")) (EVar "mds"))) (DoExpr (EApp (EApp (EApp (EVar "writeLibraryFile") (EVar "outDir")) (ELit (LString "index.md"))) (EApp (EVar "renderIndex") (EVar "mds")))) (DoExpr (EApp (EApp (EApp (EVar "writeLibraryFile") (EVar "outDir")) (ELit (LString "inventory.json"))) (EApp (EVar "renderInventory") (EVar "mds"))))))
(DTypeSig false "writeLibraryPages" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeLibraryPages" (PWild (PList)) (ELit LUnit))
(DFunDef false "writeLibraryPages" ((PVar "outDir") (PCons (PVar "md") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "writeLibraryFile") (EVar "outDir")) (EBinOp "++" (EApp (EVar "mdName") (EVar "md")) (ELit (LString ".md")))) (EApp (EVar "renderModulePage") (EVar "md")))) (DoExpr (EApp (EApp (EVar "writeLibraryPages") (EVar "outDir")) (EVar "rest")))))
(DTypeSig false "writeLibraryFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "writeLibraryFile" ((PVar "outDir") (PVar "name") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "outDir")) (EVar "name"))) (EVar "contents")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc:"))) (EApp (EApp (EVar "joinPath") (EVar "outDir")) (EVar "name"))) (EVar "msg"))))))
(DTypeSig false "checkPolicyHelpText" (TyCon "String"))
(DFunDef false "checkPolicyHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka check-policy — Check a plugin's inferred effects against an allow-list\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]\n")) (ELit (LString "\n")) (ELit (LString "  --allow L1,L2,...  effect labels the plugin is permitted to use, each\n")) (ELit (LString "                     granted whole (default: Cache,Log)\n")) (ELit (LString "  --policy FILE      the policy file the plugin must fit, as `medaka run\n")) (ELit (LString "                     --policy` reads it; a grant with a value goes here\n")) (ELit (LString "  --fn name          the function whose inferred effect row is checked\n")) (ELit (LString "                     (default: transform)\n")) (ELit (LString "\n")) (ELit (LString "Prints an accept/reject header; on accept, also runs the plugin on a\n")) (ELit (LString "sample request, unless the plugin reaches a function the sample run does\n")) (ELit (LString "not provide. Exit 0 on accept, 1 on reject. A plugin that fails on the\n")) (ELit (LString "sample is still accepted: one line after the header gives its error.\n")))))
(DTypeSig false "policyArgSpec" (TyCon "ArgSpec"))
(DFunDef false "policyArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "check-policy"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--allow")))) (ELit (LString "L1,L2,..."))) (ELit (LString "effect labels the plugin may use"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "the policy file the plugin must fit"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--fn")))) (ELit (LString "NAME"))) (ELit (LString "the function whose effect row is checked")))))))
(DTypeSig false "runCheckPolicyCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckPolicyCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "policyArgSpec")) (EVar "argv0"))) (DoLet false false (PVar "fn") (EApp (EApp (EVar "optDefault") (EApp (EApp (EVar "lastValue") (ELit (LString "--fn"))) (EVar "a"))) (ELit (LString "transform")))) (DoLet false true (PVar "refuse") (ELam ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check-policy: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))) (DoExpr (EMatch (ETuple (EApp (EVar "firstPositional") (EVar "a")) (EApp (EApp (EVar "flagValues") (ELit (LString "--allow"))) (EVar "a")) (EApp (EApp (EVar "flagValues") (ELit (LString "--policy"))) (EVar "a"))) (arm (PTuple (PCon "None") PWild PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple PWild (PCons PWild PWild) (PCons PWild PWild)) () (EApp (EVar "refuse") (ELit (LString "`--allow` and `--policy` each state the whole policy; give one")))) (arm (PTuple PWild PWild (PCons PWild (PCons PWild PWild))) () (EApp (EVar "refuse") (ELit (LString "`--policy` is given more than once; give one policy file")))) (arm (PTuple PWild (PCons PWild (PCons PWild PWild)) PWild) () (EApp (EVar "refuse") (ELit (LString "`--allow` is given more than once; name every label in one, with commas between them")))) (arm (PTuple (PCon "Some" (PVar "target")) PWild (PList (PVar "path"))) () (EBlock (DoLet false false (PVar "text") (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EApp (EVar "envOr") (EVar "samplePolicyEnv")) (ELit (LString ""))) (EApp (EVar "readPolicyFile") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkPolicyOf") (EVar "target")) (ETuple (EListLit (ELit (LString "--policy")) (EVar "path")) (EApp (EVar "Some") (EVar "text")))) (EApp (EApp (EVar "PolicyFile") (EVar "path")) (EVar "text"))) (EVar "fn"))))) (arm (PTuple (PCon "Some" (PVar "target")) (PVar "allow") PWild) () (EBlock (DoLet false false (PVar "labels") (EMatch (EVar "allow") (arm (PList (PVar "named")) () (EVar "named")) (arm PWild () (ELit (LString "Cache,Log"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkPolicyOf") (EVar "target")) (ETuple (EListLit (ELit (LString "--allow")) (EVar "labels")) (EVar "None"))) (EApp (EVar "AllowLabels") (EVar "labels"))) (EVar "fn")))))))))
(DTypeSig false "firstPositional" (TyFun (TyCon "Args") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "firstPositional" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EVar "None")) (arm (PCons (PVar "f") PWild) () (EApp (EVar "Some") (EVar "f")))))
(DTypeSig false "optDefault" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "optDefault" ((PCon "Some" (PVar "v")) PWild) (EVar "v"))
(DFunDef false "optDefault" ((PCon "None") (PVar "d")) (EVar "d"))
(DTypeSig false "checkPolicyOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "PolicyAsked") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "checkPolicyOf" ((PVar "target") (PTuple (PVar "given") (PVar "text")) (PVar "asked") (PVar "fn")) (EMatch (EApp (EApp (EApp (EVar "analyzeTarget") (ELit (LString "check-policy"))) (EVar "target")) (EVar "fn")) (arm (PCon "Err" (PVar "diags")) ((GBool (EBinOp "==" (EVar "diags") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "' entry found")))))) (EApp (EVar "dieMsg") (EBinOp "++" (ELit (LString "rejected. ")) (EVar "diags")))) (arm (PCon "Err" (PVar "diags")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. compiler analysis failed before policy evaluation; `medaka check ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` reports:"))))) (DoExpr (EApp (EVar "dieMsg") (EVar "diags"))))) (arm (PCon "Ok" (PVar "analysis")) () (EBlock (DoExpr (EMatch (ETuple (EVar "asked") (EApp (EVar "askedPolicy") (EVar "asked"))) (arm (PTuple (PCon "PolicyFile" PWild PWild) (PCon "Ok" (PVar "policy"))) ((GBool (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")))) (EApp (EApp (EApp (EVar "remarkJudged") (EVar "target")) (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiModules")) (EVar "policy"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "judgedPolicy") (EVar "target")) (EVar "given")) (EVar "text")) (EVar "fn")) (EApp (EApp (EApp (EVar "runCheckPolicy") (EVar "analysis")) (EVar "asked")) (EVar "fn"))))))))
(DTypeSig false "judgedPolicy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PolicyOutcome") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "judgedPolicy" (PWild PWild PWild PWild (PCon "PolicyReject" (PVar "report"))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EApp (EVar "displayText") (EVar "report")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DFunDef false "judgedPolicy" (PWild PWild PWild PWild (PCon "PolicyAccept" (PVar "header") (PCon "NoSample" (PVar "why")))) (EApp (EVar "putStr") (EApp (EVar "displayText") (EBinOp "++" (EVar "header") (EVar "why")))))
(DFunDef false "judgedPolicy" ((PVar "target") (PVar "given") (PVar "text") (PVar "fn") (PCon "PolicyAccept" (PVar "header") (PCon "Sample" (PVar "run")))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "run") (ELit LUnit))))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "displayText") (EVar "header")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoLet false false (PVar "policyText") (EMatch (EVar "text") (arm (PCon "Some" (PVar "read")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "samplePolicyEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "read"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "ended") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sampleRunEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EVar "policyText")) (EListLit (EApp (EVar "executablePath") (ELit LUnit)) (ELit (LString "check-policy")))) (EVar "given")) (EListLit (ELit (LString "--fn")) (EVar "fn") (EVar "target"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "displayText") (EApp (EApp (EApp (EVar "sampleReport") (EVar "target")) (EVar "fn")) (EVar "ended")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "analyzeTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis")))))))
(DFunDef false "analyzeTarget" ((PVar "verb") (PVar "target") (PVar "fn")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EVar "carryTargetProfile") (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "prelude") (EApp (EVar "orExit") (EApp (EVar "readPreludeSources") (EVar "stdlibDir")))) (DoLet false false (PVar "tsrc") (EApp (EVar "orExit") (EApp (EApp (EVar "readKeptTarget") (EVar "verb")) (EVar "target")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (arm (PCon "Ok" (PVar "modsWithPath")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedOf") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "linked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeLoaded") (EVar "prelude")) (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "fn")) (EVar "modsWithPath"))) (ELam ((PVar "analysis")) (EApp (EVar "Ok") (ERecordUpdate (EVar "analysis") ((fa "eaLinked" (EVar "linked"))))))))))))))
(DTypeSig false "linkedOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ForeignLib")))))))
(DFunDef false "linkedOf" ((PVar "stdlibDir") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedLibraries") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "linked")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "profile")) ((GBool (EBinOp "/=" (EApp (EVar "profileBackend") (EVar "profile")) (EVar "BackendLlvm")))) (EBlock (DoLet false false PWild (EMatch (EVar "linked") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: judged for this project's profile `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "`, which links no C library; a native build of it (`medaka build --target native`) is linked with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "nativeOnly")) (EVar "linked"))))) (ELit (LString ", and this verdict does not cover that binary")))))))) (DoExpr (EApp (EVar "Ok") (EListLit))))) (arm PWild () (EApp (EVar "Ok") (EVar "linked")))))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "ForeignLib") (TyCon "String")))
(DFunDef false "nativeOnly" ((PVar "lib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "flLine")))) (ELit (LString ")"))))
(DTypeSig false "entryInputs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs")))))
(DFunDef false "entryInputs" ((PLit (LString "main")) (PVar "modsD") (PVar "inputs")) (EApp (EApp (EApp (EVar "executedMainInputs") (EVar "inputs")) (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (ELit (LString "runMain")))))) (EVar "modsD")))
(DFunDef false "entryInputs" (PWild PWild (PVar "inputs")) (EVar "inputs"))
(DTypeSig false "analyzeLoaded" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis"))))))))))
(DFunDef false "analyzeLoaded" ((PVar "prelude") (PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "fn") (PVar "modsWithPath")) (EBlock (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoLet false false (PVar "mods") (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "modsWithPath"))) (DoLet false false (PVar "pathMap") (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "modsWithPath"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "pathMap"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false PWild (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreD") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (DoLet false false (PVar "modsD") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "ds"))) (ETuple (EVar "mid") (EApp (EApp (EVar "desugarIn") (EVar "mid")) (EVar "ds"))))) (EVar "mods"))) (DoExpr (EApp (EApp (EVar "takeShippedPrelude") (EVar "unstaged")) (EVar "prelude"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EVar "analyzeProgramReport") (EFieldAccess (EVar "d") "fdInputs")) (EApp (EApp (EVar "valueMainCandidate") (EVar "coreD")) (EVar "modsD"))) (EVar "None")) (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EVar "entryInputs") (EVar "fn")) (EVar "modsD")) (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "modsWithPath"))) (fa "diManifestRequests" (EListLit (EApp (EApp (EVar "EntryOverPrelude") (EVar "fn")) (EVar "HostInvocation")))) (fa "diPreludeKey" (EApp (EVar "Some") (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc")))))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "modsWithPath")) (EVar "modsD"))))))) (DoExpr (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))) (arm (PCon "Some" (PVar "analysis")) () (EBlock (DoLet false false (PVar "residual") (EFieldAccess (EFieldAccess (EVar "analysis") "eaElab") "erResidual")) (DoLet false false (PVar "errors") (EApp (EApp (EVar "flatMap") (EVar "renderTripleErrors")) (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EFieldAccess (EVar "front") "foDiags")))) (DoExpr (EMatch (EApp (EVar "joinedOrNone") (EVar "errors")) (arm (PCon "Some" (PVar "errText")) () (EApp (EVar "Err") (EVar "errText"))) (arm (PCon "None") () (EIf (EApp (EVar "isNone") (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trChecked")) (EMatch (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trResidual") (arm (PAs "missing" (PCons PWild PWild)) ((GBool (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "tcCode") (EApp (EVar "snd") (EVar "p"))) (EVar "TManifestEntry")))) (EVar "missing")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "' entry found"))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "residualOrGeneric") (EVar "pathMap")) (EVar "target")) (EVar "residual"))))) (EApp (EVar "Ok") (EVar "analysis"))))))))))))
(DTypeSig false "manifestHelpText" (TyCon "String"))
(DFunDef false "manifestHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka manifest — Emit a module's verified capability manifest as TOML\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka manifest <file.mdk> [--fn name]\n")) (ELit (LString "\n")) (ELit (LString "  --fn name  the function whose inferred effect row is emitted\n")) (ELit (LString "             (default: main)\n")) (ELit (LString "\n")) (ELit (LString "Prints a [package.capabilities] TOML block: one entry per effect label\n")) (ELit (LString "in the function's inferred effect row (a prefix-param becomes a string\n")) (ELit (LString "value; a Unit/top param becomes `true`).\n")))))
(DTypeSig false "manifestArgSpec" (TyCon "ArgSpec"))
(DFunDef false "manifestArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "manifest"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--fn")))) (ELit (LString "NAME"))) (ELit (LString "the function whose effect row is emitted")))))))
(DTypeSig false "runManifestCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runManifestCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "manifestArgSpec")) (EVar "argv0"))) (DoExpr (EApp (EVar "runManifestArgs") (EApp (EApp (EVar "ManifestArgs") (EApp (EVar "firstPositional") (EVar "a"))) (EApp (EApp (EVar "optDefault") (EApp (EApp (EVar "lastValue") (ELit (LString "--fn"))) (EVar "a"))) (ELit (LString "main"))))))))
(DTypeSig false "runManifestArgs" (TyFun (TyCon "ManifestArgs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runManifestArgs" ((PCon "ManifestArgs" (PCon "None") PWild)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka manifest <file.mdk> [--fn name]"))))
(DFunDef false "runManifestArgs" ((PCon "ManifestArgs" (PCon "Some" (PVar "target")) (PVar "fn"))) (EMatch (EApp (EApp (EApp (EVar "analyzeTarget") (ELit (LString "manifest"))) (EVar "target")) (EVar "fn")) (arm (PCon "Err" (PVar "diags")) () (EApp (EVar "dieMsg") (EVar "diags"))) (arm (PCon "Ok" (PVar "analysis")) () (EBlock (DoLet false false (PVar "refused") (EIf (EBinOp "==" (EVar "fn") (ELit (LString "main"))) (EApp (EVar "mainEntryError") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiEntryDecls")) (EVar "None"))) (DoExpr (EMatch (ETuple (EVar "refused") (EApp (EApp (EVar "runManifest") (EVar "analysis")) (EVar "fn"))) (arm (PTuple (PCon "Some" (PVar "d")) PWild) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "ppMainEntryError") (EApp (EVar "readFileSafe") (EVar "target"))) (EVar "target")) (EVar "d")))) (arm (PTuple (PCon "None") (PCon "Ok" (PVar "toml"))) () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "toml"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString ""))))))) (EApp (EVar "linkedRemarks") (EFieldAccess (EVar "analysis") "eaLinked")))) (DoExpr (EApp (EApp (EVar "remarkManifest") (EVar "target")) (EVar "toml"))))) (arm (PTuple (PCon "None") (PCon "Err" (PVar "refusal"))) () (EApp (EVar "dieMsg") (EVar "refusal")))))))))
(DTypeSig false "remarkManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "remarkManifest" ((PVar "target") (PVar "toml")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "manifestRemarks") (EVar "absolute")) (EApp (EVar "Some") (EVar "target"))) (EVar "toml"))))))
(DTypeSig false "lintArgSpec" (TyCon "ArgSpec"))
(DFunDef false "lintArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "lint"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--fix")))) (ELit (LString "rewrite fixable findings in place"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--unsafe-fixes")))) (ELit (LString "with --fix: also apply fixes that may change behaviour"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--cache")))) (ELit (LString "reuse per-file results for unchanged files"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--disable")))) (ELit (LString "r1,r2,..."))) (ELit (LString "suppress findings from the named rules"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--only")))) (ELit (LString "r1,..."))) (ELit (LString "keep only findings from the named rules"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--deny")))) (ELit (LString "r1,..."))) (ELit (LString "promote findings from the named rules to error"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--baseline")))) (ELit (LString "<file>"))) (ELit (LString "error only where a file's per-rule count exceeds its row in <file>"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--write-baseline")))) (ELit (LString "<file>"))) (ELit (LString "regenerate <file> from this run instead of reporting"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--exempt")))) (ELit (LString "<file>"))) (ELit (LString "drop each listed file's findings of its listed rules"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--list-rules")))) (ELit (LString "list every rule with its metadata"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--markdown")))) (ELit (LString "with --list-rules: render docs/ops/LINT-RULES.md"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--scope")))) (ELit (LString "universal|internal"))) (ELit (LString "with --list-rules: keep one scope"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--ratchet")))) (ELit (LString "gated|baselined"))) (ELit (LString "with --list-rules: keep one ratchet"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--tier")))) (ELit (LString "file|cross"))) (ELit (LString "with --list-rules: keep one rule tier"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--names")))) (ELit (LString "with --list-rules: print only the rule names"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--explain")))) (ELit (LString "<rule>"))) (ELit (LString "print a rule's summary and documentation"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--internal")))) (ELit (LString "run the internal-scope rules on every target, manifest or not")))))))
(DTypeSig false "runLintCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "lintArgSpec")) (EVar "argv0"))) (DoExpr (EIf (EApp (EApp (EVar "flag") (ELit (LString "--list-rules"))) (EVar "a")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "assertRegistryViewFlags") (ELit (LString "--list-rules"))) (EVar "listRulesBannedFlags")) (EVar "a"))) (DoExpr (EApp (EVar "runLintListRules") (EVar "a")))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--explain"))) (EVar "a"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "assertRegistryViewFlags") (ELit (LString "--explain"))) (EVar "explainBannedFlags")) (EVar "a"))) (DoExpr (EApp (EVar "runLintExplain") (EVar "a")))) (EBlock (DoExpr (EApp (EVar "assertNoListOnlyFlags") (EVar "a"))) (DoExpr (EApp (EVar "runLintTargets") (EVar "a")))))))))
(DTypeSig false "lintRunFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lintRunFlags" () (EListLit (ELit (LString "--fix")) (ELit (LString "--unsafe-fixes")) (ELit (LString "--cache")) (ELit (LString "--internal")) (ELit (LString "--disable")) (ELit (LString "--only")) (ELit (LString "--deny")) (ELit (LString "--baseline")) (ELit (LString "--write-baseline")) (ELit (LString "--exempt"))))
(DTypeSig false "listRulesBannedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "listRulesBannedFlags" () (EBinOp "++" (EListLit (ELit (LString "--explain"))) (EVar "lintRunFlags")))
(DTypeSig false "explainBannedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "explainBannedFlags" () (EBinOp "++" (EListLit (ELit (LString "--json")) (ELit (LString "--markdown")) (ELit (LString "--names")) (ELit (LString "--scope")) (ELit (LString "--ratchet")) (ELit (LString "--tier"))) (EVar "lintRunFlags")))
(DTypeSig false "flagGiven" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "flagGiven" ((PVar "a") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "flag") (EVar "n")) (EVar "a")) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (EVar "n")) (EVar "a")))))
(DTypeSig false "assertRegistryViewFlags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertRegistryViewFlags" ((PVar "mode") (PVar "banned") (PVar "a")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EVar "banned"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "a") "positionals"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " takes no target paths")))) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "bad"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " cannot be combined with "))) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString "")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mode") (ELit (LString "--list-rules"))) (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a"))) (EApp (EVar "assertMarkdownTakesNoFilter") (EVar "a")) (ELit LUnit)))))))
(DTypeSig false "assertMarkdownTakesNoFilter" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertMarkdownTakesNoFilter" ((PVar "a")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EListLit (ELit (LString "--json")) (ELit (LString "--names")) (ELit (LString "--scope")) (ELit (LString "--ratchet")) (ELit (LString "--tier"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "bad"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " cannot be combined with --markdown")))) (ELit LUnit)))))
(DTypeSig false "assertNoListOnlyFlags" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertNoListOnlyFlags" ((PVar "a")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--names"))) (EVar "a"))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a")))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--ratchet"))) (EVar "a")))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--tier"))) (EVar "a")))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --markdown/--names/--scope/--ratchet/--tier require --list-rules"))) (ELit LUnit)))
(DTypeSig false "runLintListRules" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintListRules" ((PVar "a")) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a")) (EApp (EVar "putStr") (EVar "rulesPageMarkdown")) (EBlock (DoLet false false (PVar "picked") (EApp (EApp (EApp (EVar "selectRuleRows") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--ratchet"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--tier"))) (EVar "a")))) (DoExpr (EMatch (EVar "picked") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "rows")) () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a")) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsJson") (EVar "rows"))) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--names"))) (EVar "a")) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsNames") (EVar "rows"))) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsText") (EVar "rows")))))))))))
(DTypeSig false "runLintExplain" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintExplain" ((PVar "a")) (EMatch (EApp (EApp (EVar "optDefault") (EApp (EApp (EVar "flagValue") (ELit (LString "--explain"))) (EVar "a"))) (ELit (LString ""))) (arm (PLit (LString "")) () (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --explain needs a rule name")))) (arm (PVar "name") () (EMatch (EApp (EVar "explainRule") (EVar "name")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStrLn") (EVar "text")))))))
(DTypeSig false "runLintTargets" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintTargets" ((PVar "a")) (EBlock (DoLet false false (PVar "disableNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--disable"))) (EVar "a"))) (DoLet false false (PVar "onlyNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--only"))) (EVar "a"))) (DoLet false false (PVar "denyNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--deny"))) (EVar "a"))) (DoExpr (EApp (EVar "assertLintRuleNames") (EBinOp "++" (EBinOp "++" (EVar "disableNames") (EVar "onlyNames")) (EVar "denyNames")))) (DoLet false false (PVar "fixMode") (EApp (EApp (EVar "flag") (ELit (LString "--fix"))) (EVar "a"))) (DoExpr (EApp (EVar "assertUnsafeFixesNeedFix") (EVar "a"))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoLet false false (PVar "baselineArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--baseline"))) (EVar "a"))) (DoLet false false (PVar "writeBaselineArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--write-baseline"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "assertBaselineFlagsCoherent") (EVar "baselineArg")) (EVar "writeBaselineArg")) (EVar "fixMode"))) (DoLet false false (PVar "exemptArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--exempt"))) (EVar "a"))) (DoLet false false (PVar "fileArgs") (EFieldAccess (EVar "a") "positionals")) (DoExpr (EApp (EVar "assertLintTargetsExist") (EVar "fileArgs"))) (DoLet false false (PVar "files") (EApp (EVar "resolveLintTargets") (EVar "fileArgs"))) (DoExpr (EApp (EVar "assertLintTargetsNonEmpty") (EVar "files"))) (DoExpr (EApp (EApp (EApp (EVar "assertInternalRulesReachable") (EApp (EApp (EVar "flag") (ELit (LString "--internal"))) (EVar "a"))) (EBinOp "++" (EVar "onlyNames") (EVar "denyNames"))) (EVar "files"))) (DoLet false false (PVar "indexResult") (EApp (EApp (EApp (EApp (EVar "indexForRun") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "onlyNames")) (EVar "disableNames")) (EVar "files"))) (DoExpr (EMatch (EVar "indexResult") (arm (PCon "Err" (PVar "faults")) () (EBlock (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "putStr") (EApp (EVar "cjAllToJson") (EApp (EApp (EVar "map") (ELam ((PRec "StdlibIndexError" ((rf "path" None) (rf "source" None) (rf "diagnostic" None)) false)) (ETuple (EVar "path") (EVar "source") (EListLit (EVar "diagnostic"))))) (EVar "faults")))) (EApp (EApp (EVar "each") (ELam ((PRec "StdlibIndexError" ((rf "path" None) (rf "source" None) (rf "diagnostic" None)) false)) (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "lintIndexErrorText") (EVar "source")) (EVar "path")) (EVar "diagnostic"))))) (EVar "faults")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "stdlibIdx")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLintWithIndex") (EVar "stdlibIdx")) (EVar "a")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "fixMode")) (EVar "jsonMode")) (EVar "baselineArg")) (EVar "writeBaselineArg")) (EVar "exemptArg")) (EVar "files")))))))
(DTypeSig false "lintIndexErrorText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "lintIndexErrorText" ((PVar "source") (PVar "path") (PVar "d")) (EApp (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliSrc") (EVar "source")) (EVar "path"))) (EVar "d")))
(DTypeSig false "runLintWithIndex" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))))))))
(DFunDef false "runLintWithIndex" ((PVar "stdlibIdx") (PVar "a") (PVar "disableNames") (PVar "onlyNames") (PVar "denyNames") (PVar "fixMode") (PVar "jsonMode") (PVar "baselineArg") (PVar "writeBaselineArg") (PVar "exemptArg") (PVar "files")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "baseCtx") (EApp (EApp (EVar "loadLintBaselineCtx") (EVar "cwd")) (EVar "baselineArg"))) (DoLet false false (PVar "exempt") (EApp (EApp (EVar "loadLintExempt") (EVar "cwd")) (EVar "exemptArg"))) (DoLet false false (PVar "internalFlag") (EApp (EApp (EVar "flag") (ELit (LString "--internal"))) (EVar "a"))) (DoExpr (EIf (EApp (EVar "isSome") (EVar "writeBaselineArg")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLintWriteBaselineCmd") (EVar "stdlibIdx")) (EVar "internalFlag")) (EVar "exempt")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "cwd")) (EApp (EApp (EVar "optDefault") (EVar "writeBaselineArg")) (ELit (LString "")))) (EVar "files")) (EIf (EVar "jsonMode") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLintJsonCmd") (EVar "stdlibIdx")) (EVar "internalFlag")) (EVar "exempt")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "baseCtx")) (EVar "files")) (EBlock (DoLet false false (PVar "multiFile") (EMatch (EVar "files") (arm (PCons PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (DoLet false false (PVar "cacheCtx") (EApp (EApp (EVar "lintCacheCtx") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "fixMode"))) (DoLet false false (PVar "run") (ERecordCreate "LintRun" ((fa "lrInternal" (EVar "internalFlag")) (fa "lrExempt" (EVar "exempt")) (fa "lrFix" (EVar "fixMode")) (fa "lrUnsafe" (EApp (EApp (EVar "flag") (ELit (LString "--unsafe-fixes"))) (EVar "a"))) (fa "lrMulti" (EVar "multiFile"))))) (DoLet false false (PTuple (PVar "perFileErr") (PVar "entries")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lintFilesGo") (EVar "stdlibIdx")) (EVar "run")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "baseCtx")) (EVar "cacheCtx")) (EVar "files")) (EVar "False"))) (DoLet false false (PVar "crossErr") (EIf (EBinOp "&&" (EVar "multiFile") (EApp (EVar "not") (EVar "fixMode"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProjectReport") (EVar "stdlibIdx")) (EVar "internalFlag")) (EVar "exempt")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "entries")) (EVar "False"))) (DoLet false false PWild (EMatch (EVar "cacheCtx") (arm (PCon "Some" (PTuple (PVar "cacheDir") (PVar "stamp"))) () (EApp (EApp (EApp (EVar "storeEntries") (EVar "cacheDir")) (EVar "stamp")) (EVar "entries"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EVar "perFileErr") (EVar "crossErr")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig false "assertBaselineFlagsCoherent" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertBaselineFlagsCoherent" ((PVar "baselineArg") (PVar "writeArg") (PVar "fixMode")) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "baselineArg")) (EApp (EVar "isSome") (EVar "writeArg"))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --baseline and --write-baseline are mutually exclusive"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "writeArg")) (EVar "fixMode")) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --write-baseline cannot be combined with --fix"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "baselineArg")) (EVar "fixMode")) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --baseline cannot be combined with --fix"))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "assertUnsafeFixesNeedFix" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertUnsafeFixesNeedFix" ((PVar "a")) (EIf (EBinOp "&&" (EApp (EApp (EVar "flag") (ELit (LString "--unsafe-fixes"))) (EVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--fix"))) (EVar "a")))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --unsafe-fixes requires --fix"))) (ELit LUnit)))
(DTypeSig false "loadLintBaselineCtx" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "LintBaseline")))))))
(DFunDef false "loadLintBaselineCtx" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "loadLintBaselineCtx" ((PVar "cwd") (PCon "Some" (PVar "path"))) (EMatch (EApp (EVar "readLintBaseline") (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EVar "None")))) (arm (PCon "Ok" (PVar "base")) () (EApp (EVar "Some") (ETuple (EVar "cwd") (EVar "base"))))))
(DTypeSig false "loadLintExempt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "LintExempt")))))
(DFunDef false "loadLintExempt" (PWild (PCon "None")) (EVar "noExempt"))
(DFunDef false "loadLintExempt" ((PVar "cwd") (PCon "Some" (PVar "path"))) (EMatch (EApp (EApp (EApp (EVar "readLintExempt") (EVar "allRuleNames")) (EVar "cwd")) (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EVar "noExempt")))) (arm (PCon "Ok" (PVar "table")) () (EVar "table"))))
(DTypeSig false "runLintWriteBaselineCmd" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Bool") (TyFun (TyCon "LintExempt") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "runLintWriteBaselineCmd" ((PVar "idx") (PVar "internalFlag") (PVar "exempt") (PVar "disableNames") (PVar "onlyNames") (PVar "denyNames") (PVar "cwd") (PVar "out") (PVar "files")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lintFilesToDiagTriples") (EVar "idx")) (EVar "internalFlag")) (EVar "exempt")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "None")) (EVar "files"))) (DoLet false false (PVar "parseFailures") (EApp (EApp (EVar "flatMap") (EVar "lintBaselineParseFailures")) (EVar "triples"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "parseFailures")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EVar "emitWarningLines") (EVar "parseFailures"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EBlock (DoLet false false (PVar "perFile") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "baselineFileCodes") (EVar "cwd")) (EVar "t")))) (EVar "triples"))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "out")) (EApp (EVar "renderLintBaseline") (EVar "perFile"))) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "out")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: wrote ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "files"))))) (ELit (LString " file(s)"))))))))))))
(DTypeSig false "lintBaselineParseFailures" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lintBaselineParseFailures" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path"))) (EApp (EApp (EVar "filter") (EVar "isLintParseDiagnostic")) (EVar "diags"))))
(DTypeSig false "isLintParseDiagnostic" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isLintParseDiagnostic" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild)) (EApp (EVar "diagIdIsSyntax") (EVar "code")))
(DTypeSig false "lintNamesOf" (TyFun (TyCon "String") (TyFun (TyCon "Args") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lintNamesOf" ((PVar "nm") (PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (EVar "nm")) (EVar "a")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "splitLintNames") (EVar "v")))))
(DTypeSig false "assertLintRuleNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintRuleNames" ((PVar "names")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "allRuleNames"))))) (EVar "names"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "bad")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: unknown rule ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " (known: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "allRuleNames")))) (ELit (LString ")"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))
(DTypeSig false "assertInternalRulesReachable" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertInternalRulesReachable" ((PVar "internalFlag") (PVar "names") (PVar "files")) (EMatch (EApp (EApp (EApp (EVar "inactiveInternalRuleUse") (EVar "internalFlag")) (EVar "names")) (EVar "files")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "assertLintTargetsNonEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintTargetsNonEmpty" ((PCons PWild PWild)) (ELit LUnit))
(DFunDef false "assertLintTargetsNonEmpty" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: no .mdk files found"))))
(DTypeSig false "assertLintTargetsExist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintTargetsExist" ((PList)) (ELit LUnit))
(DFunDef false "assertLintTargetsExist" ((PVar "targets")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EVar "lintTargetExists") (EVar "t"))))) (EVar "targets"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "missing")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka lint: these targets do not exist:")))) (DoExpr (EApp (EVar "dieMsg") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "missing"))))))))))
(DTypeSig false "assertSnapshotTargetsExist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertSnapshotTargetsExist" ((PVar "files")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "f"))))) (EVar "files"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "missing")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: these targets do not exist:")))) (DoExpr (EApp (EVar "dieMsg") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "missing"))))))))))
(DTypeSig false "assertBlessIsScoped" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "assertBlessIsScoped" ((PVar "blessOn") (PVar "targets")) (EIf (EBinOp "||" (EApp (EVar "not") (EVar "blessOn")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "targets")))) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: --bless requires explicit targets; there is no whole-suite bless")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "  name what you are approving, such as:")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "    medaka snapshot --bless --out test/snapshots/compiler compiler/frontend/lexer.mdk")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "  or, family-aware: sh test/snapshot_bless.sh --bless compiler/frontend/lexer.mdk")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))
(DTypeSig false "snapshotHelpText" (TyCon "String"))
(DFunDef false "snapshotHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka snapshot — Per-stage snapshot tests\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka snapshot [--check | --new | --bless] <paths...>\n")) (ELit (LString "                  [--out <dir>] [--stages <a,b,...>] [--isolate]\n")) (ELit (LString "\n")) (ELit (LString "One mode is REQUIRED, and the three are mutually exclusive:\n")) (ELit (LString "  --check   compare against the existing snapshot; write nothing\n")) (ELit (LString "  --new     create a MISSING snapshot; never touch an existing one\n")) (ELit (LString "  --bless   rewrite an EXISTING snapshot; never create one; requires\n")) (ELit (LString "            explicit targets (no whole-suite bless)\n")) (ELit (LString "\n")) (ELit (LString "  --out <dir>       snapshot directory (default derived from MEDAKA_ROOT)\n")) (ELit (LString "  --root <dir>      compiler/stdlib root, overriding MEDAKA_ROOT\n")) (ELit (LString "  --stages a,b,...  restrict to the named stages (default: every stage)\n")) (ELit (LString "  --isolate         run one process per fixture (debug aid for a crasher)\n")) (ELit (LString "\n")) (ELit (LString "  --worker          INTERNAL, not for direct use: the supervisor re-spawns\n")) (ELit (LString "                    this binary with --worker to render one batch in a child\n")) (ELit (LString "                    process, so a fixture that crashes the renderer does not\n")) (ELit (LString "                    take the run down. Documented because the verb parses it\n")) (ELit (LString "                    (an undocumented arm is a lie by omission), not because\n")) (ELit (LString "                    you should type it.\n")) (ELit (LString "\n")) (ELit (LString "A path may be a file or directory (recursively expanded).\n")))))
(DTypeSig false "snapshotArgSpec" (TyCon "ArgSpec"))
(DFunDef false "snapshotArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "snapshot"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "compare against the existing snapshot; write nothing"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--new")))) (ELit (LString "create a MISSING snapshot; never touch an existing one"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--bless")))) (ELit (LString "rewrite an EXISTING snapshot; requires explicit targets"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--isolate")))) (ELit (LString "run one process per fixture"))) (EApp (EVar "internal") (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--worker")))) (ELit (LString "INTERNAL: render one batch in a child process")))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")))) (ELit (LString "DIR"))) (ELit (LString "snapshot directory"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--root")))) (ELit (LString "DIR"))) (ELit (LString "compiler/stdlib root, overriding MEDAKA_ROOT"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--stages")))) (ELit (LString "a,b,..."))) (ELit (LString "restrict to the named stages")))))))
(DTypeSig false "runSnapshotCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runSnapshotCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "snapshotArgSpec")) (EVar "argv0"))) (DoLet false false (PVar "root") (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--root"))) (EVar "a")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))))) (DoLet false false (PVar "sel") (EApp (EVar "snapshotStages") (EVar "a"))) (DoLet false false (PVar "targets") (EFieldAccess (EVar "a") "positionals")) (DoExpr (EApp (EApp (EVar "assertBlessIsScoped") (EApp (EApp (EVar "flag") (ELit (LString "--bless"))) (EVar "a"))) (EVar "targets"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EApp (EVar "assertSnapshotTargetsExist") (EVar "files"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "files")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka snapshot [--check|--new|--bless] [--out <dir>] [--stages <a,b,…>] <paths...>")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--worker"))) (EVar "a")) (EApp (EApp (EApp (EVar "runSnapshotWorker") (EVar "root")) (EVar "sel")) (EVar "files")) (EMatch (EApp (EVar "snapshotMode") (EVar "a")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: pass --check, --new or --bless; exactly one mode is required")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Some" (PVar "mode")) () (EBlock (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSnapshotSupervisor") (EVar "root")) (EVar "mode")) (EApp (EApp (EVar "flag") (ELit (LString "--isolate"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a"))) (EVar "sel")) (EVar "files"))) (DoExpr (EIf (EVar "ok") (ELit LUnit) (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))))
(DTypeSig false "snapshotMode" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "SnapMode")))))
(DFunDef false "snapshotMode" ((PVar "a")) (EBlock (DoLet false false (PVar "modes") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "flag") (EVar "f")) (EVar "a")))) (EListLit (ELit (LString "--check")) (ELit (LString "--new")) (ELit (LString "--bless"))))) (DoExpr (EMatch (EVar "modes") (arm (PList (PLit (LString "--check"))) () (EApp (EVar "Some") (EVar "SnapCheck"))) (arm (PList (PLit (LString "--new"))) () (EApp (EVar "Some") (EVar "SnapNew"))) (arm (PList (PLit (LString "--bless"))) () (EApp (EVar "Some") (EVar "SnapBless"))) (arm (PList) () (EVar "None")) (arm (PVar "many") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka snapshot: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "many")))) (ELit (LString " are mutually exclusive; pass one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EVar "None"))))))))
(DTypeSig false "snapshotStages" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "snapshotStages" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--stages"))) (EVar "a")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "spec")) () (EMatch (EApp (EVar "parseStages") (EVar "spec")) (arm (PCon "Ok" (PVar "names")) () (EVar "names")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka snapshot: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EListLit))))))))
(DTypeSig false "replArgSpec" (TyCon "ArgSpec"))
(DFunDef false "replArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "repl"))) (EListLit (EApp (EApp (EApp (EVar "oneOf") (EListLit (ELit (LString "--engine")))) (EListLit (ELit (LString "eval")) (ELit (LString "vm")))) (ELit (LString "evaluation engine (default: vm)"))))))
(DTypeSig false "replUsageLine" (TyCon "String"))
(DFunDef false "replUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka repl — Start the interactive REPL\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka repl     Start an interactive session that reads expressions\n")) (ELit (LString "                 from stdin, evaluates them, and prints results until\n")) (ELit (LString "                 stdin closes (EOF) or you enter :quit.\n")) (ELit (LString "\n")) (ELit (LString "Options:\n")) (ELit (LString "  --engine eval|vm   evaluation engine (default: vm)\n")))))
(DTypeSig false "judgeReplCwd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust"))))
(DFunDef false "judgeReplCwd" ((PVar "stdlibDir")) (EApp (EVar "orExit") (EApp (EVar "judgeReplProject") (EVar "stdlibDir"))))
(DTypeSig false "runReplCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runReplCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "replUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runReplCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "replUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runReplCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "replArgSpec")) (EVar "argv"))) (DoExpr (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "startRepl") (EBinOp "/=" (EApp (EApp (EVar "lastValue") (ELit (LString "--engine"))) (EVar "a")) (EApp (EVar "Some") (ELit (LString "eval")))))) (arm (PCons (PVar "stray") PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "replArgSpec")) (EVar "stray")))) (DoExpr (EApp (EVar "dieMsg") (EVar "replUsageLine")))))))))
(DTypeSig false "startRepl" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "startRepl" ((PVar "session")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "trusted") (EApp (EVar "judgeReplCwd") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (ELam ((PVar "prelude")) (ELet false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (ELet false (PVar "preludeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "initSession") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "trusted")) (ELet false PWild (EApp (EApp (EVar "takeShippedPrelude") (EVar "unstaged")) (EVar "prelude")) (EIf (EVar "session") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openHost") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EVar "prelude")) (EVar "trusted"))) (ELam ((PVar "host")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "newSession") (EVar "host"))) (ELam ((PVar "opened")) (EApp (EVar "Ok") (EApp (EApp (EVar "sessionLoop") (EVar "host")) (EVar "opened"))))))) (EApp (EVar "Ok") (EApp (EVar "replLoop") (ELit LUnit))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "lspArgSpec" (TyCon "ArgSpec"))
(DFunDef false "lspArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "lsp"))) (EListLit)))
(DTypeSig false "lspUsageLine" (TyCon "String"))
(DFunDef false "lspUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka lsp — Run the Language Server Protocol server over stdio\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka lsp     Start the server; it reads JSON-RPC requests from stdin\n")) (ELit (LString "                 and writes responses to stdout until stdin closes (EOF).\n")) (ELit (LString "                 This is the normal, correct behavior for an LSP stdio\n")) (ELit (LString "                 server — it is not supposed to be interactive.\n")))))
(DTypeSig false "runLspCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLspCmd" ((PList)) (EApp (EVar "runLspServerFromEnv") (ELit LUnit)))
(DFunDef false "runLspCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "lspUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runLspCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "lspUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runLspCmd" ((PCons (PVar "bad") PWild)) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "lspArgSpec")) (EVar "bad")))) (DoExpr (EApp (EVar "dieMsg") (EVar "lspUsageLine")))))
(DTypeSig false "runLspServerFromEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLspServerFromEnv" (PWild) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "runServer") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EVar "medakaVersion"))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "mcpArgSpec" (TyCon "ArgSpec"))
(DFunDef false "mcpArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "mcp"))) (EListLit)))
(DTypeSig false "mcpUsageLine" (TyCon "String"))
(DFunDef false "mcpUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka mcp — Run the MCP server over stdio (JSON-RPC for agents)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka mcp     Start the server; it reads JSON-RPC requests from stdin\n")) (ELit (LString "                 and writes responses to stdout until stdin closes (EOF).\n")) (ELit (LString "                 This is the normal, correct behavior for an MCP stdio\n")) (ELit (LString "                 server — it is not supposed to be interactive.\n")))))
(DTypeSig false "runMcpCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runMcpCmd" ((PList)) (EApp (EVar "runMcpServerFromEnv") (ELit LUnit)))
(DFunDef false "runMcpCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "mcpUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runMcpCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "mcpUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runMcpCmd" ((PCons (PVar "bad") PWild)) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "mcpArgSpec")) (EVar "bad")))) (DoExpr (EApp (EVar "dieMsg") (EVar "mcpUsageLine")))))
(DTypeSig false "runMcpServerFromEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runMcpServerFromEnv" (PWild) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "runMcpServer") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EVar "buildSources")) (EVar "medakaVersion"))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "run_cmd") ((mem "runRunCmd" false) (mem "runHelpText" false) (mem "runVmProbeCmd" false) (mem "readPolicyFile" false) (mem "remarkJudged" false))))
(DUse false (UseGroup ("tools" "emitter_cmd") ((mem "runEmitter" false))))
(DUse false (UseGroup ("driver" "version") ((mem "medakaVersion" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "reportTrees" false) (mem "reportDecls" false) (mem "takeShippedPrelude" false) (mem "flushStaleNoticeProse" false) (mem "dieMsg" false) (mem "orExit" false) (mem "emitWarningLines" false) (mem "locatedProjectDiags" false))))
(DUse false (UseGroup ("tools" "run_args") ((mem "runFlagGiven" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestSelector" true) (mem "InvocationProtocol" true))))
(DUse false (UseGroup ("tools" "check") ((mem "checkModulesReport" false))))
(DUse false (UseGroup ("tools" "snapshot") ((mem "runSnapshotWorker" false) (mem "runSnapshotSupervisor" false) (mem "parseStages" false) (mem "SnapMode" true))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false) (mem "FmtMode" true))))
(DUse false (UseGroup ("tools" "gate_cmd") ((mem "gateHelpText" false) (mem "runGateCmd" false))))
(DUse false (UseGroup ("tools" "interface_cmd") ((mem "interfaceHelpText" false) (mem "runInterfaceCmd" false))))
(DUse false (UseGroup ("tools" "new_cmd") ((mem "runNewCmd" false))))
(DUse false (UseGroup ("tools" "fetch_cmd") ((mem "runFetch" false) (mem "fetchHelpText" false) (mem "fetchArgSpec" false))))
(DUse false (UseGroup ("tools" "add_cmd") ((mem "runAdd" false) (mem "addHelpText" false) (mem "addArgSpec" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "BuildTarget" true) (mem "BuildPaths" true) (mem "BuildOptions" true) (mem "defaultBuildOptions" false) (mem "ppBuildReport" false) (mem "runBuild" false) (mem "emitRtObj" false) (mem "emitPreludeObj" false) (mem "defaultMedakaRoot" false) (mem "readPreludeSources" false) (mem "linkedLibraries" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "PreludeInputs" true) (mem "SideFile" true) (mem "staleLine" false) (mem "shippedInputs" false) (mem "checkPreludeElab" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false) (mem "seedCheckedLibraries" false) (mem "seedNamedLibraries" false) (mem "stdlibModuleParser" false) (mem "stdlibPartParser" false) (mem "servedFromHeads" false) (mem "readAsLoaded" false) (mem "noticeOnce" false) (mem "newPartLoad" false) (mem "loadAfter" false) (mem "PartLoad" true) (mem "servedHeadsUnlessProfile" false) (mem "partialPaths" false) (mem "noStoredHeads" false) (mem "headedAmong" false) (mem "headsBefore" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "SyntaxPart" true))))
(DUse false (UseGroup ("driver" "module_store") ((mem "ModuleStore" true) (mem "CheckPending" true) (mem "checkMadeBy" false) (mem "checkStoreOfEnv" false) (mem "seedCheckStore" false) (mem "persistChecked" false) (mem "persistBodies" false) (mem "keepHeads" false) (mem "storedHeads" false) (mem "savedObserved" false) (mem "ObservedAsk" true))))
(DUse false (UseGroup ("driver" "source_closure") ((mem "noteMakers" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "dedup" false) (mem "initList" false) (mem "reverseL" false) (mem "testFileSuffix" false) (mem "joinNl" false) (mem "joinWith" false) (mem "splitNl" false) (mem "startsWith" false) (mem "endsWith" false) (mem "filterList" false) (mem "contains" false) (mem "listLen" false) (mem "schemeLineName" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageCountInit" false) (mem "stageDump" false) (mem "stageExit" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omLookup" false) (mem "omKeys" false) (mem "omSize" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" false))))
(DUse false (UseGroup ("support" "path") ((mem "asArgument" false) (mem "baseOf" false) (mem "chopExt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false) (mem "hostTextAt" false) (mem "pathFailure" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false) (mem "emitTotal" false) (mem "perfArm" false) (mem "emitAbortTotal" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "last" false) (mem "zipWith" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false) (mem "selectProjectProfile" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true) (mem "sourceFingerprint" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "Backend" true) (mem "buildableNames" false) (mem "lookupProfile" false) (mem "profileBackend" false) (mem "profileName" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "ppTargetDiag" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "checkTargetJson" false) (mem "checkTargetRefusal" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "trimAscii" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "internal" false) (mem "oneOf" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false) (mem "lastValue" false) (mem "flagValues" false) (mem "unknownFlagMessage" false) (mem "usageExitCode" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "letBindName" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "Expr" true) (mem "Loc" true) (mem "LetBind" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositions" false) (mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "TrustClasses" false) (mem "moduleTrusted" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "parsedTarget" false) (mem "parseTargetResult" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false) (mem "loadProgramFilesUsing" false) (mem "heldSourceOverride" false) (mem "readOnceFault" false) (mem "readSourceE" false) (mem "readTargetE" false) (mem "readKeptTarget" false) (mem "typedFile" false) (mem "targetSearchRoots" false) (mem "sourceNotUtf8Message" false) (mem "dropPathTriple" false) (mem "modIdToPath" false) (mem "findProjectRoot" false) (mem "foreignFiles" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "stdlibOwnership" false) (mem "EntryTrust" false) (mem "loadedSourceOf" false) (mem "loadedSourceDigest" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" true) (mem "envelopeWithNotes" false) (mem "entryParseErrorText" false) (mem "loadFailureText" false) (mem "ppParseError" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckFiles" true) (mem "ppDiagOrBare" false) (mem "frontProgramOf" false) (mem "CheckDrive" true) (mem "CheckDump" true) (mem "frontEnd" false) (mem "checkFrontDrive" false) (mem "checkFrontDriveWith" false) (mem "ChainSteps" true) (mem "rawPassRows" false) (mem "FrontProgram" true) (mem "FrontInput" true) (mem "FrontPolicy" true) (mem "FrontOutput" true) (mem "StoredModules" true) (mem "noStoredModules" false) (mem "FrontDriveIn" true) (mem "ppDiagCliSrc" false) (mem "ppDiagCliLines" false) (mem "mainEntryError" false) (mem "ppMainEntryError" false) (mem "readFileSafe" false) (mem "ppDiagBuckets" false) (mem "stdlibExportsReader" false) (mem "srcLinesArr" false) (mem "Diag" true) (mem "DiagId" true) (mem "diagIdIsSyntax" false) (mem "Severity" true) (mem "Severity" true) (mem "cjAllToJson" false) (mem "pendingStaleNotice" false) (mem "sourceReadDiag" false) (mem "pendingEnvelopeExtras" false) (mem "checkJsonFileParts" false) (mem "emitOverrideNotes" false) (mem "siblingPairsOf" false) (mem "CheckJson" true) (mem "ppCheckJson" false) (mem "diagIsError" false) (mem "diagIsWarn" false) (mem "joinedOrNone" false) (mem "readDiagSrc" false) (mem "renderTripleErrors" false) (mem "renderTripleWarnings" false) (mem "residualOrGeneric" false) (mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false) (mem "parse" false "parseJson") (mem "asString" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" true) (mem "tcCode" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" true))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedMainInputs" false) (mem "valueMainCandidate" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "currentEvalFile" false) (mem "modulePathMap" false) (mem "runJsonMode" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReport" false) (mem "runTestOne" false))))
(DUse false (UseGroup ("tools" "test_json") ((mem "cliGradedTestReportOk" false) (mem "cliGradedTestReportJson" false) (mem "cliSeedOnFailure" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "testHelpText" false) (mem "testArgSpec" false) (mem "parseTestEngines" false) (mem "parseTestCasesFlag" false) (mem "parseTestIntFlag" false) (mem "parseTestQuiet" false) (mem "adoptTestPolicy" false) (mem "Report" true) (mem "PhaseScope" true) (mem "TestOptions" true))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" false))))
(DUse false (UseGroup ("tools" "test_seed") ((mem "initTestSeed" false) (mem "printTestSeedLine" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "filterMatchedNothing" false) (mem "filterMatchedNothingText" false) (mem "selectedCounts" false))))
(DUse false (UseGroup ("tools" "test_walk") ((mem "checkTestMdkRoster" false) (mem "testFilesGo" false) (mem "unenteredNote" false) (mem "WalkOutcome" true))))
(DUse false (UseGroup ("tools" "test_worker") ((mem "runEvalWorker" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true) (mem "testSeedRef" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "seedPropRng" false) (mem "PropRequest" true))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRequest" true))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true))))
(DUse false (UseGroup ("tools" "repl") ((mem "initSession" false) (mem "judgeReplProject" false) (mem "replLoop" false))))
(DUse false (UseGroup ("tools" "repl_vm") ((mem "openHost" false) (mem "newSession" false) (mem "sessionLoop" false))))
(DUse false (UseGroup ("tools" "lsp") ((mem "runServer" false))))
(DUse false (UseGroup ("tools" "mcp") ((mem "checkChangedText" false) (mem "runMcpServer" false))))
(DUse false (UseGroup ("tools" "index_maker") ((mem "indexMadeBy" false))))
(DUse false (UseGroup ("tools" "test_record") ((mem "TestRecord" false) (mem "closeTestRecord" false) (mem "openTestRecord" false) (mem "recordSelected" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "runDoc" false) (mem "docHelpText" false) (mem "docArgSpec" false) (mem "ModuleDoc" false) (mem "computeModuleDoc" false) (mem "docParseError" false) (mem "mdName" false) (mem "renderModulePage" false) (mem "renderIndex" false) (mem "renderInventory" false) (mem "rebucketLibraryImpls" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "StdlibIndex" false) (mem "StdlibIndexError" true) (mem "indexForRun" false) (mem "allRuleNames" false) (mem "splitLintNames" false))))
(DUse false (UseGroup ("tools" "lint_cache") ((mem "storeEntries" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "LintBaseline" false) (mem "LintExempt" false) (mem "noExempt" false) (mem "readLintBaseline" false) (mem "readLintExempt" false) (mem "renderLintBaseline" false))))
(DUse false (UseGroup ("tools" "codemod") ((mem "findCodemod" false) (mem "codemodMk" false) (mem "codemodWarnDecls" false) (mem "codemodListing" false) (mem "codemodSource" false) (mem "CodeMode" true) (mem "CodemodFault" true))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "explainRule" false) (mem "lintCacheCtx" false) (mem "lintHelpText" false) (mem "renderRuleRowsJson" false) (mem "renderRuleRowsNames" false) (mem "renderRuleRowsText" false) (mem "rulesPageMarkdown" false) (mem "selectRuleRows" false) (mem "runLintJsonCmd" false) (mem "lintFilesToDiagTriples" false) (mem "baselineFileCodes" false) (mem "runProjectReport" false) (mem "resolveLintTargets" false) (mem "lintFilesGo" false) (mem "LintRun" true) (mem "inactiveInternalRuleUse" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "lintTargetExists" false) (mem "expandLintTarget" false) (mem "expandTestTarget" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DUse false (UseGroup ("tools" "probe_group") ((mem "runGroupBuildCmd" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "absoluteIn" false) (mem "manifestRemarks" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "runCheckPolicy" false) (mem "PolicyAsked" true) (mem "PolicyOutcome" true) (mem "Sample" true) (mem "sampleReport" false) (mem "sampleRunEnv" false) (mem "samplePolicyEnv" false) (mem "askedPolicy" false) (mem "runManifest" false) (mem "ManifestArgs" true) (mem "analyzeProgramReport" false) (mem "EntryAnalysis" true) (mem "linkedRemarks" false))))
(DTypeSig false "medakaVersionString" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "medakaVersionString" (PWild) (EBlock (DoLet false false (PVar "commit") (EApp (EVar "buildCommit") (ELit LUnit))) (DoLet false false (PVar "date") (EApp (EVar "buildDate") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "commit") (ELit (LString ""))) (EBinOp "==" (EVar "date") (ELit (LString "")))) (EBinOp "++" (ELit (LString "medaka ")) (EVar "medakaVersion")) (EIf (EBinOp "==" (EVar "commit") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " (built "))) (EApp (EVar "$core.display") (EVar "date"))) (ELit (LString ")"))) (EIf (EBinOp "==" (EVar "date") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "medakaVersion"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ", built "))) (EApp (EVar "$core.display") (EVar "date"))) (ELit (LString ")")))))))))
(DTypeSig false "printVersion" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVersion" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "medakaVersionString") (ELit LUnit))))
(DTypeSig false "liveSourceFingerprint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "liveSourceFingerprint" ((PVar "root")) (EBlock (DoLet false false (PVar "script") (EApp (EVar "stringConcat") (EListLit (ELit (LString "command -v perl >/dev/null 2>&1 || exit 7; cd \"")) (EVar "root") (ELit (LString "\" && { find -H compiler -name '*.mdk' -not -name '*_test.mdk' -print;")) (ELit (LString " find -H stdlib -name '*.mdk' -not -name '*_test.mdk' -print; } | LC_ALL=C sort")) (ELit (LString " | perl -ne 'chomp; print \"$_\\n\"; open F,\"<\",$_ or next; local $/; my $c=<F>; print $c if defined $c; close F' 2>/dev/null")) (ELit (LString " | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; elif command -v shasum >/dev/null 2>&1; then shasum -a 256; else cksum; fi; }")) (ELit (LString " | cut -d' ' -f1"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "h") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "h") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "h")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "buildSources" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))))
(DFunDef false "buildSources" (PWild) (EBlock (DoLet false false (PVar "baked") (EApp (EVar "buildFingerprint") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "baked") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "compilerDir")))) (EVar "UnknownSources") (EMatch (EApp (EApp (EVar "sourceFingerprint") (EVar "root")) (EVar "liveSourceFingerprint")) (arm (PCon "None") () (EVar "UnknownSources")) (arm (PCon "Some" (PVar "live")) () (EIf (EBinOp "==" (EVar "live") (EVar "baked")) (EVar "MatchingSources") (EApp (EVar "StaleSources") (EVar "compilerDir")))))))))
(DTypeSig false "checkSourceStaleness" (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--eval-worker")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--vm-probe")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--group-probe")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" ((PCon "StaleSources" (PVar "compilerDir")) (PVar "argv")) (EBlock (DoLet false false (PVar "msg") (EBinOp "++" (EBinOp "++" (ELit (LString "warning: this ./medaka was built from compiler source that differs from ")) (EVar "compilerDir")) (ELit (LString "; rebuild with `make medaka`")))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "dieMsg") (EVar "msg")) (EIf (EApp (EVar "envelopeOnStderrInvocation") (EVar "argv")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingStaleNotice")) (EApp (EVar "Some") (EVar "msg")))) (DoExpr (EApp (EApp (EVar "registerEarlyNotice") (EVar "argv")) (EVar "msg")))) (EApp (EVar "ePutStrLn") (EVar "msg")))))))
(DFunDef false "checkSourceStaleness" (PWild PWild) (ELit LUnit))
(DTypeSig false "loadCheckPrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "loadCheckPrelude" ((PVar "prelude")) (EBlock (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EVar "None")) (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))))
(DTypeSig false "seedCheckPrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedCheckPrelude" ((PVar "prelude")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (ELit LUnit))))
(DTypeSig false "unstaged" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "unstaged" (PWild) (EVar "None"))
(DTypeSig false "reportChildTrees" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportChildTrees" ((PVar "prelude")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportTrees") (EVar "None")) (EVar "dieMsg")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))))
(DTypeSig false "envelopeOnStderrInvocation" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "envelopeOnStderrInvocation" ((PCons (PLit (LString "run")) (PVar "rest"))) (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--json"))) (EVar "rest")))
(DFunDef false "envelopeOnStderrInvocation" ((PCons (PLit (LString "test")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "parse") (EVar "testArgSpec")) (EVar "rest")) (arm (PCon "Ok" (PVar "a")) () (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DFunDef false "envelopeOnStderrInvocation" (PWild) (EVar "False"))
(DTypeSig false "registerEarlyNotice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "registerEarlyNotice" ((PCons (PLit (LString "test")) PWild) (PVar "msg")) (EApp (EApp (EVar "setAbortReport") (EVar "msg")) (ELit (LString ""))))
(DFunDef false "registerEarlyNotice" (PWild PWild) (ELit LUnit))
(DTypeSig false "testDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "testDie" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "dieMsg") (EVar "msg")))))
(DTypeSig false "testExit" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "testExit" ((PVar "code")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "stageExit") (EVar "code")))))
(DTypeSig false "main" (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))
(DFunDef false "main" () (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMITTER_MODE"))) (arm (PCon "Some" (PLit (LString "1"))) () (EApp (EVar "runEmitter") (ELit LUnit))) (arm PWild () (EApp (EVar "runNamedVerb") (ELit LUnit)))))
(DTypeSig false "runNamedVerb" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runNamedVerb" ((PLit LUnit)) (EBlock (DoExpr (EApp (EVar "stageCountInit") (ELit LUnit))) (DoLet false false (PVar "sources") (EApp (EVar "buildSources") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "checkSourceStaleness") (EVar "sources")) (EApp (EVar "args") (ELit LUnit)))) (DoExpr (EIf (EBinOp "==" (EVar "sources") (EVar "MatchingSources")) (EApp (EApp (EVar "noteMakers") (EListLit (EVar "indexMadeBy") (EVar "checkMadeBy"))) (EApp (EVar "buildFingerprint") (ELit LUnit))) (ELit LUnit))) (DoExpr (EApp (EVar "runCli") (EVar "sources"))) (DoExpr (EApp (EVar "stageDump") (ELit LUnit)))))
(DTypeSig false "runCli" (TyFun (TyCon "BuildSources") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "runCli" ((PVar "sources")) (EMatch (EApp (EVar "args") (ELit LUnit)) (arm (PList) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "help")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "--help")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "-h")) PWild) () (EApp (EVar "usage") (ELit LUnit))) (arm (PCons (PLit (LString "--version")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "-v")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "version")) PWild) () (EApp (EVar "printVersion") (ELit LUnit))) (arm (PCons (PLit (LString "check")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "checkHelpText")) (EVar "runCheckCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "fmt")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "fmtHelpText")) (EVar "runFmtCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "new")) (PVar "rest")) () (EApp (EVar "runNewCmd") (EVar "rest"))) (arm (PCons (PLit (LString "fetch")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "fetchHelpText")) (EVar "runFetchCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "add")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "addHelpText")) (EVar "runAddCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "build")) (PVar "rest")) () (EApp (EVar "runBuildCmd") (EVar "rest"))) (arm (PCons (PLit (LString "run")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "runHelpText")) (EApp (EVar "runRunCmd") (EBinOp "==" (EVar "sources") (EVar "MatchingSources")))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--vm-probe")) (PVar "rest"))) () (EApp (EApp (EVar "runVmProbeCmd") (EBinOp "==" (EVar "sources") (EVar "MatchingSources"))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--group-probe")) (PVar "rest"))) () (EApp (EVar "runGroupBuildCmd") (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PCons (PLit (LString "--held")) (PCons (PVar "file") (PCons (PVar "text") (PVar "rest"))))) () (EApp (EApp (EVar "runTestCmd") (EApp (EVar "Some") (ERecordCreate "PolicySource" ((fa "psFile" (EVar "file")) (fa "psText" (EVar "text")))))) (EVar "rest"))) (arm (PCons (PLit (LString "test")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "testHelpText")) (EApp (EVar "runTestCmd") (EVar "None"))) (EVar "rest"))) (arm (PCons (PLit (LString "snapshot")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "snapshotHelpText")) (EVar "runSnapshotCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "doc")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "docHelpText")) (EVar "runDocCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "lint")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "lintHelpText")) (EVar "runLintCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "codemod")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "codemodHelpText")) (EVar "runCodemodCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "check-policy")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "checkPolicyHelpText")) (EVar "runCheckPolicyCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "manifest")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "manifestHelpText")) (EVar "runManifestCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "gate")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "gateHelpText")) (EVar "runGateCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "interface")) (PVar "rest")) () (EApp (EApp (EApp (EVar "dispatchSub") (EVar "interfaceHelpText")) (EVar "runInterfaceCmd")) (EVar "rest"))) (arm (PCons (PLit (LString "repl")) (PVar "rest")) () (EApp (EVar "runReplCmd") (EVar "rest"))) (arm (PCons (PLit (LString "lsp")) (PVar "rest")) () (EApp (EVar "runLspCmd") (EVar "rest"))) (arm (PCons (PLit (LString "mcp")) (PVar "rest")) () (EApp (EVar "runMcpCmd") (EVar "rest"))) (arm (PCons (PVar "sub") PWild) () (EApp (EVar "unknownSubcommand") (EMethodRef "sub")))))
(DTypeSig false "dispatchSub" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))
(DFunDef false "dispatchSub" ((PVar "help") PWild (PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EVar "help"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "dispatchSub" ((PVar "help") PWild (PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EVar "help"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "dispatchSub" (PWild (PVar "run") (PVar "rest")) (EApp (EVar "run") (EVar "rest")))
(DTypeSig false "usage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "usage" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka. A functional language compiler\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka                    Show this message\n")) (ELit (LString "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] <file.mdk | -> [args...]   Type-check and run a program\n")) (ELit (LString "  medaka build <file.mdk> [-o <out>] [--keep-ir]  Compile to a native binary (LLVM + clang)\n")) (ELit (LString "  medaka check [--json] [--types] [--allow-internal] <file.mdk>    Type-check without running\n")) (ELit (LString "  medaka test [--native | --engines eval,native,wasm,vm] [--filter <substring>] [--seed <n>] [--cases <n>] [file.mdk]    Run doctests + prop tests (--native runs doctests through a compiled native binary INSTEAD of the interpreter; --engines runs the listed set, exit is the AND; wasm needs MEDAKA_WASM_EMITTER, wasm-tools and node)\n")) (ELit (LString "  medaka doc <file.mdk>     Generate Markdown documentation (one file; required)\n")) (ELit (LString "  medaka lint [paths...]    Lint files/dirs (style rules; --fix, --cache, --disable/--only/--deny=<rules,...>)\n")) (ELit (LString "  medaka codemod <name> [flags] [paths...]  Apply a named source-preserving AST transform (--write/--stdout)\n")) (ELit (LString "  medaka snapshot [--check|--new|--bless] [paths...]  Per-stage snapshot tests (--out <dir>, --stages <a,b,..>)\n")) (ELit (LString "  medaka fmt [paths...]     Report unformatted files (default; use --write to rewrite in place)\n")) (ELit (LString "  medaka new <name>         Scaffold a new project directory\n")) (ELit (LString "  medaka fetch [<path>]     Fetch the git dependencies of a project into the package cache\n")) (ELit (LString "  medaka add <url>[@<ref>]  Pin a git dependency in the project's medaka.toml and fetch it\n")) (ELit (LString "  medaka repl               Start an interactive REPL (reads stdin until EOF or :quit)\n")) (ELit (LString "  medaka lsp                Run the language server over stdio\n")) (ELit (LString "  medaka mcp                Run the MCP server over stdio (JSON-RPC for agents)\n")) (ELit (LString "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]  Check a plugin's inferred effects against a policy\n")) (ELit (LString "  medaka manifest <file.mdk> [--fn name]  Emit the verified capability manifest as TOML\n")) (ELit (LString "  medaka gate list [<selector>...] [--json]  Query the gate registry (test/gates.toml)\n")) (ELit (LString "  medaka gate run [<selector>...] [--dry-run]  Run the selected gates\n")) (ELit (LString "  medaka interface write|verify <module.mdk>, show <file.mdki>  Write, show or verify the prelude interface file\n")) (ELit (LString "  medaka help               Show this message\n")) (ELit (LString "  medaka --version          Show the compiler version\n"))))))
(DTypeSig false "unknownSubcommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "unknownSubcommand" ((PVar "sub")) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka: unknown subcommand `")) (EApp (EVar "$core.display") (EMethodRef "sub"))) (ELit (LString "`; run `medaka help` for the list of subcommands")))))
(DTypeSig false "checkHelpText" (TyCon "String"))
(DFunDef false "checkHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka check — Type-check a file without running it\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka check [--json] [--types] [--allow-internal] <file.mdk>\n")) (ELit (LString "  medaka check --changed [--since <rev>]\n")) (ELit (LString "\n")) (ELit (LString "  --json            emit the {\"files\":[...]} structured-diagnostics\n")) (ELit (LString "                    envelope instead of human text\n")) (ELit (LString "  --types           show the full inferred-scheme dump, prelude included\n")) (ELit (LString "                    (default: only your own top-level bindings; no effect\n")) (ELit (LString "                    under --json — the envelope carries diagnostics, not\n")) (ELit (LString "                    scheme dumps)\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --target <name>   refuse a program whose `main` performs a label this\n")) (ELit (LString "                    target profile does not grant (default: [target] in\n")) (ELit (LString "                    medaka.toml, else no target check)\n")) (ELit (LString "  --changed         check the .mdk files under this directory that differ\n")) (ELit (LString "                    from the last commit or are untracked, each with the\n")) (ELit (LString "                    files of its project that depend on it; takes no file\n")) (ELit (LString "                    and no other flag than --since\n")) (ELit (LString "  --since <rev>     with --changed: the commit to compare with (default:\n")) (ELit (LString "                    HEAD)\n")) (ELit (LString "\n")) (ELit (LString "A check of one file keeps what it found of each module that checked clean,\n")) (ELit (LString "and the next check does not check that module again while its text and what\n")) (ELit (LString "it reads of its imports are unchanged. The store is check/ under\n")) (ELit (LString "$MEDAKA_CACHE_DIR, else $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka;\n")) (ELit (LString "MEDAKA_CHECK_STORE=<dir> names another, MEDAKA_NO_CHECK_STORE=1 turns it off.\n")))))
(DTypeSig false "checkArgSpec" (TyCon "ArgSpec"))
(DFunDef false "checkArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "check"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--types")))) (ELit (LString "show the full inferred-scheme dump"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile `main` must fit"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--changed")))) (ELit (LString "check the files that differ from the last commit, with the files that depend on them"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--since")))) (ELit (LString "REV"))) (ELit (LString "with --changed: the commit to compare with")))))))
(DTypeSig false "runCheckChangedCmd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckChangedCmd" ((PVar "since")) (EBlock (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (ELit (LString "stdlib")))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EApp (EApp (EApp (EVar "checkChangedText") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EVar "since")))))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check --changed: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "hasError"))) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "text"))) (DoExpr (EIf (EVar "hasError") (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig false "runCheckCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "checkArgSpec")) (EVar "argv"))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoLet false false (PVar "typesMode") (EApp (EApp (EVar "flag") (ELit (LString "--types"))) (EVar "a"))) (DoLet false false (PVar "manyFlags") (ERecordCreate "CheckFlags" ((fa "cfTypes" (EVar "typesMode")) (fa "cfArgs" (EBinOp "++" (EBinOp "++" (EIf (EVar "typesMode") (EListLit (ELit (LString "--types"))) (EListLit)) (EIf (EVar "allowInternal") (EListLit (ELit (LString "--allow-internal"))) (EListLit))) (EMatch (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")) (arm (PCon "Some" (PVar "t")) () (EListLit (ELit (LString "--target")) (EVar "t"))) (arm (PCon "None") () (EListLit)))))))) (DoLet false false (PVar "since") (EApp (EApp (EVar "lastValue") (ELit (LString "--since"))) (EVar "a"))) (DoLet false false (PVar "changedMode") (EApp (EApp (EVar "flag") (ELit (LString "--changed"))) (EVar "a"))) (DoLet false false (PVar "hasOther") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "jsonMode") (EVar "typesMode")) (EVar "allowInternal")) (EApp (EVar "isSome") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "a") "positionals"))))) (DoExpr (EMatch (EFieldAccess (EVar "a") "positionals") (arm PWild ((GBool (EBinOp "&&" (EApp (EVar "isSome") (EVar "since")) (EApp (EVar "not") (EVar "changedMode"))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --since goes with --changed")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EBinOp "&&" (EVar "changedMode") (EVar "hasOther")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --changed takes no file and no other flag than --since")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EVar "changedMode"))) (EApp (EVar "runCheckChangedCmd") (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EVar "since")))) (arm (PList) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EVar "runCheckProjectCmd") (EVar "manyFlags"))) (arm (PList (PVar "target")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "jsonMode")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "target")))))) (EApp (EApp (EVar "runCheckManyTargets") (EVar "manyFlags")) (EListLit (EVar "target")))) (arm (PCons PWild (PCons PWild PWild)) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EApp (EVar "runCheckManyTargets") (EVar "manyFlags")) (EFieldAccess (EVar "a") "positionals"))) (arm (PList (PVar "typed")) () (EBlock (DoLet false false (PVar "target") (EApp (EVar "typedFile") (EVar "typed"))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a"))) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoExpr (EApp (EVar "loadCheckPrelude") (EVar "prelude"))) (DoLet false false (PVar "notice") (EApp (EVar "noticeOnce") (ELam ((PVar "msg")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EVar "None")) (EApp (EVar "Some") (EVar "msg")))))) (DoLet false false (PVar "parseModule") (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (DoExpr (EIf (EVar "jsonMode") (EBlock (DoLet false false PWild (EIf (EVar "typesMode") (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --types has no effect under --json; the envelope carries no scheme dump"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runCheckJsonCmd") (ERecordCreate "CheckFiles" ((fa "cfParse" (EVar "parseModule")) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (EApp (EApp (EVar "seedCheckedLibraries") (EVar "dieMsg")) (EVar "prelude"))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (EVar "perfOn")) (EVar "perfT0")) (EVar "allowInternal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir")))) (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "check"))) (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "tsrc")) () (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "tsrc"))) (DoLet false false (PVar "parts") (EApp (EVar "newPartLoad") (ELit LUnit))) (DoLet false false (PVar "kept") (EMatch (EApp (EVar "checkStoreOfEnv") (ELit LUnit)) (arm (PCon "Ok" (PVar "found")) () (EIf (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EVar "found") (EVar "None"))) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EVar "msg"))) (DoExpr (EVar "None")))))) (DoLet false false (PVar "missed") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "headsParser") (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stdlibPartParser") (EVar "HeadsPart")) (EApp (EApp (EApp (EVar "option") (EVar "noStoredHeads")) (ELam ((PVar "store")) (EApp (EApp (EVar "storedHeads") (EVar "store")) (EVar "missed")))) (EVar "kept"))) (EVar "target")) (EVar "parts")) (EVar "notice")) (EVar "prelude"))) (arm (PCon "Some" PWild) () (EVar "parseModule")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EVar "headsParser")) (EVar "held")) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (arm (PCon "Ok" (PTuple (PVar "first") (PVar "notes"))) () (EBlock (DoExpr (EApp (EVar "emitOverrideNotes") (EVar "notes"))) (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "first"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "first")))))) (DoLet false true (PVar "again") (ELam ((PVar "keep")) (ELam ((PVar "from")) (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EApp (EApp (EApp (EVar "loadAfter") (EVar "parts")) (EVar "keep")) (EVar "parseModule"))) (EApp (EApp (EVar "readAsLoaded") (EVar "from")) (EVar "held"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (DoExpr (EVar "from")))) (arm (PCon "Ok" (PTuple (PVar "whole") PWild)) () (EVar "whole")))))) (DoLet false false (PVar "plan") (EMatch (EVar "kept") (arm (PCon "Some" (PVar "store")) () (EBlock (DoLet false false (PTuple (PVar "libraries") (PVar "named")) (EApp (EApp (EApp (EApp (EApp (EVar "seedNamedLibraries") (EVar "dieMsg")) (EFieldAccess (EVar "store") "stCompiler")) (EVar "prelude")) (EVar "ownedStdlib")) (EVar "first"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "initList") (EVar "first"))) (EApp (EApp (EApp (EApp (EApp (EVar "librariesPlan") (EVar "inputs")) (EVar "libraries")) (EVar "parts")) (EVar "again")) (EVar "first")) (EApp (EApp (EApp (EVar "storePlan") (ERecordCreate "StoreAsk" ((fa "saStore" (EVar "store")) (fa "saPrelude" (EVar "prelude")) (fa "saInputs" (EVar "inputs")) (fa "saLibraries" (EVar "libraries")) (fa "saNamed" (EVar "named")) (fa "saTrusted" (EApp (EApp (EVar "moduleTrusted") (EVar "allowInternal")) (EVar "trusted"))) (fa "saParts" (EVar "parts")) (fa "saMissed" (EVar "missed"))))) (EVar "again")) (EVar "first")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "librariesPlan") (EVar "inputs")) (EApp (EApp (EApp (EApp (EVar "seedCheckedLibraries") (EVar "dieMsg")) (EVar "prelude")) (EVar "ownedStdlib")) (EVar "first"))) (EVar "parts")) (EVar "again")) (EVar "first"))))) (DoLet false false (PVar "perfTLoad") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "load"))) (EBinOp "-" (EVar "perfTLoad") (EVar "perfT0"))) (EVar "target"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkRoute") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "foreignFiles") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EFieldAccess (EVar "plan") "ckLoaded")))) (EVar "plan")) (EVar "inputs")) (EVar "typesMode")) (EVar "allowInternal")) (EVar "trusted")) (EVar "classes")) (EVar "roots")) (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target"))) (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfTLoad"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0"))))))))))))))))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka check [--json] [--types] [--allow-internal] [--target <profile>] [<file.mdk> | <dir> ...]; --json takes one file.mdk")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "runCheckProjectCmd" (TyFun (TyCon "CheckFlags") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckProjectCmd" ((PVar "flags")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: no target given; checking the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "runCheckManyTargets") (EVar "flags")) (EListLit (EVar "root"))))))))))
(DData Private "CheckFlags" () ((variant "CheckFlags" (ConNamed (field "cfTypes" (TyCon "Bool")) (field "cfArgs" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "runCheckManyTargets" (TyFun (TyCon "CheckFlags") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runCheckManyTargets" ((PVar "flags") (PVar "targets")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets")) (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka check: no .mdk files found")))) (arm (PVar "files") () (EBlock (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (EApp (EVar "executablePath") (ELit LUnit))) (EApp (EVar "testJobs") (ELit LUnit))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "check"))) (EFieldAccess (EVar "flags") "cfArgs")) (EListLit (EVar "f"))))) (EVar "files")))) (DoLet false false (PVar "failed") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "not")) (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "checkChildReport") (EFieldAccess (EVar "flags") "cfTypes"))) (EVar "files")) (EVar "results"))))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "files"))) (DoExpr (EIf (EBinOp "==" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): all ok")))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "-- checked ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " file(s): "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " with errors"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))
(DTypeSig false "checkChildReport" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "checkChildReport" ((PVar "types") (PVar "file") (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err")))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "err"))) (DoLet false false (PVar "okLines") (EApp (EApp (EVar "filterList") (EApp (EVar "startsWith") (ELit (LString "-- ")))) (EApp (EVar "splitNl") (EVar "out")))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EVar "types")) (EApp (EVar "putStr") (EVar "out")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "optionOr") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ok")))) (EApp (EVar "last") (EVar "okLines")))))) (DoExpr (EBinOp "==" (EVar "code") (ELit (LInt 0))))))
(DFunDef false "checkChildReport" (PWild (PVar "file") (PCon "Err" (PVar "e"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EVar "False"))))
(DTypeSig false "checkRoute" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "CheckPlan") (TyFun (TyCon "DriveInputs") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TrustClasses") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))))))))
(DFunDef false "checkRoute" ((PVar "foreignOf") (PVar "plan") (PVar "inputs") (PVar "typesMode") (PVar "allowInternal") (PVar "trusted") (PVar "classes") (PVar "roots") (PVar "rsrc") (PVar "csrc") (PVar "tsrc") (PVar "target")) (EBlock (DoLet false false (PVar "program") (EFieldAccess (EVar "plan") "ckProgram")) (DoLet false false (PVar "drive") (EMatch (EFieldAccess (EVar "plan") "ckPending") (arm (PCon "Some" (PVar "seeded")) () (EApp (EApp (EApp (EVar "checkFrontDriveWith") (EApp (EApp (EVar "StoreSteps") (EFieldAccess (EVar "seeded") "cpSeeded")) (EFieldAccess (EVar "seeded") "cpContent"))) (EVar "target")) (EVar "roots"))) (arm (PCon "None") () (EApp (EApp (EVar "checkFrontDrive") (EVar "target")) (EVar "roots"))))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EVar "drive")) (ERecordCreate "FrontInput" ((fa "fiInputs" (EVar "inputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EApp (EApp (EVar "CheckServedLibraries") (EFieldAccess (EVar "plan") "ckServed")) (EFieldAccess (EVar "plan") "ckStored"))) (fa "fiProgram" (EVar "program")))))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "ckPending") (arm (PCon "Some" (PVar "seeded")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "checkedRows") (EFieldAccess (EVar "plan") "ckLoaded")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EApp (EApp (EVar "persistChecked") (EVar "seeded")) (EVar "rows"))) (DoExpr (EApp (EApp (EFieldAccess (EVar "plan") "ckKeep") (EVar "seeded")) (EVar "rows"))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EVar "program") (arm (POr (PCon "FrontFile" (PTuple PWild (PVar "file") (PVar "decls"))) (PCon "FrontNamedFile" PWild (PTuple PWild (PVar "file") (PVar "decls")))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkFileReport") (EVar "typesMode")) (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EVar "file")) (EVar "decls")) (EVar "front"))) (arm (PCon "FrontGraph" (PVar "mods") (PVar "modPairs")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkProjectReport") (EVar "foreignOf")) (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EFieldAccess (EVar "inputs") "diSibling")) (EVar "mods")) (EVar "modPairs")) (EVar "front")))))))
(DData Private "CheckPlan" () ((variant "CheckPlan" (ConNamed (field "ckLoaded" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "ckProgram" (TyCon "FrontProgram")) (field "ckServed" (TyCon "ServedLibraries")) (field "ckStored" (TyCon "StoredModules")) (field "ckPending" (TyApp (TyCon "Option") (TyCon "CheckPending"))) (field "ckKeep" (TyFun (TyCon "CheckPending") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "TcDiag")))) (TyEffect ("IO") None (TyCon "Unit")))))))) ())
(DTypeSig false "librariesPlan" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyCon "PartLoad") (TyFun (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPlan"))))))))
(DFunDef false "librariesPlan" ((PVar "inputs") (PVar "served") (PVar "parts") (PVar "again") (PVar "first")) (EBlock (DoLet false true (PVar "asServed") (ELam ((PVar "whole")) (EApp (EApp (EVar "optionOr") (EVar "whole")) (EApp (EApp (EApp (EVar "servedHeadsUnlessProfile") (EVar "inputs")) (EVar "served")) (EVar "whole"))))) (DoLet false false (PVar "asHeads") (EApp (EVar "partialPaths") (EVar "parts"))) (DoLet false false (PVar "loaded") (EMatch (EApp (EApp (EApp (EApp (EVar "servedFromHeads") (EVar "inputs")) (EVar "served")) (EVar "asHeads")) (EVar "first")) (arm (PCon "Some" (PVar "heads")) () (EVar "heads")) (arm (PCon "None") ((GBool (EApp (EMethodRef "isEmpty") (EVar "asHeads")))) (EApp (EVar "asServed") (EVar "first"))) (arm (PCon "None") () (EApp (EVar "asServed") (EApp (EApp (EVar "again") (ELam (PWild) (EVar "False"))) (EVar "first")))))) (DoExpr (ERecordCreate "CheckPlan" ((fa "ckLoaded" (EVar "loaded")) (fa "ckProgram" (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EListLit))) (fa "ckServed" (EVar "served")) (fa "ckStored" (EVar "noStoredModules")) (fa "ckPending" (EVar "None")) (fa "ckKeep" (ELam (PWild PWild) (ELit LUnit))))))))
(DData Private "StoreAsk" () ((variant "StoreAsk" (ConNamed (field "saStore" (TyCon "ModuleStore")) (field "saPrelude" (TyCon "PreludeInputs")) (field "saInputs" (TyCon "DriveInputs")) (field "saLibraries" (TyCon "ServedLibraries")) (field "saNamed" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "saTrusted" (TyFun (TyCon "String") (TyCon "Bool"))) (field "saParts" (TyCon "PartLoad")) (field "saMissed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig false "storePlan" (TyFun (TyCon "StoreAsk") (TyFun (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPlan"))))))
(DFunDef false "storePlan" ((PVar "ask") (PVar "again") (PVar "first")) (EBlock (DoLet false false (PVar "inputs") (EFieldAccess (EVar "ask") "saInputs")) (DoLet false false (PVar "named") (EFieldAccess (EVar "ask") "saNamed")) (DoLet false false (PVar "loadedIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "first"))) (EVar "omEmpty"))) (DoLet false true (PVar "askOf") (ELam ((PTuple (PVar "mid") (PVar "path") (PVar "decls"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (ERecordCreate "ObservedAsk" ((fa "oaModule" (EVar "mid")) (fa "oaSource" (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (fa "oaImports" (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls")))) (fa "oaOwned" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (fa "oaSibling" (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test")))) (EVar "loadedIds"))) (fa "oaTrusted" (EApp (EFieldAccess (EVar "ask") "saTrusted") (EVar "mid"))))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (DoLet false true (PVar "inPart") (ELam (PWild) (EApp (EApp (EVar "omFromNames") (EApp (EVar "partialPaths") (EFieldAccess (EVar "ask") "saParts"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "keepHeads") (EFieldAccess (EVar "ask") "saStore")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "ask") "saMissed"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))))) (EMatch (ETuple (EApp (EVar "loadedSourceOf") (EVar "path")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "ask") "saParts") "plWhole")))) (arm (PTuple (PCon "Some" (PVar "src")) (PCon "Some" (PTuple PWild (PVar "decls")))) () (EListLit (ETuple (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src")) (EVar "decls")))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))) (EApp (EVar "initList") (EVar "first"))))) (DoLet false false (PVar "stored") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "digests") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "stored")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))))) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "mid") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "asked")) (EIf (EFieldAccess (EVar "asked") "oaOwned") (EVar "None") (EApp (EApp (EApp (EVar "savedObserved") (EFieldAccess (EVar "ask") "saStore")) (EFieldAccess (EVar "ask") "saPrelude")) (EVar "asked"))))) (EApp (EVar "askOf") (EVar "m")))))) (arm PWild () (EVar "None"))))) (EVar "first"))) (DoLet false false (PVar "saved") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple PWild (PVar "mid") (PVar "digest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "mid") (EVar "d")))) (EVar "digest")))) (EVar "digests"))) (EVar "omEmpty"))) (DoLet false false (PVar "undigested") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "path") PWild (PVar "digest"))) (EIf (EApp (EVar "isNone") (EVar "digest")) (EApp (EVar "Some") (EVar "path")) (EVar "None")))) (EVar "digests"))) (EVar "omEmpty"))) (DoLet false false (PVar "second") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "undigested")) (ELit (LInt 0))) (EVar "first") (EApp (EApp (EVar "again") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "undigested"))))) (EVar "first")))) (DoLet false true (PVar "inPartIds") (ELam ((PVar "loaded")) (EBlock (DoLet false false (PVar "part") (EApp (EVar "inPart") (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "loaded")))))) (DoLet false false (PVar "program") (EApp (EApp (EVar "frontProgramOf") (EVar "second")) (EApp (EVar "inPartIds") (EVar "second")))) (DoLet false false (PVar "pending") (EMatch (EVar "program") (arm (PCon "FrontGraph" (PVar "loaded") (PVar "pairs")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedCheckStore") (EFieldAccess (EVar "ask") "saStore")) (EFieldAccess (EVar "ask") "saPrelude")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EVar "named")) (EVar "saved")) (EFieldAccess (EVar "ask") "saTrusted")) (EVar "loaded")) (EVar "pairs")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (ELam ((PVar "seeded")) (EFieldAccess (EVar "seeded") "cpBodies"))) (EVar "pending"))) (DoLet false false (PVar "headed") (EApp (EApp (EApp (EVar "headedAmong") (EVar "inputs")) (ELam ((PVar "mid")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "bodies")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned"))))))) (EVar "second"))) (DoLet false false (PVar "part") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "unserved") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (EApp (EVar "Some") (EVar "path")) (EVar "None")))) (EApp (EVar "initList") (EVar "second"))) (EMatch (EApp (EVar "last") (EVar "second")) (arm (PCon "Some" (PTuple PWild (PVar "path") PWild)) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")))) (EListLit (EVar "path"))) (arm PWild () (EListLit))))) (EVar "omEmpty"))) (DoLet false false (PVar "third") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "unserved")) (ELit (LInt 0))) (EVar "second") (EApp (EApp (EVar "again") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "unserved"))))) (EVar "second")))) (DoLet false false (PVar "read") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "cut") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EApp (EVar "initList") (EVar "third")))) (DoLet false false (PVar "loaded") (EApp (EApp (EApp (EVar "headsBefore") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (ELam ((PVar "path")) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EVar "third"))) (DoLet false false (PVar "asks") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))))) (EApp (EVar "askOf") (EVar "m"))) (arm PWild () (EVar "None"))))) (EApp (EVar "initList") (EVar "third")))) (DoExpr (ERecordCreate "CheckPlan" ((fa "ckLoaded" (EVar "loaded")) (fa "ckProgram" (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EVar "unserved")) (ELit (LInt 0))) (EApp (EMethodRef "isEmpty") (EVar "cut"))) (EVar "program") (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EBinOp "++" (EApp (EVar "inPartIds") (EVar "loaded")) (EVar "cut"))))) (fa "ckServed" (EFieldAccess (EVar "ask") "saLibraries")) (fa "ckStored" (ERecordCreate "StoredModules" ((fa "smRows" (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (ELam ((PVar "seeded")) (EFieldAccess (EVar "seeded") "cpCarried"))) (EVar "pending"))) (fa "smHeaded" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named"))))) (EApp (EVar "omKeys") (EVar "headed"))))))) (fa "ckPending" (EVar "pending")) (fa "ckKeep" (ELam ((PVar "seeded") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "persistBodies") (EVar "seeded")) (EFieldAccess (EVar "ask") "saPrelude")) (EVar "rows")) (EVar "asks")))))))))
(DTypeSig false "checkedRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "TcDiag")))))))
(DFunDef false "checkedRows" ((PVar "mods") (PVar "buckets")) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "omFromPairs") (EVar "buckets")) (EVar "omEmpty"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "file") PWild)) (ETuple (EVar "mid") (EVar "file")))) (EVar "mods"))) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "mid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files"))) (ELam ((PVar "file")) (ELet false (PVar "diags") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "file")) (EVar "byFile"))) (EIf (EApp (EApp (EDictApp "any") (EVar "diagIsError")) (EVar "diags")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "rawPassRows") (EVar "diags")))))))))))
(DTypeSig false "checkFileReport" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "checkFileReport" ((PVar "typesMode") (PVar "rsrc") (PVar "csrc") (PVar "tsrc") (PVar "target") (PVar "file") (PVar "decls") (PVar "front")) (EBlock (DoLet false false (PVar "diags") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoLet false false (PVar "errs") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EVar "diags"))) (DoLet false false (PVar "dumpLines") (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "Some" (PVar "d")) () (EFieldAccess (EVar "d") "cdLines")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "dump") (EApp (EVar "stripWarningLines") (EApp (EVar "joinNl") (EVar "dumpLines")))) (DoLet false false (PVar "filtered") (EApp (EApp (EVar "userSchemeLines") (EVar "decls")) (EVar "dump"))) (DoLet false false (PVar "report") (EIf (EVar "typesMode") (EVar "dump") (EVar "filtered"))) (DoLet false false PWild (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetGate") (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EFieldAccess (EVar "d") "cdDrive"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "report")))) (DoLet false false PWild (EIf (EVar "typesMode") (ELit LUnit) (EApp (EVar "putStrLn") (EApp (EApp (EVar "checkOkLine") (EVar "target")) (EVar "filtered"))))) (DoLet false false (PVar "mainWarns") (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "emitLocatedWarnings") (EVar "tsrc")) (EVar "file")) (EBinOp "++" (EVar "warns") (EVar "mainWarns")))) (DoExpr (ELit LUnit)))) (arm PWild () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "tsrc"))) (EVar "file"))) (EVar "errs"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "checkProjectReport" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "checkProjectReport" ((PVar "foreignOf") (PVar "rsrc") (PVar "csrc") (PVar "tsrc") (PVar "target") (PVar "_sibling") (PVar "mods") (PVar "_modPairs") (PVar "front")) (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EApp (EVar "dieMsg") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))) (arm (PCon "Some" (PVar "dump")) () (EMatch (EApp (EApp (EVar "locatedProjectDiags") (EVar "foreignOf")) (EFieldAccess (EVar "front") "foDiags")) (arm (PTuple (PCon "Some" (PVar "errText")) PWild PWild) () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "errText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple (PCon "None") (PVar "projWarns") (PVar "hiddenCount")) () (EBlock (DoLet false false (PVar "report") (EApp (EVar "stripWarningLines") (EApp (EVar "checkModulesReport") (EFieldAccess (EVar "front") "foReport")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetGate") (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EFieldAccess (EVar "dump") "cdDrive"))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "report")))) (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "checkOkLine") (EVar "target")) (EVar "report")))) (DoExpr (EApp (EVar "emitWarningLines") (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleWarnings")) (EVar "projWarns")))) (DoExpr (EApp (EVar "emitHiddenDiagNote") (EVar "hiddenCount"))) (DoLet false false (PVar "mainWarns") (EMatch (EApp (EVar "last") (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods"))) (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "edecls"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "emitLocatedWarnings") (EVar "tsrc")) (EVar "target")) (EVar "mainWarns")))))))))
(DTypeSig false "checkTargetGate" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CheckDrive") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "checkTargetGate" ((PVar "rsrc") (PVar "csrc") (PVar "tsrc") (PVar "target") (PVar "drive")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetRefusal") (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EFieldAccess (EVar "drive") "cdPaths")) (EVar "drive")) (arm (PList) () (ELit LUnit)) (arm (PVar "ds") () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppTargetDiag") (EVar "target")) (EVar "tsrc"))) (EVar "ds"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DTypeSig false "carryTargetProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "carryTargetProfile" ((PVar "flagValue") (PVar "stdlibDir") (PVar "entry")) (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "flagValue")) (EVar "stdlibDir")) (EVar "entry")))
(DTypeSig false "requireArgs" (TyFun (TyCon "ArgSpec") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Args")))))
(DFunDef false "requireArgs" ((PVar "sp") (PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "sp")) (EVar "argv")) (arm (PCon "Ok" (PVar "a")) () (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "stageExit") (EVar "usageExitCode"))) (DoExpr (ERecordCreate "Args" ((fa "given" (EListLit)) (fa "positionals" (EListLit)) (fa "rest" (EListLit)) (fa "aliases" (EListLit)))))))))
(DTypeSig false "runCheckJsonCmd" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "runCheckJsonCmd" ((PVar "files") (PVar "perfOn") (PVar "perfT0") (PVar "allowInternal") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "stdlibDir")) (EMatch (EApp (EVar "readTargetE") (EVar "target")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjSourceReadJson") (EVar "target")) (EVar "e")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "tsrc")) () (EBlock (DoLet false false (PVar "held") (ERecordUpdate (EVar "files") ((fa "cfRead" (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "tsrc")))))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr") (PVar "drive")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "held")) (EVar "allowInternal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "refused") (EIf (EVar "hasErr") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetJson") (EVar "checkTargetRefusal")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "stdlibDir")) (EVar "cj")) (EVar "drive")))) (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0")))) (DoExpr (EMatch (EVar "refused") (arm (PCon "Some" (PVar "refusedCj")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EVar "ppCheckJson") (EVar "refusedCj")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EVar "ppCheckJson") (EVar "cj")))) (DoExpr (EIf (EVar "hasErr") (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))))
(DTypeSig false "cjBuildFailedJson" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "cjBuildFailedJson" ((PVar "target") (PVar "msg")) (EApp (EVar "cjAllToJson") (EListLit (ETuple (EVar "target") (ELit (LString "")) (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "RBuildFailed"))) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "None")))))))
(DTypeSig false "runBuildJsonCmd" (TyFun (TyCon "Args") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "BuildTarget") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runBuildJsonCmd" ((PVar "a") (PVar "allowInternal") (PVar "root") (PVar "stdlibDir") (PVar "input") (PVar "outOpt") (PVar "target")) (EMatch (EApp (EVar "readTargetE") (EVar "input")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjSourceReadJson") (EVar "input")) (EVar "e")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "entrySrc")) () (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoLet false false (PVar "notices") (EApp (EApp (EVar "jsonPreludeNotices") (EVar "target")) (EVar "prelude"))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (DoLet false false (PVar "cc") (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (DoLet false false (PVar "keepIrCli") (EApp (EApp (EVar "flag") (ELit (LString "--keep-ir"))) (EVar "a"))) (DoLet false false (PVar "stampBuild") (EApp (EApp (EVar "flag") (ELit (LString "--stamp-build"))) (EVar "a"))) (DoLet false false (PVar "outPath") (EApp (EVar "asArgument") (EMatch (EVar "outOpt") (arm (PCon "Some" (PVar "o")) () (EVar "o")) (arm (PCon "None") () (EApp (EApp (EVar "defaultOutPath") (EVar "target")) (EVar "input")))))) (DoLet false false (PVar "ask") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EVar "allowInternal")) (fa "askDiagJson" (EVar "True"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "target")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EVar "medaka")) (fa "bpCc" (EVar "cc")) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "outPath"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EVar "keepIrCli")) (fa "boQuietEmit" (EVar "True")) (fa "boStamp" (EVar "stampBuild")) (fa "boConfine" (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--no-confine"))) (EVar "a"))))))) (EApp (EVar "Some") (EVar "ask"))) (arm (PCon "Ok" (PVar "rep")) () (EMatch (EFieldAccess (EVar "rep") "diagEnvelope") (arm (PCon "Some" (PTuple (PVar "entry") (PVar "envelope"))) () (EApp (EDictApp "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "entry")) (EFieldAccess (EVar "rep") "notes")) (EVar "envelope"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (ELit (LString "error: the emitter wrote no diagnostics envelope; an emitter built from an older medaka does not write one")))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (arm (PCon "Err" (PVar "rep")) () (EMatch (EFieldAccess (EVar "rep") "diagEnvelope") (arm (PCon "Some" (PTuple (PVar "entry") (PVar "envelope"))) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "entry")) (EFieldAccess (EVar "rep") "notes")) (EVar "envelope"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "failure") (EApp (EApp (EVar "cjBuildFailedJson") (EVar "input")) (EApp (EVar "ppBuildReport") (ERecordUpdate (EVar "rep") ((fa "notes" (EListLit))))))) (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "withPreludeFields") (EVar "notices")) (EApp (EApp (EApp (EVar "envelopeWithNotes") (EVar "input")) (EFieldAccess (EVar "rep") "notes")) (EVar "failure"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))))))))
(DTypeSig false "jsonPreludeNotices" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "jsonPreludeNotices" ((PVar "target") (PVar "prelude")) (EBlock (DoLet false false (PVar "staged") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stage") (ELam ((PVar "field")) (EApp (EVar "Some") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "staged")) (EBinOp "++" (EFieldAccess (EVar "staged") "value") (EListLit (ETuple (EVar "field") (EVar "msg"))))))))) (DoLet false false (PVar "trees") (EMatch (EVar "target") (arm (PCon "TNative") () (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (arm (PCon "TWasm") () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EApp (EVar "stage") (ELit (LString "stalePreludeTrees")))) (EVar "trees"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EApp (EVar "stage") (ELit (LString "stalePreludeDecls")))) (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "prelude"))))) (DoExpr (EFieldAccess (EVar "staged") "value"))))
(DTypeSig false "withPreludeFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withPreludeFields" ((PList) (PVar "envelope")) (EVar "envelope"))
(DFunDef false "withPreludeFields" ((PVar "notices") (PVar "envelope")) (EMatch (EApp (EVar "parseJson") (EVar "envelope")) (arm (PCon "Ok" (PCon "JObject" (PVar "pairs"))) () (EApp (EVar "render") (EApp (EVar "jObject") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "pairs")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "field") (PVar "msg"))) (ETuple (EVar "field") (EApp (EVar "JString") (EVar "msg"))))) (EVar "notices")))))) (arm PWild () (EVar "envelope"))))
(DTypeSig false "cjSourceReadJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "cjSourceReadJson" ((PVar "target") (PVar "why")) (EApp (EVar "cjAllToJson") (EListLit (ETuple (EVar "target") (ELit (LString "")) (EListLit (EApp (EApp (EVar "sourceReadDiag") (EVar "target")) (EVar "why")))))))
(DTypeSig false "stripWarningLines" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripWarningLines" ((PVar "s")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "Warning: "))) (EVar "l"))))) (EApp (EVar "splitNl") (EVar "s")))))
(DTypeSig false "userSchemeLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "userSchemeLines" ((PVar "decls") (PVar "report")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EApp (EVar "topLevelNames") (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "filter") (EApp (EVar "namesUserBinding") (EVar "names"))) (EApp (EVar "splitNl") (EVar "report")))))))
(DTypeSig false "checkOkLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "checkOkLine" ((PVar "target") (PVar "filtered")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "filtered")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": ok ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " declaration(s) checked, 0 errors)"))))))
(DTypeSig false "namesUserBinding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "namesUserBinding" ((PVar "names") (PVar "l")) (EMatch (EApp (EVar "schemeLineName") (EVar "l")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "topLevelNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topLevelNames" ((PList)) (EListLit))
(DFunDef false "topLevelNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "topLevelNames") (EListLit (EVar "d"))) (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons (PCon "DTypeSig" PWild (PVar "n") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds")) (EApp (EVar "topLevelNames") (EVar "rest"))))
(DFunDef false "topLevelNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "topLevelNames") (EVar "rest")))
(DTypeSig false "emitLocatedWarnings" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitLocatedWarnings" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitLocatedWarnings" ((PVar "src") (PVar "file") (PVar "ws")) (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file"))) (EVar "ws")))))
(DTypeSig false "emitHiddenDiagNote" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitHiddenDiagNote" ((PLit (LInt 0))) (ELit LUnit))
(DFunDef false "emitHiddenDiagNote" ((PLit (LInt 1))) (EApp (EVar "ePutStrLn") (ELit (LString "1 further diagnostic in imported modules; rerun with --json to see it"))))
(DFunDef false "emitHiddenDiagNote" ((PVar "n")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " further diagnostics in imported modules; rerun with --json to see them")))))
(DTypeSig false "fmtHelpText" (TyCon "String"))
(DFunDef false "fmtHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka fmt — Format .mdk file(s)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka fmt [--check | --stdout | --write] <path>...\n")) (ELit (LString "\n")) (ELit (LString "Read-only unless --write is given.\n")) (ELit (LString "\n")) (ELit (LString "  (default)    same as --check: reports files that are not formatted\n")) (ELit (LString "               (exit 1 if any); prints nothing when already formatted.\n")) (ELit (LString "               Never writes.\n")) (ELit (LString "  --check      explicit form of the default\n")) (ELit (LString "  --stdout     print the formatted result to stdout (single file only);\n")) (ELit (LString "               never writes\n")) (ELit (LString "  --write, -w  rewrite the file(s) in place and print a one-line summary\n")) (ELit (LString "               (\"formatted N file(s)\" / \"already formatted\")\n")) (ELit (LString "\n")) (ELit (LString "A path may be a file or a directory (recursively expanded; dotfiles and\n")) (ELit (LString "dot-dirs are skipped).\n")))))
(DTypeSig false "runFmtCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFmtCmd" ((PVar "argv")) (EBlock (DoExpr (EApp (EVar "assertFmtOneMode") (EVar "argv"))) (DoExpr (EApp (EVar "runFmtArgs") (EApp (EApp (EVar "requireArgs") (EVar "fmtArgSpec")) (EVar "argv"))))))
(DTypeSig false "assertFmtOneMode" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertFmtOneMode" ((PVar "argv")) (EMatch (EApp (EVar "fmtModeConflict") (EVar "argv")) (arm (PList) () (ELit LUnit)) (arm (PList PWild) () (ELit LUnit)) (arm (PVar "many") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fmt: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "many")))) (ELit (LString " are mutually exclusive; pass one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DTypeSig false "runFmtArgs" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFmtArgs" ((PVar "a")) (EBlock (DoExpr (EApp (EVar "assertFmtNoDashTargets") (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EMatch (ETuple (EApp (EVar "fmtModeOf") (EVar "a")) (EFieldAccess (EVar "a") "positionals")) (arm (PTuple PWild (PList)) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka fmt [--check | --stdout | --write] <path>...")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple (PVar "mode") (PList (PVar "target"))) () (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "fmtOne") (EVar "mode")) (EVar "target"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "fmtManyTargets") (EVar "mode")) (EListLit (EVar "target")))))) (arm (PTuple (PVar "mode") (PVar "targets")) () (EApp (EApp (EVar "fmtManyTargets") (EVar "mode")) (EVar "targets")))))))
(DTypeSig false "assertFmtNoDashTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertFmtNoDashTargets" ((PList)) (ELit LUnit))
(DFunDef false "assertFmtNoDashTargets" ((PCons (PVar "x") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "x")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "x")) (ELit (LString "-")))) (EApp (EVar "dieMsg") (EApp (EApp (EVar "unknownFlagMessage") (EVar "fmtArgSpec")) (EVar "x"))) (EApp (EVar "assertFmtNoDashTargets") (EVar "rest"))))
(DTypeSig false "fmtModeOf" (TyFun (TyCon "Args") (TyCon "FmtMode")))
(DFunDef false "fmtModeOf" ((PVar "a")) (EApp (EApp (EVar "fmtModeGo") (EFieldAccess (EVar "a") "given")) (EVar "FmtCheck")))
(DTypeSig false "fmtModeGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "FmtMode") (TyCon "FmtMode"))))
(DFunDef false "fmtModeGo" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "fmtModeGo" ((PCons (PTuple (PVar "k") PWild) (PVar "rest")) (PVar "m")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--check"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtCheck")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--stdout"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtStdout")) (EIf (EBinOp "==" (EVar "k") (ELit (LString "--write"))) (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "FmtWrite")) (EIf (EVar "otherwise") (EApp (EApp (EVar "fmtModeGo") (EVar "rest")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "fmtManyTargets" (TyFun (TyCon "FmtMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "fmtManyTargets" ((PCon "FmtStdout") PWild) (EApp (EVar "dieMsg") (ELit (LString "medaka fmt: --stdout requires exactly one file"))))
(DFunDef false "fmtManyTargets" ((PVar "mode") (PVar "targets")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka fmt: no .mdk files found")))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "failed") (PVar "changed")) (EApp (EApp (EApp (EVar "fmtFilesGo") (EVar "mode")) (EVar "files")) (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (DoLet false false PWild (EMatch (EVar "mode") (arm (PCon "FmtWrite") () (EApp (EVar "putStrLn") (EApp (EApp (EVar "fmtWriteSummaryLine") (EVar "changed")) (EVar "failed")))) (arm PWild () (ELit LUnit)))) (DoExpr (EIf (EBinOp ">" (EVar "failed") (ELit (LInt 0))) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig false "fmtFilesGo" (TyFun (TyCon "FmtMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "fmtFilesGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "fmtFilesGo" ((PVar "mode") (PCons (PVar "f") (PVar "rest")) (PTuple (PVar "failedAcc") (PVar "changedAcc"))) (EBlock (DoLet false false (PTuple (PVar "hadErr") (PVar "changed")) (EApp (EApp (EVar "fmtOneReport") (EVar "mode")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "fmtFilesGo") (EVar "mode")) (EVar "rest")) (ETuple (EBinOp "+" (EVar "failedAcc") (EIf (EVar "hadErr") (ELit (LInt 1)) (ELit (LInt 0)))) (EBinOp "+" (EVar "changedAcc") (EIf (EVar "changed") (ELit (LInt 1)) (ELit (LInt 0)))))))))
(DTypeSig false "fmtWriteSummaryLine" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "fmtWriteSummaryLine" ((PLit (LInt 0)) (PLit (LInt 0))) (ELit (LString "already formatted")))
(DFunDef false "fmtWriteSummaryLine" ((PLit (LInt 1)) (PLit (LInt 0))) (ELit (LString "formatted 1 file")))
(DFunDef false "fmtWriteSummaryLine" ((PVar "n") (PLit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files"))))
(DFunDef false "fmtWriteSummaryLine" ((PVar "n") (PVar "failed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "formatted ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "file")) (ELit (LString "files"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " not rewritten (see above)"))))
(DTypeSig false "sourceReadLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "sourceReadLine" ((PVar "file") (PCon "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "file")))) (ELit (LString ""))))
(DFunDef false "sourceReadLine" ((PVar "file") (PCon "Some" (PVar "msg"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))
(DTypeSig false "fmtOneReport" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "fmtOneReport" ((PVar "mode") (PVar "file")) (EMatch (EApp (EApp (EVar "readForFmt") (EVar "mode")) (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" (PVar "formatted")) () (EMatch (EVar "mode") (arm (PCon "FmtStdout") () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "formatted"))) (DoExpr (ETuple (EVar "False") (EVar "False"))))) (arm (PCon "FmtCheck") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ETuple (EVar "False") (EVar "False")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "notFormattedMsg") (EVar "file")) (EVar "src")) (EVar "formatted")))) (DoExpr (ETuple (EVar "True") (EVar "False")))))) (arm (PCon "FmtWrite") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ETuple (EVar "False") (EVar "False")) (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "None") () (EMatch (EApp (EVar "formattedParseFault") (EVar "formatted")) (arm (PCon "Some" (PVar "fault")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "fmtFaultLine") (EVar "file")) (EVar "fault")))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "True") (EVar "False"))))) (arm (PCon "Ok" PWild) () (ETuple (EVar "False") (EVar "True"))))))))))))))))))
(DTypeSig false "fmtFaultLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fmtFaultLine" ((PVar "file") (PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": not rewritten: the formatted text does not parse ("))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString "). This is a fault in `medaka fmt`, and the file is unchanged; `medaka fmt --stdout "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` prints the text"))))
(DTypeSig false "fmtArgSpec" (TyCon "ArgSpec"))
(DFunDef false "fmtArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "report unformatted files; write nothing"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stdout")))) (ELit (LString "print the formatted source of one file"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--write")) (ELit (LString "-w")))) (ELit (LString "rewrite the file in place"))))))
(DTypeSig false "fmtModeConflict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fmtModeConflict" ((PVar "argv")) (EBlock (DoLet false false (PVar "writeOn") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "--write"))) (EVar "argv")) (EApp (EApp (EVar "contains") (ELit (LString "-w"))) (EVar "argv")))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "contains") (EVar "f")) (EVar "argv")))) (EListLit (ELit (LString "--check")) (ELit (LString "--stdout"))))) (DoExpr (EIf (EVar "writeOn") (EBinOp "++" (EVar "named") (EListLit (ELit (LString "--write")))) (EVar "named")))))
(DTypeSig false "notFormattedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "notFormattedMsg" ((PVar "file") (PVar "src") (PVar "formatted")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "firstChangedLine") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "src"))) (EApp (EVar "lines") (EVar "formatted"))))) (ELit (LString ": not formatted"))))
(DTypeSig false "firstChangedLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "firstChangedLine" ((PVar "n") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EApp (EVar "firstChangedLine") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "xs")) (EVar "ys")) (EVar "n")))
(DFunDef false "firstChangedLine" ((PVar "n") PWild PWild) (EVar "n"))
(DTypeSig false "readForFmt" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String"))))))
(DFunDef false "readForFmt" ((PCon "FmtWrite") (PVar "file")) (EApp (EVar "readTargetE") (EVar "file")))
(DFunDef false "readForFmt" (PWild (PVar "file")) (EApp (EVar "readSourceE") (EVar "file")))
(DTypeSig false "fmtOne" (TyFun (TyCon "FmtMode") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "fmtOne" ((PVar "mode") (PVar "file")) (EMatch (EApp (EApp (EVar "readForFmt") (EVar "mode")) (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "formatted")) () (EMatch (EVar "mode") (arm (PCon "FmtStdout") () (EApp (EVar "putStr") (EVar "formatted"))) (arm (PCon "FmtCheck") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (ELit LUnit) (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "notFormattedMsg") (EVar "file")) (EVar "src")) (EVar "formatted"))))) (arm (PCon "FmtWrite") () (EIf (EBinOp "==" (EVar "formatted") (EVar "src")) (EApp (EVar "putStrLn") (ELit (LString "already formatted"))) (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "dieMsg") (EVar "refusal"))) (arm (PCon "None") () (EMatch (EApp (EVar "formattedParseFault") (EVar "formatted")) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "fmtFaultLine") (EVar "file")) (EVar "fault")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "putStrLn") (ELit (LString "formatted 1 file")))))))))))))))))))
(DTypeSig false "codemodHelpText" (TyCon "String"))
(DFunDef false "codemodHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka codemod — Apply a named source-preserving AST transform\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka codemod <name> [flags] [--write|--stdout] <paths...>\n")) (ELit (LString "\n")) (ELit (LString "  (default)  dry-run: prints \"would rewrite: <file>\" per changed file,\n")) (ELit (LString "             exits 1 if any file would change. Never writes.\n")) (ELit (LString "  --write    rewrite only the files that actually change\n")) (ELit (LString "  --stdout   print one file's result (single file only)\n")) (ELit (LString "\n")) (ELit (LString "Any other --flag consumes the next token as its value, passed to the\n")) (ELit (LString "named codemod. Run `medaka codemod` with no arguments to list the\n")) (ELit (LString "available codemods.\n")) (ELit (LString "\n")) (ELit (LString "NOTE: `--help`/`-h` is only recognized in the FIRST position — as\n")) (ELit (LString "`medaka codemod --help`, before a codemod name. `medaka codemod <name>\n")) (ELit (LString "--help` is NOT special-cased (it is a codemod flag) and codemod-specific\n")) (ELit (LString "help does not exist yet.\n")))))
(DTypeSig false "runCodemodCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCodemodCmd" ((PList)) (EApp (EVar "listCodemodsAndExit") (ELit LUnit)))
(DFunDef false "runCodemodCmd" ((PCons (PVar "name") (PVar "rest"))) (EMatch (EApp (EVar "findCodemod") (EVar "name")) (arm (PCon "None") () (EBlock (DoLet false false PWild (EIf (EApp (EVar "lintTargetExists") (EVar "name")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: missing codemod name; `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a path, and the codemod name comes first")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: unknown codemod `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))) (DoExpr (EApp (EVar "listCodemodsAndExit") (ELit LUnit))))) (arm (PCon "Some" (PVar "cm")) () (EMatch (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmDry")) (EListLit)) (EListLit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PTuple (PVar "mode") (PVar "cargs") (PVar "targets"))) () (EMatch (EApp (EApp (EVar "codemodMk") (EVar "cm")) (EVar "cargs")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "xf")) () (EBlock (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka codemod: no .mdk files found")))) (arm PWild () (EMatch (EVar "mode") (arm (PCon "CmStdout") () (EMatch (EVar "files") (arm (PList (PVar "one")) () (EApp (EApp (EApp (EVar "codemodStdout") (EVar "xf")) (EApp (EApp (EVar "codemodWarnDecls") (EVar "cm")) (EVar "cargs"))) (EVar "one"))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka codemod: --stdout requires exactly one file")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (arm PWild () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "codemodFilesGo") (EVar "mode")) (EVar "xf")) (EApp (EApp (EVar "codemodWarnDecls") (EVar "cm")) (EVar "cargs"))) (EVar "files")) (EVar "False")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))))))))
(DTypeSig false "listCodemodsAndExit" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "listCodemodsAndExit" (PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka codemod <name> [flags] [--write|--stdout] <paths...>")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Available codemods:")))) (DoExpr (EApp (EVar "dieMsg") (EVar "codemodListing")))))
(DTypeSig false "splitCodemodArgv" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CodeMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "CodeMode") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "splitCodemodArgv" ((PList) (PVar "mode") (PVar "cargs") (PVar "paths")) (EApp (EVar "Ok") (ETuple (EVar "mode") (EApp (EVar "reverseL") (EVar "cargs")) (EApp (EVar "reverseL") (EVar "paths")))))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--write")) (PVar "rest")) PWild (PVar "cargs") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmWrite")) (EVar "cargs")) (EVar "paths")))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--stdout")) (PVar "rest")) PWild (PVar "cargs") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmStdout")) (EVar "cargs")) (EVar "paths")))
(DFunDef false "splitCodemodArgv" ((PCons (PVar "tok") (PVar "rest")) (PVar "mode") (PVar "cargs") (PVar "paths")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "tok")) (EMatch (EApp (EVar "codemodFlagEq") (EVar "tok")) (arm (PCon "Some" (PTuple (PVar "nm") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "mode")) (EBinOp "::" (EVar "v") (EBinOp "::" (EVar "nm") (EVar "cargs")))) (EVar "paths"))) (arm (PCon "None") () (EMatch (EVar "rest") (arm (PCons (PVar "v") (PVar "rest2")) () (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest2")) (EVar "mode")) (EBinOp "::" (EVar "v") (EBinOp "::" (EVar "tok") (EVar "cargs")))) (EVar "paths"))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: flag `")) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "` requires a value")))))))) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "mode")) (EVar "cargs")) (EBinOp "::" (EVar "tok") (EVar "paths")))))
(DTypeSig false "codemodFlagEq" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "codemodFlagEq" ((PVar "tok")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "tok"))) (ELam ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 2))) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "tok")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "tok"))) (EVar "tok"))))))))
(DTypeSig false "codemodStdout" (TyFun (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "codemodStdout" ((PVar "xf") (PVar "warnFn") (PVar "file")) (EMatch (EApp (EVar "readSourceE") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "codemodSource") (EVar "xf")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "codemodFaultLine") (EVar "src")) (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitCodemodWarns") (EVar "warnFn")) (EVar "file")) (EVar "src"))) (DoExpr (EMatch (EVar "result") (arm (PCon "None") () (EApp (EVar "putStr") (EVar "src"))) (arm (PCon "Some" (PVar "out")) () (EApp (EVar "putStr") (EVar "out")))))))))))
(DTypeSig false "codemodFilesGo" (TyFun (TyCon "CodeMode") (TyFun (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "codemodFilesGo" ((PVar "mode") (PVar "xf") (PVar "warnFn") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "signal") (EApp (EApp (EApp (EApp (EVar "codemodOneReport") (EVar "mode")) (EVar "xf")) (EVar "warnFn")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "||" (EVar "acc") (EVar "signal")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "codemodOneReport" (TyFun (TyCon "CodeMode") (TyFun (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "codemodOneReport" ((PVar "mode") (PVar "xf") (PVar "warnFn") (PVar "file")) (EMatch (EApp (EVar "readSourceE") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "codemodSource") (EVar "xf")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "codemodFaultLine") (EVar "src")) (EVar "file")) (EVar "e")))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitCodemodWarns") (EVar "warnFn")) (EVar "file")) (EVar "src"))) (DoExpr (EMatch (EVar "result") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "out")) ((GBool (EBinOp "==" (EVar "out") (EVar "src")))) (EVar "False")) (arm (PCon "Some" (PVar "out")) () (EMatch (EVar "mode") (arm (PCon "CmWrite") () (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "out")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (EVar "True")))) (arm (PCon "Ok" PWild) () (EVar "False")))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "would rewrite: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (DoExpr (EVar "True"))))))))))))))
(DTypeSig false "codemodFaultLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CodemodFault") (TyCon "String")))))
(DFunDef false "codemodFaultLine" ((PVar "src") (PVar "file") (PCon "Unparsed" (PVar "e"))) (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))
(DFunDef false "codemodFaultLine" (PWild (PVar "file") (PCon "KeptAsWritten" (PVar "line"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ": not rewritten: a comment inside this declaration has no place in its rewritten text. Move the comment out of the declaration, or make this change by hand; the file is unchanged"))))
(DTypeSig false "emitCodemodWarns" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitCodemodWarns" ((PVar "warnFn") (PVar "file") (PVar "src")) (EBlock (DoLet false false (PTuple (PVar "decls") PWild) (EApp (EVar "parseWithPositions") (EVar "src"))) (DoExpr (EApp (EApp (EVar "emitWarnLines") (EVar "file")) (EApp (EVar "warnFn") (EVar "decls"))))))
(DTypeSig false "emitWarnLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "emitWarnLines" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitWarnLines" ((PVar "file") (PCons (PVar "w") (PVar "ws"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": warning: "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emitWarnLines") (EVar "file")) (EVar "ws")))))
(DTypeSig false "runFetchCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runFetchCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "fetchArgSpec")) (EVar "argv"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runFetch") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "runAddCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runAddCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "addArgSpec")) (EVar "argv"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runAdd") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "buildArgSpec" (TyCon "ArgSpec"))
(DFunDef false "buildArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "build"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--keep-ir")))) (ELit (LString "keep the emitted IR beside the output"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--stamp-build")))) (ELit (LString "stamp the commit, compiler fingerprint and build date into the binary"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-confine")))) (ELit (LString "build a binary that does not hold itself to its manifest with the kernel"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "output path for the binary"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "PROFILE"))) (ELit (LString "target profile to build for"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--emit-rt-obj")))) (ELit (LString "PATH"))) (ELit (LString "precompile the C runtime to an object"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--emit-prelude-obj")))) (ELit (LString "PATH"))) (ELit (LString "precompile the prelude to an object")))))))
(DTypeSig false "runBuildCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildCmd" ((PVar "argv")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "--help"))) (EVar "argv")) (EApp (EApp (EVar "contains") (ELit (LString "-h"))) (EVar "argv"))) (EApp (EVar "buildUsage") (ELit LUnit)) (EApp (EVar "runBuildModes") (EApp (EApp (EVar "requireArgs") (EVar "buildArgSpec")) (EVar "argv")))))
(DTypeSig false "runBuildModes" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildModes" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--emit-rt-obj"))) (EVar "a")) (arm (PCon "Some" (PVar "objPath")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "cc") (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "emitRtObj") (EVar "cc")) (EVar "root")) (EVar "objPath")) (arm (PCon "Ok" (PVar "rep")) () (EApp (EDictApp "println") (EApp (EVar "ppBuildReport") (EVar "rep")))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--emit-prelude-obj"))) (EVar "a")) (arm (PCon "Some" (PVar "objPath")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "cc") (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "./medaka")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "emitPreludeObj") (EVar "cc")) (EVar "root")) (EVar "medaka")) (EVar "objPath")) (arm (PCon "Ok" (PVar "rep")) () (EApp (EDictApp "println") (EApp (EVar "ppBuildReport") (EVar "rep")))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a")) (EApp (EVar "runBuildJsonEntry") (EVar "a")) (EApp (EVar "runBuildPlainCmd") (EVar "a"))))))))
(DTypeSig false "runBuildPlainCmd" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildPlainCmd" ((PVar "a")) (EBlock (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "parseBuildArgs") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PTuple (PVar "input") (PVar "outOpt") PWild)) () (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "input"))) (EApp (EVar "dieMsg") (EBinOp "++" (ELit (LString "error: no such file: ")) (EVar "input"))) (EBlock (DoExpr (EIf (EBinOp "==" (EApp (EVar "isDir") (EVar "input")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: ")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": Is a directory")))) (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "readOnceFault") (EVar "input")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: ")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "target") (EApp (EApp (EVar "buildTargetOrDie") (EVar "a")) (EVar "input"))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "medaka") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (DoLet false false (PVar "cc") (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (ELit (LString "clang")))) (DoLet false false (PVar "inputAbs") (EVar "input")) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoLet false false (PVar "keepIrCli") (EApp (EApp (EVar "flag") (ELit (LString "--keep-ir"))) (EVar "a"))) (DoLet false false (PVar "stampBuild") (EApp (EApp (EVar "flag") (ELit (LString "--stamp-build"))) (EVar "a"))) (DoLet false false (PVar "outPath") (EApp (EVar "asArgument") (EMatch (EVar "outOpt") (arm (PCon "Some" (PVar "o")) () (EVar "o")) (arm (PCon "None") () (EApp (EApp (EVar "defaultOutPath") (EVar "target")) (EVar "input")))))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoExpr (EApp (EApp (EVar "nativeTreesReport") (EVar "target")) (EVar "prelude"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "target")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EVar "medaka")) (fa "bpCc" (EVar "cc")) (fa "bpInput" (EVar "inputAbs")) (fa "bpOut" (EVar "outPath"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EVar "keepIrCli")) (fa "boStamp" (EVar "stampBuild")) (fa "boConfine" (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--no-confine"))) (EVar "a"))))))) (EApp (EVar "Some") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EVar "allowInternal")) (fa "askDiagJson" (EVar "False")))))) (arm (PCon "Ok" (PVar "rep")) () (EBlock (DoLet false false (PVar "perfTEmit") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit"))) (EBinOp "-" (EVar "perfTEmit") (EVar "perfT0"))) (EVar "input"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTEmit") (EVar "perfT0")))) (DoExpr (EApp (EDictApp "println") (EApp (EVar "ppBuildReport") (EVar "rep")))))) (arm (PCon "Err" (PVar "rep")) () (EApp (EVar "dieMsg") (EApp (EVar "ppBuildReport") (EVar "rep")))))))))))))))))
(DTypeSig false "nativeTreesReport" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "nativeTreesReport" ((PCon "TNative") (PVar "prelude")) (EApp (EVar "reportChildTrees") (EVar "prelude")))
(DFunDef false "nativeTreesReport" ((PCon "TWasm") (PVar "prelude")) (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))
(DTypeSig false "runBuildJsonEntry" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runBuildJsonEntry" ((PVar "a")) (EMatch (EApp (EVar "parseBuildArgs") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjBuildFailedJson") (ELit (LString ""))) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PTuple (PVar "input") (PVar "outOpt") PWild)) () (EMatch (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjBuildFailedJson") (ELit (LString ""))) (EVar "msg")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "target")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runBuildJsonCmd") (EVar "a")) (EVar "allowInternal")) (EVar "root")) (EVar "stdlibDir")) (EVar "input")) (EVar "outOpt")) (EVar "target")))))))))
(DTypeSig false "buildUsage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildUsage" (PWild) (EApp (EVar "putStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "usage: medaka build [--target <profile>] <file.mdk> [-o <out>] [--keep-ir] [--allow-internal] [--json] [--stamp-build] [--no-confine]\n")) (ELit (LString "\n")) (ELit (LString "  -o <out>          output path for the binary (default: <file> with its extension dropped)\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  --target <profile> target profile, one of: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "buildableNames")))) (ELit (LString "\n"))) (ELit (LString "                    (default: [target] profile in medaka.toml, else llvm/native-posix).\n")) (ELit (LString "                    The program is checked against the profile before it is lowered;\n")) (ELit (LString "                    its backend picks the emitter (LLVM + clang, or WasmGC + wasm-tools)\n")) (ELit (LString "  --json            emit the {\"files\":[...]} structured-diagnostics envelope (same\n")) (ELit (LString "                    schema as `medaka check --json`) instead of human text; a genuine\n")) (ELit (LString "                    build-stage (emitter/clang) failure carries code R-BUILD-FAILED\n")) (ELit (LString "  --keep-ir         keep the emitted IR (.ll for native, .wat for wasm) at <out>.ll/.wat\n")) (ELit (LString "                    instead of discarding it with the build's scratch directory; the\n")) (ELit (LString "                    kept path is printed. A native build split over several objects\n")) (ELit (LString "                    (MEDAKA_PRELUDE_OBJ, MEDAKA_BUILD_UNITS=1) keeps only the entry's\n")) (ELit (LString "                    part; the printed line and the file say which. Env var\n")) (ELit (LString "                    MEDAKA_KEEP_IR=1 does the same for a build invoked by something\n")) (ELit (LString "                    else (e.g. a test harness)\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --stamp-build     bake build provenance into the binary: the project's git commit\n")) (ELit (LString "                    (with a -dirty suffix on a modified tree), the fingerprint of\n")) (ELit (LString "                    the compiler that built it, and the UTC build date, read back at\n")) (ELit (LString "                    run time through buildCommit/buildFingerprint/buildDate. Without\n")) (ELit (LString "                    it those three read \"\", which is what every other build path\n")) (ELit (LString "                    links; a field that cannot be derived is stamped empty\n")) (ELit (LString "  --no-confine      build a binary that does not hold itself with the kernel. By\n")) (ELit (LString "                    default a native binary gives the kernel, before `main` runs,\n")) (ELit (LString "                    what its `main` is checked to perform, and the kernel holds the\n")) (ELit (LString "                    program, the programs it starts and the foreign code it calls to that\n")) (ELit (LString "                    (Linux 6.2 or later; elsewhere the binary runs without it).\n")) (ELit (LString "                    MEDAKA_CONFINE=off does the same for one run of a binary, and\n")) (ELit (LString "                    MEDAKA_CONFINE=require makes it refuse to run where the kernel\n")) (ELit (LString "                    cannot hold it. A binary built with this flag reads neither\n")) (ELit (LString "  --emit-rt-obj <p> compile only runtime/medaka_rt.c to a reusable object at <p> (with\n")) (ELit (LString "                    the same flags a normal link uses, including ThinLTO bitcode by\n")) (ELit (LString "                    default) and exit; point MEDAKA_RT_OBJ at it to skip recompiling\n")) (ELit (LString "                    the runtime on every subsequent build. MEDAKA_RT_OBJ must be paired\n")) (ELit (LString "                    with the matching link mode (MEDAKA_NO_LTO set for both, or for\n")) (ELit (LString "                    neither) — a mismatch either fails to link or silently loses\n")) (ELit (LString "                    ThinLTO's inlining\n")) (ELit (LString "  --emit-prelude-obj <p>\n")) (ELit (LString "                    compile only stdlib/core.mdk to a reusable object at <p> (with the\n")) (ELit (LString "                    same flags a normal link uses) and exit; point MEDAKA_PRELUDE_OBJ at\n")) (ELit (LString "                    it to skip re-optimising the prelude on every subsequent build.\n")) (ELit (LString "                    Opt-in: separate objects cannot inline the prelude into user code\n")) (ELit (LString "\n")) (ELit (LString "runtime object cache (ON by default):\n")) (ELit (LString "  Every native build links a compiled runtime/medaka_rt.c. Rather than recompile\n")) (ELit (LString "  it each time (~0.76s), build caches the object, keyed on a hash of the .c\n")) (ELit (LString "  source, the C compiler and its version, and the exact compile flags, so a\n")) (ELit (LString "  changed runtime or compiler never reuses a stale object.\n")) (ELit (LString "  Location (first that applies): $MEDAKA_CACHE_DIR, else\n")) (ELit (LString "  $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka.\n")) (ELit (LString "  MEDAKA_NO_OBJ_CACHE=1  disable the cache; compile medaka_rt.c inline every build\n")) (ELit (LString "  MEDAKA_CACHE_DIR=<d>   put the cache somewhere else (e.g. a per-CI-job scratch dir)\n")) (ELit (LString "  An explicit MEDAKA_RT_OBJ still wins over the cache. Every cache failure is\n")) (ELit (LString "  fail-open: build falls back to the inline compile, never to an error.\n")) (ELit (LString "  The same directory's `pkg/` holds the git dependencies `medaka fetch` fills; build only reads it.\n")) (ELit (LString "\n")) (ELit (LString "MEDAKA_NO_LTO=1 (any non-empty value): force the plain link instead of the\n")) (ELit (LString "  default ThinLTO link. For a consumer that needs a NATIVE runtime object\n")) (ELit (LString "  (which `ld -r` can merge and ThinLTO bitcode cannot), e.g.\n")) (ELit (LString "  test/diff_compiler_llvm_ffi.sh and the memcheck probe in\n")) (ELit (LString "  pds/test/constant_time_signing.sh. Set it for both the build that emits\n")) (ELit (LString "  the object and the build that links it.\n"))))))
(DTypeSig false "defaultOutPath" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defaultOutPath" ((PCon "TNative") (PVar "input")) (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "input"))))
(DFunDef false "defaultOutPath" ((PCon "TWasm") (PVar "input")) (EBinOp "++" (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "input"))) (ELit (LString ".wasm"))))
(DTypeSig false "parseBuildArgs" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "BuildTarget")))))
(DFunDef false "parseBuildArgs" ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "buildTargetOf") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "finishBuildArgs") (EFieldAccess (EVar "a") "positionals")) (EApp (EApp (EVar "lastValue") (ELit (LString "-o"))) (EVar "a"))) (EVar "target")))))
(DTypeSig false "buildTargetOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))
(DFunDef false "buildTargetOf" ((PCon "None")) (EApp (EVar "Ok") (EVar "TNative")))
(DFunDef false "buildTargetOf" ((PCon "Some" (PVar "v"))) (EApp (EVar "parseTarget") (EVar "v")))
(DTypeSig false "parseTarget" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))
(DFunDef false "parseTarget" ((PVar "name")) (EMatch (EApp (EVar "lookupProfile") (EVar "name")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "error: ")) (EVar "m")))) (arm (PCon "Ok" (PVar "p")) () (EMatch (EApp (EVar "profileBackend") (EVar "p")) (arm (PCon "BackendLlvm") () (EApp (EVar "Ok") (EVar "TNative"))) (arm (PCon "BackendWasmgc") () (EApp (EVar "Ok") (EVar "TWasm"))) (arm (PCon "BackendEval") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is not buildable (buildable: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "buildableNames")))) (ELit (LString ")")))))))))
(DTypeSig false "selectBuildProfile" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BuildTarget"))))))
(DFunDef false "selectBuildProfile" ((PVar "a") (PVar "input")) (ELet false (PVar "flag") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "selectProjectProfile") (EVar "flag")) (EApp (EVar "buildStdlibDir") (ELit LUnit))) (EVar "input"))) (ELam ((PVar "selected")) (ELet false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString "llvm/native-posix"))) (EApp (EApp (EMethodRef "map") (EVar "profileName")) (EVar "selected"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "error: ")) (EVar "$sec$s")))) (EApp (EVar "lookupProfile") (EVar "name")))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseTarget") (EVar "name"))) (ELam ((PVar "target")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EApp (EVar "Some") (EVar "p"))) (EApp (EVar "Ok") (EVar "target"))))))))))))
(DTypeSig false "buildStdlibDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "buildStdlibDir" ((PLit LUnit)) (EBinOp "++" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))) (ELit (LString "/stdlib"))))
(DTypeSig false "buildTargetOrDie" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildTarget")))))
(DFunDef false "buildTargetOrDie" ((PVar "a") (PVar "input")) (EMatch (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input")) (arm (PCon "Ok" (PVar "target")) () (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EVar "msg"))) (DoExpr (EVar "TNative"))))))
(DTypeSig false "finishBuildArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "BuildTarget") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "BuildTarget")))))))
(DFunDef false "finishBuildArgs" ((PList) PWild PWild) (EApp (EVar "Err") (ELit (LString "usage: medaka build [--target <profile>] <file.mdk> [-o <out>]"))))
(DFunDef false "finishBuildArgs" ((PList (PVar "input")) (PVar "out") (PVar "target")) (EApp (EVar "Ok") (ETuple (EApp (EVar "typedFile") (EVar "input")) (EVar "out") (EVar "target"))))
(DFunDef false "finishBuildArgs" (PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "error: medaka build takes exactly one input file"))))
(DTypeSig false "runTestCmd" (TyFun (TyApp (TyCon "Option") (TyCon "PolicySource")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestCmd" ((PVar "held") (PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "testArgSpec")) (EVar "argv0"))) (DoExpr (EIf (EApp (EApp (EVar "flag") (ELit (LString "--eval-worker"))) (EVar "a")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "runEvalWorkerCmd") (EVar "a")))) (EMatch (EApp (EVar "parseTestEngines") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "engines")) () (EMatch (EApp (EVar "parseTestCasesFlag") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "casesOpt")) () (EMatch (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--seed"))) (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "seedOpt")) () (EMatch (EApp (EVar "parseTestQuiet") (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "report")) () (EBlock (DoLet false false PWild (EMatch (EVar "seedOpt") (arm (PCon "Some" (PVar "s")) () (EApp (EVar "seedPropRng") (EVar "s"))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "options") (ERecordCreate "TestOptions" ((fa "engines" (EVar "engines")) (fa "cases" (EApp (EApp (EVar "optionOr") (ELit (LInt 100))) (EVar "casesOpt"))) (fa "filter" (EApp (EApp (EVar "flagValue") (ELit (LString "--filter"))) (EVar "a"))) (fa "phases" (EVar "PropsAndTests"))))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoExpr (EMatch (ETuple (EApp (EVar "initTestSeed") (ELit LUnit)) (EApp (EApp (EApp (EVar "adoptTestPolicy") (EVar "held")) (EVar "a")) (EVar "engines"))) (arm (PTuple (PCon "Err" (PVar "msg")) PWild) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "msg"))) () (EApp (EVar "testDie") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EApp (EApp (EApp (EApp (EVar "runTestTargets") (EVar "options")) (EVar "report")) (EVar "seedOpt")) (EVar "jsonMode")) (EVar "a"))))))))))))))))))
(DTypeSig false "runTestTargets" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Bool") (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runTestTargets" ((PVar "options") (PVar "report") (PVar "seedOpt") (PVar "jsonMode") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: needs a single file.mdk target; with no target, medaka test runs the whole enclosing project"))) (EApp (EApp (EApp (EVar "runTestProjectCmd") (EVar "options")) (EVar "report")) (EVar "seedOpt")))) (arm (PList (PVar "target")) () (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Err" PWild) () (EIf (EVar "jsonMode") (EApp (EApp (EVar "runTestJsonCmd") (EVar "options")) (EApp (EVar "typedFile") (EVar "target"))) (EApp (EApp (EApp (EVar "runTestOne") (EVar "options")) (EVar "report")) (EApp (EVar "typedFile") (EVar "target"))))) (arm (PCon "Ok" PWild) () (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: directory targets are not supported; pass a single file.mdk target"))) (EApp (EApp (EApp (EApp (EVar "runTestManyTargets") (EVar "options")) (EVar "report")) (EVar "seedOpt")) (EListLit (EVar "target"))))))) (arm (PVar "targets") () (EIf (EVar "jsonMode") (EApp (EVar "testDie") (ELit (LString "medaka test --json: exactly one file.mdk target is supported"))) (EApp (EApp (EApp (EApp (EVar "runTestManyTargets") (EVar "options")) (EVar "report")) (EVar "seedOpt")) (EVar "targets"))))))
(DTypeSig false "runEvalWorkerCmd" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runEvalWorkerCmd" ((PVar "a")) (EMatch (EApp (EVar "parseEvalWorkerPositionals") (EFieldAccess (EVar "a") "positionals")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "target") (PVar "filterOpt") (PVar "requests"))) () (EApp (EApp (EApp (EVar "runEvalWorker") (EVar "target")) (EVar "filterOpt")) (EVar "requests")))))
(DTypeSig false "parseEvalWorkerPositionals" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))
(DFunDef false "parseEvalWorkerPositionals" ((PCons (PVar "target") (PCons (PVar "filterText") (PCons (PVar "countText") (PVar "fields"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseWorkerFilter") (EVar "filterText"))) (ELam ((PVar "filterOpt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "property count"))) (EVar "countText"))) (ELam ((PVar "count")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseEvalWorkerRequests") (EDictApp "count")) (EVar "fields"))) (ELam ((PVar "requests")) (EApp (EVar "Ok") (ETuple (EVar "target") (EVar "filterOpt") (EVar "requests"))))))))))
(DFunDef false "parseEvalWorkerPositionals" (PWild) (EApp (EVar "Err") (ELit (LString "expected a target, a filter, a property count and the requests"))))
(DTypeSig false "parseWorkerFilter" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "parseWorkerFilter" ((PVar "text")) (EMatch (EApp (EVar "parseJson") (EVar "text")) (arm (PCon "Ok" (PCon "JNull")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PCon "JString" (PVar "filter"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EMethodRef "filter")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the filter is not a JSON string or null"))))))
(DTypeSig false "parseEvalWorkerRequests" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))
(DFunDef false "parseEvalWorkerRequests" ((PLit (LInt 0)) (PVar "fields")) (EApp (EVar "parseEvalTestRequests") (EVar "fields")))
(DFunDef false "parseEvalWorkerRequests" ((PVar "count") (PCons (PVar "nameText") (PCons (PVar "seedText") (PCons (PVar "casesText") (PVar "rest"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "name"))) (EVar "nameText"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "seed"))) (EVar "seedText"))) (ELam ((PVar "seed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "cases"))) (EVar "casesText"))) (ELam ((PVar "cases")) (EIf (EBinOp "<=" (EVar "cases") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "name")))) (ELit (LString " has a non-positive case budget")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseEvalWorkerRequests") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EVar "rest"))) (ELam ((PVar "requests")) (EApp (EVar "Ok") (EBinOp "::" (EApp (EVar "EvalPropRequest") (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))) (EVar "requests")))))))))))))
(DFunDef false "parseEvalWorkerRequests" (PWild PWild) (EApp (EVar "Err") (ELit (LString "property requests must be name, seed, cases triples"))))
(DTypeSig false "parseEvalTestRequests" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")))))
(DFunDef false "parseEvalTestRequests" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "parseEvalTestRequests" ((PCons (PVar "kindText") (PCons (PVar "indexText") (PCons (PVar "nameText") (PCons (PVar "lineText") (PVar "rest")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "kind"))) (EVar "kindText"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "test index"))) (EVar "indexText"))) (ELam ((PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (ELit (LString "name"))) (EVar "nameText"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerInt") (ELit (LString "test line"))) (EVar "lineText"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseEvalTestRequests") (EVar "rest"))) (ELam ((PVar "requests")) (EMatch (EVar "kind") (arm (PLit (LString "test")) () (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EApp (EVar "EvalTestRequest") (EMethodRef "index")) (EVar "name")) (EVar "line")) (EVar "requests")))) (arm (PLit (LString "example")) () (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EApp (EVar "EvalExampleRequest") (EMethodRef "index")) (EVar "name")) (EVar "line")) (EVar "requests")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown request kind ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "kind")))) (ELit (LString "")))))))))))))))))
(DFunDef false "parseEvalTestRequests" (PWild) (EApp (EVar "Err") (ELit (LString "test and example requests must be kind, index, name, line groups"))))
(DTypeSig false "parseWorkerInt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "parseWorkerInt" ((PVar "role") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseWorkerField") (EVar "role")) (EVar "text"))) (ELam ((PVar "field")) (EMatch (EApp (EVar "Int.parse") (EVar "field")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not an integer: "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "field")))) (ELit (LString "")))))))))
(DTypeSig false "parseWorkerField" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "parseWorkerField" ((PVar "role") (PVar "text")) (EMatch (EApp (EVar "parseJson") (EVar "text")) (arm (PCon "Ok" (PVar "json")) () (EMatch (EApp (EVar "asString") (EVar "json")) (arm (PCon "Some" (PVar "field")) () (EApp (EVar "Ok") (EVar "field"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not a JSON string"))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "property request ")) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString " is not a JSON string")))))))
(DTypeSig false "runTestProjectCmd" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestProjectCmd" ((PVar "options") (PVar "report") (PVar "seedOpt")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: no target given and no medaka.toml in ")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString " or any directory above it; pass a file.mdk or directory target, or run inside a project"))))) (arm (PCon "Some" (PVar "root")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: no target given; testing the project at ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runTestManyTargets") (EVar "options")) (EVar "report")) (EVar "seedOpt")) (EListLit (EVar "root"))))))))))
(DTypeSig false "runTestJsonCmd" (TyFun (TyCon "TestOptions") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runTestJsonCmd" ((PVar "options") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runJsonMode")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingEnvelopeExtras")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))) (arm (PCon "None") () (EListLit))))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "record") (EApp (EApp (EApp (EVar "openTestRecord") (EVar "stdlibDir")) (EVar "path")) (EVar "buildSources"))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "inputs")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "inputs")) (EMatch (EApp (EApp (EVar "testSourceOrRefusal") (EVar "stdlibDir")) (EVar "path")) (arm (PCon "Err" (PVar "refusal")) () (EApp (EVar "Ok") (EApp (EVar "Err") (EVar "refusal")))) (arm (PCon "Ok" (PVar "source")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testJsonOutcome") (EVar "options")) (EVar "record")) (EVar "inputs")) (EVar "stdlibDir")) (EVar "path")) (EVar "source")))))))) (DoLet false false (PVar "r") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "printTestJson") (EVar "options")) (EVar "path"))) (EVar "outcome"))) (DoExpr (EApp (EVar "closeTestRecord") (EVar "record"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "testDie") (EVar "e"))) (arm (PCon "Ok" (PVar "ok")) () (EIf (EVar "ok") (EApp (EVar "flushStaleNoticeProse") (ELit LUnit)) (EApp (EVar "testExit") (ELit (LInt 1)))))))))
(DTypeSig false "printTestJson" (TyFun (TyCon "TestOptions") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printTestJson" ((PVar "options") (PVar "path") (PVar "outcome")) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EApp (EVar "cliGradedTestReportJson") (EVar "path")) (EFieldAccess (EVar "options") "engines")) (EVar "outcome"))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "render") (EApp (EApp (EVar "cliSeedOnFailure") (EVar "outcome")) (EVar "report"))))) (DoExpr (EApp (EVar "cliGradedTestReportOk") (EVar "outcome")))))
(DTypeSig false "testJsonOutcome" (TyFun (TyCon "TestOptions") (TyFun (TyApp (TyCon "Option") (TyCon "TestRecord")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))))))
(DFunDef false "testJsonOutcome" ((PVar "options") (PVar "record") (PVar "inputs") (PVar "stdlibDir") (PVar "path") (PVar "source")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EApp (EVar "parsedTarget") (EVar "stdlibDir")) (EVar "path")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSelected") (EVar "record")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/runtime.mdk"))) (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/core.mdk"))) (EFieldAccess (EVar "inputs") "pnCoreSrc")))) (EVar "source")) (ELam (PWild) (EApp (EApp (EVar "selectedCounts") (EFieldAccess (EVar "options") "filter")) (EVar "target"))))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EApp (EVar "Err") (EApp (EVar "filterMatchedNothingText") (EVar "path"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "runTestGradedReport") (EVar "options")) (EVar "inputs")) (EVar "target")))))))
(DTypeSig false "testSourceOrRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "String"))))))
(DFunDef false "testSourceOrRefusal" ((PVar "stdlibDir") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EApp (EVar "readKeptTarget") (ELit (LString "test"))) (EVar "path")))) (ELam ((PVar "source")) (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "source")) (EVar "path")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "path"))) (EVar "e"))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "source")))))))
(DTypeSig false "runTestManyTargets" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runTestManyTargets" ((PVar "options") (PVar "report") (PVar "seedOpt") (PVar "targets")) (EBlock (DoLet false false (PVar "expanded") (EApp (EApp (EMethodRef "map") (ELam ((PVar "target")) (EApp (EApp (EVar "expandTestTarget") (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "target")))) (EVar "target")))) (EVar "targets"))) (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "fst")) (EVar "expanded"))) (DoLet false false (PVar "unentered") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "expanded"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "unenteredNote") (EVar "files")) (EVar "unentered"))))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka test: no .mdk files found")))) (arm PWild () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "rosterOk") (EApp (EApp (EApp (EVar "checkTestMdkRoster") (EVar "targets")) (EVar "unentered")) (EVar "files"))) (DoExpr (EApp (EApp (EApp (EVar "reportSupervisedTrees") (EVar "stdlibDir")) (EVar "rtPath")) (EVar "corePath"))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EVar "testFilesGo") (EVar "options")) (EVar "report")) (EVar "stdlibDir")) (EVar "seedOpt")) (EVar "files"))) (DoExpr (EIf (EBinOp "||" (EFieldAccess (EVar "walk") "walkFailed") (EApp (EVar "not") (EVar "rosterOk"))) (EBlock (DoExpr (EIf (EFieldAccess (EVar "walk") "walkSeed") (EApp (EVar "printTestSeedLine") (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (ELit LUnit)))))))))
(DTypeSig false "reportSupervisedTrees" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportSupervisedTrees" ((PVar "stdlibDir") (PVar "rtPath") (PVar "corePath")) (EMatch (ETuple (EApp (EVar "readFile") (EVar "rtPath")) (EApp (EVar "readFile") (EVar "corePath"))) (arm (PTuple (PCon "Ok" (PVar "rsrc")) (PCon "Ok" (PVar "csrc"))) () (EApp (EVar "reportChildTrees") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))) (arm PWild () (ELit LUnit))))
(DTypeSig false "runDocCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "docArgSpec")) (EVar "argv"))) (DoExpr (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a")) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EVar "runDocLibraryTargets") (EVar "dir")) (EFieldAccess (EVar "a") "positionals"))) (arm (PCon "None") () (EApp (EVar "runDocTargets") (EFieldAccess (EVar "a") "positionals")))))))
(DTypeSig false "runDocTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocTargets" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk>"))))
(DFunDef false "runDocTargets" ((PCons PWild (PCons PWild PWild))) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk> (doc takes exactly one file)"))))
(DFunDef false "runDocTargets" ((PCons (PVar "target") PWild)) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EVar "carryTargetProfile") (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (ELet false PWild (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (EApp (EVar "parseResult") (EVar "tsrc")))) (EApp (EVar "Ok") (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EApp (EVar "runDoc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "runDocLibraryTargets" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runDocLibraryTargets" (PWild (PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc --out DIR <file.mdk> [<file.mdk> ...]"))))
(DFunDef false "runDocLibraryTargets" ((PVar "outDir") (PVar "targets")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc: --out"))) (EVar "outDir"))) (EApp (EVar "ensureOutDir") (EVar "outDir")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "collectModuleDocs") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "t"))))) (EVar "targets")))) (ELam ((PVar "mds")) (EApp (EVar "Ok") (EApp (EApp (EVar "writeLibraryOutputs") (EVar "outDir")) (EApp (EVar "rebucketLibraryImpls") (EApp (EApp (EVar "sortOn") (EVar "mdName")) (EVar "mds"))))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "ensureOutDir" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "ensureOutDir" ((PVar "d")) (EMatch (EApp (EVar "makeDir") (EVar "d")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST"))) (EBinOp "==" (EApp (EVar "isDir") (EVar "d")) (EApp (EVar "Ok") (EVar "True")))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EVar "e"))))))
(DTypeSig false "collectModuleDocs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ModuleDoc")))))))))
(DFunDef false "collectModuleDocs" ((PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "target") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (EMatch (EApp (EApp (EVar "docParseError") (EVar "target")) (EVar "tsrc")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "carryTargetProfile") (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "md") (EApp (EApp (EApp (EApp (EApp (EVar "computeModuleDoc") (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "md") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkDistinctModuleNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "checkDistinctModuleNames" ((PVar "mds")) (EApp (EApp (EVar "checkDistinctGo") (EVar "mds")) (EListLit)))
(DTypeSig false "checkDistinctGo" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkDistinctGo" ((PList) PWild) (ELit LUnit))
(DFunDef false "checkDistinctGo" ((PCons (PVar "md") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "mdName") (EVar "md"))) (DoExpr (EIf (EApp (EApp (EVar "elemStrCli") (EVar "n")) (EVar "seen")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka doc --out: two targets share the module name `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` and would write the same page `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".md`; rename one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EApp (EApp (EVar "checkDistinctGo") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "seen")))))))
(DTypeSig false "elemStrCli" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "elemStrCli" (PWild (PList)) (EVar "False"))
(DFunDef false "elemStrCli" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EBinOp "||" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "elemStrCli") (EVar "x")) (EVar "ys"))))
(DTypeSig false "writeLibraryOutputs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeLibraryOutputs" ((PVar "outDir") (PVar "mds")) (EBlock (DoExpr (EApp (EVar "checkDistinctModuleNames") (EVar "mds"))) (DoExpr (EApp (EApp (EVar "writeLibraryPages") (EVar "outDir")) (EVar "mds"))) (DoExpr (EApp (EApp (EApp (EVar "writeLibraryFile") (EVar "outDir")) (ELit (LString "index.md"))) (EApp (EVar "renderIndex") (EVar "mds")))) (DoExpr (EApp (EApp (EApp (EVar "writeLibraryFile") (EVar "outDir")) (ELit (LString "inventory.json"))) (EApp (EVar "renderInventory") (EVar "mds"))))))
(DTypeSig false "writeLibraryPages" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeLibraryPages" (PWild (PList)) (ELit LUnit))
(DFunDef false "writeLibraryPages" ((PVar "outDir") (PCons (PVar "md") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "writeLibraryFile") (EVar "outDir")) (EBinOp "++" (EApp (EVar "mdName") (EVar "md")) (ELit (LString ".md")))) (EApp (EVar "renderModulePage") (EVar "md")))) (DoExpr (EApp (EApp (EVar "writeLibraryPages") (EVar "outDir")) (EVar "rest")))))
(DTypeSig false "writeLibraryFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "writeLibraryFile" ((PVar "outDir") (PVar "name") (PVar "contents")) (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "outDir")) (EVar "name"))) (EVar "contents")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc:"))) (EApp (EApp (EVar "joinPath") (EVar "outDir")) (EVar "name"))) (EVar "msg"))))))
(DTypeSig false "checkPolicyHelpText" (TyCon "String"))
(DFunDef false "checkPolicyHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka check-policy — Check a plugin's inferred effects against an allow-list\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]\n")) (ELit (LString "\n")) (ELit (LString "  --allow L1,L2,...  effect labels the plugin is permitted to use, each\n")) (ELit (LString "                     granted whole (default: Cache,Log)\n")) (ELit (LString "  --policy FILE      the policy file the plugin must fit, as `medaka run\n")) (ELit (LString "                     --policy` reads it; a grant with a value goes here\n")) (ELit (LString "  --fn name          the function whose inferred effect row is checked\n")) (ELit (LString "                     (default: transform)\n")) (ELit (LString "\n")) (ELit (LString "Prints an accept/reject header; on accept, also runs the plugin on a\n")) (ELit (LString "sample request, unless the plugin reaches a function the sample run does\n")) (ELit (LString "not provide. Exit 0 on accept, 1 on reject. A plugin that fails on the\n")) (ELit (LString "sample is still accepted: one line after the header gives its error.\n")))))
(DTypeSig false "policyArgSpec" (TyCon "ArgSpec"))
(DFunDef false "policyArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "check-policy"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--allow")))) (ELit (LString "L1,L2,..."))) (ELit (LString "effect labels the plugin may use"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "the policy file the plugin must fit"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--fn")))) (ELit (LString "NAME"))) (ELit (LString "the function whose effect row is checked")))))))
(DTypeSig false "runCheckPolicyCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckPolicyCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "policyArgSpec")) (EVar "argv0"))) (DoLet false false (PVar "fn") (EApp (EApp (EVar "optDefault") (EApp (EApp (EVar "lastValue") (ELit (LString "--fn"))) (EVar "a"))) (ELit (LString "transform")))) (DoLet false true (PVar "refuse") (ELam ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check-policy: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))) (DoExpr (EMatch (ETuple (EApp (EVar "firstPositional") (EVar "a")) (EApp (EApp (EVar "flagValues") (ELit (LString "--allow"))) (EVar "a")) (EApp (EApp (EVar "flagValues") (ELit (LString "--policy"))) (EVar "a"))) (arm (PTuple (PCon "None") PWild PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name]")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple PWild (PCons PWild PWild) (PCons PWild PWild)) () (EApp (EVar "refuse") (ELit (LString "`--allow` and `--policy` each state the whole policy; give one")))) (arm (PTuple PWild PWild (PCons PWild (PCons PWild PWild))) () (EApp (EVar "refuse") (ELit (LString "`--policy` is given more than once; give one policy file")))) (arm (PTuple PWild (PCons PWild (PCons PWild PWild)) PWild) () (EApp (EVar "refuse") (ELit (LString "`--allow` is given more than once; name every label in one, with commas between them")))) (arm (PTuple (PCon "Some" (PVar "target")) PWild (PList (PVar "path"))) () (EBlock (DoLet false false (PVar "text") (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EApp (EVar "envOr") (EVar "samplePolicyEnv")) (ELit (LString ""))) (EApp (EVar "readPolicyFile") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkPolicyOf") (EVar "target")) (ETuple (EListLit (ELit (LString "--policy")) (EVar "path")) (EApp (EVar "Some") (EVar "text")))) (EApp (EApp (EVar "PolicyFile") (EVar "path")) (EVar "text"))) (EVar "fn"))))) (arm (PTuple (PCon "Some" (PVar "target")) (PVar "allow") PWild) () (EBlock (DoLet false false (PVar "labels") (EMatch (EVar "allow") (arm (PList (PVar "named")) () (EVar "named")) (arm PWild () (ELit (LString "Cache,Log"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkPolicyOf") (EVar "target")) (ETuple (EListLit (ELit (LString "--allow")) (EVar "labels")) (EVar "None"))) (EApp (EVar "AllowLabels") (EVar "labels"))) (EVar "fn")))))))))
(DTypeSig false "firstPositional" (TyFun (TyCon "Args") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "firstPositional" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EVar "None")) (arm (PCons (PVar "f") PWild) () (EApp (EVar "Some") (EVar "f")))))
(DTypeSig false "optDefault" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "optDefault" ((PCon "Some" (PVar "v")) PWild) (EVar "v"))
(DFunDef false "optDefault" ((PCon "None") (PVar "d")) (EVar "d"))
(DTypeSig false "checkPolicyOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "PolicyAsked") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "checkPolicyOf" ((PVar "target") (PTuple (PVar "given") (PVar "text")) (PVar "asked") (PVar "fn")) (EMatch (EApp (EApp (EApp (EVar "analyzeTarget") (ELit (LString "check-policy"))) (EVar "target")) (EVar "fn")) (arm (PCon "Err" (PVar "diags")) ((GBool (EBinOp "==" (EVar "diags") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "' entry found")))))) (EApp (EVar "dieMsg") (EBinOp "++" (ELit (LString "rejected. ")) (EVar "diags")))) (arm (PCon "Err" (PVar "diags")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. compiler analysis failed before policy evaluation; `medaka check ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` reports:"))))) (DoExpr (EApp (EVar "dieMsg") (EVar "diags"))))) (arm (PCon "Ok" (PVar "analysis")) () (EBlock (DoExpr (EMatch (ETuple (EVar "asked") (EApp (EVar "askedPolicy") (EVar "asked"))) (arm (PTuple (PCon "PolicyFile" PWild PWild) (PCon "Ok" (PVar "policy"))) ((GBool (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")))) (EApp (EApp (EApp (EVar "remarkJudged") (EVar "target")) (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiModules")) (EVar "policy"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "judgedPolicy") (EVar "target")) (EVar "given")) (EVar "text")) (EVar "fn")) (EApp (EApp (EApp (EVar "runCheckPolicy") (EVar "analysis")) (EVar "asked")) (EVar "fn"))))))))
(DTypeSig false "judgedPolicy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PolicyOutcome") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "judgedPolicy" (PWild PWild PWild PWild (PCon "PolicyReject" (PVar "report"))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EApp (EVar "displayText") (EVar "report")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DFunDef false "judgedPolicy" (PWild PWild PWild PWild (PCon "PolicyAccept" (PVar "header") (PCon "NoSample" (PVar "why")))) (EApp (EVar "putStr") (EApp (EVar "displayText") (EBinOp "++" (EVar "header") (EVar "why")))))
(DFunDef false "judgedPolicy" ((PVar "target") (PVar "given") (PVar "text") (PVar "fn") (PCon "PolicyAccept" (PVar "header") (PCon "Sample" (PVar "run")))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "run") (ELit LUnit))))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "displayText") (EVar "header")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoLet false false (PVar "policyText") (EMatch (EVar "text") (arm (PCon "Some" (PVar "read")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "samplePolicyEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "read"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "ended") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sampleRunEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EVar "policyText")) (EListLit (EApp (EVar "executablePath") (ELit LUnit)) (ELit (LString "check-policy")))) (EVar "given")) (EListLit (ELit (LString "--fn")) (EVar "fn") (EVar "target"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "displayText") (EApp (EApp (EApp (EVar "sampleReport") (EVar "target")) (EVar "fn")) (EVar "ended")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "analyzeTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis")))))))
(DFunDef false "analyzeTarget" ((PVar "verb") (PVar "target") (PVar "fn")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EVar "carryTargetProfile") (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "prelude") (EApp (EVar "orExit") (EApp (EVar "readPreludeSources") (EVar "stdlibDir")))) (DoLet false false (PVar "tsrc") (EApp (EVar "orExit") (EApp (EApp (EVar "readKeptTarget") (EVar "verb")) (EVar "target")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (arm (PCon "Ok" (PVar "modsWithPath")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedOf") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "linked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeLoaded") (EVar "prelude")) (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "fn")) (EVar "modsWithPath"))) (ELam ((PVar "analysis")) (EApp (EVar "Ok") (ERecordUpdate (EVar "analysis") ((fa "eaLinked" (EVar "linked"))))))))))))))
(DTypeSig false "linkedOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ForeignLib")))))))
(DFunDef false "linkedOf" ((PVar "stdlibDir") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedLibraries") (EVar "stdlibDir")) (EVar "target"))) (ELam ((PVar "linked")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "profile")) ((GBool (EBinOp "/=" (EApp (EVar "profileBackend") (EVar "profile")) (EVar "BackendLlvm")))) (EBlock (DoLet false false PWild (EMatch (EVar "linked") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: judged for this project's profile `")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "profile")))) (ELit (LString "`, which links no C library; a native build of it (`medaka build --target native`) is linked with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "nativeOnly")) (EVar "linked"))))) (ELit (LString ", and this verdict does not cover that binary")))))))) (DoExpr (EApp (EVar "Ok") (EListLit))))) (arm PWild () (EApp (EVar "Ok") (EVar "linked")))))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "ForeignLib") (TyCon "String")))
(DFunDef false "nativeOnly" ((PVar "lib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "lib") "flManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "lib") "flLine")))) (ELit (LString ")"))))
(DTypeSig false "entryInputs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs")))))
(DFunDef false "entryInputs" ((PLit (LString "main")) (PVar "modsD") (PVar "inputs")) (EApp (EApp (EApp (EVar "executedMainInputs") (EVar "inputs")) (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (ELit (LString "runMain")))))) (EVar "modsD")))
(DFunDef false "entryInputs" (PWild PWild (PVar "inputs")) (EVar "inputs"))
(DTypeSig false "analyzeLoaded" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis"))))))))))
(DFunDef false "analyzeLoaded" ((PVar "prelude") (PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "fn") (PVar "modsWithPath")) (EBlock (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "modsWithPath"))) (DoLet false false (PVar "pathMap") (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "modsWithPath"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "pathMap"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false PWild (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreD") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (DoLet false false (PVar "modsD") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "ds"))) (ETuple (EVar "mid") (EApp (EApp (EVar "desugarIn") (EVar "mid")) (EVar "ds"))))) (EVar "mods"))) (DoExpr (EApp (EApp (EVar "takeShippedPrelude") (EVar "unstaged")) (EVar "prelude"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EVar "analyzeProgramReport") (EFieldAccess (EVar "d") "fdInputs")) (EApp (EApp (EVar "valueMainCandidate") (EVar "coreD")) (EVar "modsD"))) (EVar "None")) (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EVar "entryInputs") (EVar "fn")) (EVar "modsD")) (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "modsWithPath"))) (fa "diManifestRequests" (EListLit (EApp (EApp (EVar "EntryOverPrelude") (EVar "fn")) (EVar "HostInvocation")))) (fa "diPreludeKey" (EApp (EVar "Some") (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc")))))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "modsWithPath")) (EVar "modsD"))))))) (DoExpr (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))) (arm (PCon "Some" (PVar "analysis")) () (EBlock (DoLet false false (PVar "residual") (EFieldAccess (EFieldAccess (EVar "analysis") "eaElab") "erResidual")) (DoLet false false (PVar "errors") (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleErrors")) (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EFieldAccess (EVar "front") "foDiags")))) (DoExpr (EMatch (EApp (EVar "joinedOrNone") (EVar "errors")) (arm (PCon "Some" (PVar "errText")) () (EApp (EVar "Err") (EVar "errText"))) (arm (PCon "None") () (EIf (EApp (EVar "isNone") (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trChecked")) (EMatch (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trResidual") (arm (PAs "missing" (PCons PWild PWild)) ((GBool (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "tcCode") (EApp (EVar "snd") (EVar "p"))) (EVar "TManifestEntry")))) (EVar "missing")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "' entry found"))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "residualOrGeneric") (EVar "pathMap")) (EVar "target")) (EVar "residual"))))) (EApp (EVar "Ok") (EVar "analysis"))))))))))))
(DTypeSig false "manifestHelpText" (TyCon "String"))
(DFunDef false "manifestHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka manifest — Emit a module's verified capability manifest as TOML\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka manifest <file.mdk> [--fn name]\n")) (ELit (LString "\n")) (ELit (LString "  --fn name  the function whose inferred effect row is emitted\n")) (ELit (LString "             (default: main)\n")) (ELit (LString "\n")) (ELit (LString "Prints a [package.capabilities] TOML block: one entry per effect label\n")) (ELit (LString "in the function's inferred effect row (a prefix-param becomes a string\n")) (ELit (LString "value; a Unit/top param becomes `true`).\n")))))
(DTypeSig false "manifestArgSpec" (TyCon "ArgSpec"))
(DFunDef false "manifestArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "manifest"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--fn")))) (ELit (LString "NAME"))) (ELit (LString "the function whose effect row is emitted")))))))
(DTypeSig false "runManifestCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runManifestCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "manifestArgSpec")) (EVar "argv0"))) (DoExpr (EApp (EVar "runManifestArgs") (EApp (EApp (EVar "ManifestArgs") (EApp (EVar "firstPositional") (EVar "a"))) (EApp (EApp (EVar "optDefault") (EApp (EApp (EVar "lastValue") (ELit (LString "--fn"))) (EVar "a"))) (ELit (LString "main"))))))))
(DTypeSig false "runManifestArgs" (TyFun (TyCon "ManifestArgs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runManifestArgs" ((PCon "ManifestArgs" (PCon "None") PWild)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka manifest <file.mdk> [--fn name]"))))
(DFunDef false "runManifestArgs" ((PCon "ManifestArgs" (PCon "Some" (PVar "target")) (PVar "fn"))) (EMatch (EApp (EApp (EApp (EVar "analyzeTarget") (ELit (LString "manifest"))) (EVar "target")) (EVar "fn")) (arm (PCon "Err" (PVar "diags")) () (EApp (EVar "dieMsg") (EVar "diags"))) (arm (PCon "Ok" (PVar "analysis")) () (EBlock (DoLet false false (PVar "refused") (EIf (EBinOp "==" (EVar "fn") (ELit (LString "main"))) (EApp (EVar "mainEntryError") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiEntryDecls")) (EVar "None"))) (DoExpr (EMatch (ETuple (EVar "refused") (EApp (EApp (EVar "runManifest") (EVar "analysis")) (EVar "fn"))) (arm (PTuple (PCon "Some" (PVar "d")) PWild) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "ppMainEntryError") (EApp (EVar "readFileSafe") (EVar "target"))) (EVar "target")) (EVar "d")))) (arm (PTuple (PCon "None") (PCon "Ok" (PVar "toml"))) () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "toml"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EApp (EVar "displayText") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString ""))))))) (EApp (EVar "linkedRemarks") (EFieldAccess (EVar "analysis") "eaLinked")))) (DoExpr (EApp (EApp (EVar "remarkManifest") (EVar "target")) (EVar "toml"))))) (arm (PTuple (PCon "None") (PCon "Err" (PVar "refusal"))) () (EApp (EVar "dieMsg") (EVar "refusal")))))))))
(DTypeSig false "remarkManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "remarkManifest" ((PVar "target") (PVar "toml")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "manifestRemarks") (EVar "absolute")) (EApp (EVar "Some") (EVar "target"))) (EVar "toml"))))))
(DTypeSig false "lintArgSpec" (TyCon "ArgSpec"))
(DFunDef false "lintArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "lint"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--fix")))) (ELit (LString "rewrite fixable findings in place"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--unsafe-fixes")))) (ELit (LString "with --fix: also apply fixes that may change behaviour"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--cache")))) (ELit (LString "reuse per-file results for unchanged files"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--disable")))) (ELit (LString "r1,r2,..."))) (ELit (LString "suppress findings from the named rules"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--only")))) (ELit (LString "r1,..."))) (ELit (LString "keep only findings from the named rules"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--deny")))) (ELit (LString "r1,..."))) (ELit (LString "promote findings from the named rules to error"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--baseline")))) (ELit (LString "<file>"))) (ELit (LString "error only where a file's per-rule count exceeds its row in <file>"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--write-baseline")))) (ELit (LString "<file>"))) (ELit (LString "regenerate <file> from this run instead of reporting"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--exempt")))) (ELit (LString "<file>"))) (ELit (LString "drop each listed file's findings of its listed rules"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--list-rules")))) (ELit (LString "list every rule with its metadata"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--markdown")))) (ELit (LString "with --list-rules: render docs/ops/LINT-RULES.md"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--scope")))) (ELit (LString "universal|internal"))) (ELit (LString "with --list-rules: keep one scope"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--ratchet")))) (ELit (LString "gated|baselined"))) (ELit (LString "with --list-rules: keep one ratchet"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--tier")))) (ELit (LString "file|cross"))) (ELit (LString "with --list-rules: keep one rule tier"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--names")))) (ELit (LString "with --list-rules: print only the rule names"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--explain")))) (ELit (LString "<rule>"))) (ELit (LString "print a rule's summary and documentation"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--internal")))) (ELit (LString "run the internal-scope rules on every target, manifest or not")))))))
(DTypeSig false "runLintCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "lintArgSpec")) (EVar "argv0"))) (DoExpr (EIf (EApp (EApp (EVar "flag") (ELit (LString "--list-rules"))) (EVar "a")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "assertRegistryViewFlags") (ELit (LString "--list-rules"))) (EVar "listRulesBannedFlags")) (EVar "a"))) (DoExpr (EApp (EVar "runLintListRules") (EVar "a")))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--explain"))) (EVar "a"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "assertRegistryViewFlags") (ELit (LString "--explain"))) (EVar "explainBannedFlags")) (EVar "a"))) (DoExpr (EApp (EVar "runLintExplain") (EVar "a")))) (EBlock (DoExpr (EApp (EVar "assertNoListOnlyFlags") (EVar "a"))) (DoExpr (EApp (EVar "runLintTargets") (EVar "a")))))))))
(DTypeSig false "lintRunFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lintRunFlags" () (EListLit (ELit (LString "--fix")) (ELit (LString "--unsafe-fixes")) (ELit (LString "--cache")) (ELit (LString "--internal")) (ELit (LString "--disable")) (ELit (LString "--only")) (ELit (LString "--deny")) (ELit (LString "--baseline")) (ELit (LString "--write-baseline")) (ELit (LString "--exempt"))))
(DTypeSig false "listRulesBannedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "listRulesBannedFlags" () (EBinOp "++" (EListLit (ELit (LString "--explain"))) (EVar "lintRunFlags")))
(DTypeSig false "explainBannedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "explainBannedFlags" () (EBinOp "++" (EListLit (ELit (LString "--json")) (ELit (LString "--markdown")) (ELit (LString "--names")) (ELit (LString "--scope")) (ELit (LString "--ratchet")) (ELit (LString "--tier"))) (EVar "lintRunFlags")))
(DTypeSig false "flagGiven" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "flagGiven" ((PVar "a") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "flag") (EVar "n")) (EVar "a")) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (EVar "n")) (EVar "a")))))
(DTypeSig false "assertRegistryViewFlags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertRegistryViewFlags" ((PVar "mode") (PVar "banned") (PVar "a")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EMethodRef "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EVar "banned"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "a") "positionals"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " takes no target paths")))) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "bad"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " cannot be combined with "))) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString "")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mode") (ELit (LString "--list-rules"))) (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a"))) (EApp (EVar "assertMarkdownTakesNoFilter") (EVar "a")) (ELit LUnit)))))))
(DTypeSig false "assertMarkdownTakesNoFilter" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertMarkdownTakesNoFilter" ((PVar "a")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EMethodRef "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EListLit (ELit (LString "--json")) (ELit (LString "--names")) (ELit (LString "--scope")) (ELit (LString "--ratchet")) (ELit (LString "--tier"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "bad"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " cannot be combined with --markdown")))) (ELit LUnit)))))
(DTypeSig false "assertNoListOnlyFlags" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertNoListOnlyFlags" ((PVar "a")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--names"))) (EVar "a"))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a")))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--ratchet"))) (EVar "a")))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--tier"))) (EVar "a")))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --markdown/--names/--scope/--ratchet/--tier require --list-rules"))) (ELit LUnit)))
(DTypeSig false "runLintListRules" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintListRules" ((PVar "a")) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a")) (EApp (EVar "putStr") (EVar "rulesPageMarkdown")) (EBlock (DoLet false false (PVar "picked") (EApp (EApp (EApp (EVar "selectRuleRows") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--ratchet"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--tier"))) (EVar "a")))) (DoExpr (EMatch (EVar "picked") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "rows")) () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a")) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsJson") (EVar "rows"))) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--names"))) (EVar "a")) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsNames") (EVar "rows"))) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsText") (EVar "rows")))))))))))
(DTypeSig false "runLintExplain" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintExplain" ((PVar "a")) (EMatch (EApp (EApp (EVar "optDefault") (EApp (EApp (EVar "flagValue") (ELit (LString "--explain"))) (EVar "a"))) (ELit (LString ""))) (arm (PLit (LString "")) () (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --explain needs a rule name")))) (arm (PVar "name") () (EMatch (EApp (EVar "explainRule") (EVar "name")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStrLn") (EVar "text")))))))
(DTypeSig false "runLintTargets" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintTargets" ((PVar "a")) (EBlock (DoLet false false (PVar "disableNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--disable"))) (EVar "a"))) (DoLet false false (PVar "onlyNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--only"))) (EVar "a"))) (DoLet false false (PVar "denyNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--deny"))) (EVar "a"))) (DoExpr (EApp (EVar "assertLintRuleNames") (EBinOp "++" (EBinOp "++" (EVar "disableNames") (EVar "onlyNames")) (EVar "denyNames")))) (DoLet false false (PVar "fixMode") (EApp (EApp (EVar "flag") (ELit (LString "--fix"))) (EVar "a"))) (DoExpr (EApp (EVar "assertUnsafeFixesNeedFix") (EVar "a"))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoLet false false (PVar "baselineArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--baseline"))) (EVar "a"))) (DoLet false false (PVar "writeBaselineArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--write-baseline"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "assertBaselineFlagsCoherent") (EVar "baselineArg")) (EVar "writeBaselineArg")) (EVar "fixMode"))) (DoLet false false (PVar "exemptArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--exempt"))) (EVar "a"))) (DoLet false false (PVar "fileArgs") (EFieldAccess (EVar "a") "positionals")) (DoExpr (EApp (EVar "assertLintTargetsExist") (EVar "fileArgs"))) (DoLet false false (PVar "files") (EApp (EVar "resolveLintTargets") (EVar "fileArgs"))) (DoExpr (EApp (EVar "assertLintTargetsNonEmpty") (EVar "files"))) (DoExpr (EApp (EApp (EApp (EVar "assertInternalRulesReachable") (EApp (EApp (EVar "flag") (ELit (LString "--internal"))) (EVar "a"))) (EBinOp "++" (EVar "onlyNames") (EVar "denyNames"))) (EVar "files"))) (DoLet false false (PVar "indexResult") (EApp (EApp (EApp (EApp (EVar "indexForRun") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "onlyNames")) (EVar "disableNames")) (EVar "files"))) (DoExpr (EMatch (EVar "indexResult") (arm (PCon "Err" (PVar "faults")) () (EBlock (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "putStr") (EApp (EVar "cjAllToJson") (EApp (EApp (EMethodRef "map") (ELam ((PRec "StdlibIndexError" ((rf "path" None) (rf "source" None) (rf "diagnostic" None)) false)) (ETuple (EVar "path") (EVar "source") (EListLit (EVar "diagnostic"))))) (EVar "faults")))) (EApp (EApp (EDictApp "each") (ELam ((PRec "StdlibIndexError" ((rf "path" None) (rf "source" None) (rf "diagnostic" None)) false)) (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "lintIndexErrorText") (EVar "source")) (EVar "path")) (EVar "diagnostic"))))) (EVar "faults")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "stdlibIdx")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLintWithIndex") (EVar "stdlibIdx")) (EVar "a")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "fixMode")) (EVar "jsonMode")) (EVar "baselineArg")) (EVar "writeBaselineArg")) (EVar "exemptArg")) (EVar "files")))))))
(DTypeSig false "lintIndexErrorText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "lintIndexErrorText" ((PVar "source") (PVar "path") (PVar "d")) (EApp (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliSrc") (EVar "source")) (EVar "path"))) (EVar "d")))
(DTypeSig false "runLintWithIndex" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))))))))
(DFunDef false "runLintWithIndex" ((PVar "stdlibIdx") (PVar "a") (PVar "disableNames") (PVar "onlyNames") (PVar "denyNames") (PVar "fixMode") (PVar "jsonMode") (PVar "baselineArg") (PVar "writeBaselineArg") (PVar "exemptArg") (PVar "files")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "baseCtx") (EApp (EApp (EVar "loadLintBaselineCtx") (EVar "cwd")) (EVar "baselineArg"))) (DoLet false false (PVar "exempt") (EApp (EApp (EVar "loadLintExempt") (EVar "cwd")) (EVar "exemptArg"))) (DoLet false false (PVar "internalFlag") (EApp (EApp (EVar "flag") (ELit (LString "--internal"))) (EVar "a"))) (DoExpr (EIf (EApp (EVar "isSome") (EVar "writeBaselineArg")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLintWriteBaselineCmd") (EVar "stdlibIdx")) (EVar "internalFlag")) (EVar "exempt")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "cwd")) (EApp (EApp (EVar "optDefault") (EVar "writeBaselineArg")) (ELit (LString "")))) (EVar "files")) (EIf (EVar "jsonMode") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLintJsonCmd") (EVar "stdlibIdx")) (EVar "internalFlag")) (EVar "exempt")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "baseCtx")) (EVar "files")) (EBlock (DoLet false false (PVar "multiFile") (EMatch (EVar "files") (arm (PCons PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (DoLet false false (PVar "cacheCtx") (EApp (EApp (EVar "lintCacheCtx") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "fixMode"))) (DoLet false false (PVar "run") (ERecordCreate "LintRun" ((fa "lrInternal" (EVar "internalFlag")) (fa "lrExempt" (EVar "exempt")) (fa "lrFix" (EVar "fixMode")) (fa "lrUnsafe" (EApp (EApp (EVar "flag") (ELit (LString "--unsafe-fixes"))) (EVar "a"))) (fa "lrMulti" (EVar "multiFile"))))) (DoLet false false (PTuple (PVar "perFileErr") (PVar "entries")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lintFilesGo") (EVar "stdlibIdx")) (EVar "run")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "baseCtx")) (EVar "cacheCtx")) (EVar "files")) (EVar "False"))) (DoLet false false (PVar "crossErr") (EIf (EBinOp "&&" (EVar "multiFile") (EApp (EVar "not") (EVar "fixMode"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProjectReport") (EVar "stdlibIdx")) (EVar "internalFlag")) (EVar "exempt")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "entries")) (EVar "False"))) (DoLet false false PWild (EMatch (EVar "cacheCtx") (arm (PCon "Some" (PTuple (PVar "cacheDir") (PVar "stamp"))) () (EApp (EApp (EApp (EVar "storeEntries") (EVar "cacheDir")) (EVar "stamp")) (EVar "entries"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EVar "perFileErr") (EVar "crossErr")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig false "assertBaselineFlagsCoherent" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertBaselineFlagsCoherent" ((PVar "baselineArg") (PVar "writeArg") (PVar "fixMode")) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "baselineArg")) (EApp (EVar "isSome") (EVar "writeArg"))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --baseline and --write-baseline are mutually exclusive"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "writeArg")) (EVar "fixMode")) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --write-baseline cannot be combined with --fix"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "baselineArg")) (EVar "fixMode")) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --baseline cannot be combined with --fix"))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "assertUnsafeFixesNeedFix" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertUnsafeFixesNeedFix" ((PVar "a")) (EIf (EBinOp "&&" (EApp (EApp (EVar "flag") (ELit (LString "--unsafe-fixes"))) (EVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--fix"))) (EVar "a")))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --unsafe-fixes requires --fix"))) (ELit LUnit)))
(DTypeSig false "loadLintBaselineCtx" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "LintBaseline")))))))
(DFunDef false "loadLintBaselineCtx" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "loadLintBaselineCtx" ((PVar "cwd") (PCon "Some" (PVar "path"))) (EMatch (EApp (EVar "readLintBaseline") (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EVar "None")))) (arm (PCon "Ok" (PVar "base")) () (EApp (EVar "Some") (ETuple (EVar "cwd") (EVar "base"))))))
(DTypeSig false "loadLintExempt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "LintExempt")))))
(DFunDef false "loadLintExempt" (PWild (PCon "None")) (EVar "noExempt"))
(DFunDef false "loadLintExempt" ((PVar "cwd") (PCon "Some" (PVar "path"))) (EMatch (EApp (EApp (EApp (EVar "readLintExempt") (EVar "allRuleNames")) (EVar "cwd")) (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EVar "noExempt")))) (arm (PCon "Ok" (PVar "table")) () (EVar "table"))))
(DTypeSig false "runLintWriteBaselineCmd" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Bool") (TyFun (TyCon "LintExempt") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "runLintWriteBaselineCmd" ((PVar "idx") (PVar "internalFlag") (PVar "exempt") (PVar "disableNames") (PVar "onlyNames") (PVar "denyNames") (PVar "cwd") (PVar "out") (PVar "files")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lintFilesToDiagTriples") (EVar "idx")) (EVar "internalFlag")) (EVar "exempt")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "None")) (EVar "files"))) (DoLet false false (PVar "parseFailures") (EApp (EApp (EDictApp "flatMap") (EVar "lintBaselineParseFailures")) (EVar "triples"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "parseFailures")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EVar "emitWarningLines") (EVar "parseFailures"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EBlock (DoLet false false (PVar "perFile") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "baselineFileCodes") (EVar "cwd")) (EVar "t")))) (EVar "triples"))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "out")) (EApp (EVar "renderLintBaseline") (EVar "perFile"))) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "out")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: wrote ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "files"))))) (ELit (LString " file(s)"))))))))))))
(DTypeSig false "lintBaselineParseFailures" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lintBaselineParseFailures" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path"))) (EApp (EApp (EMethodRef "filter") (EVar "isLintParseDiagnostic")) (EVar "diags"))))
(DTypeSig false "isLintParseDiagnostic" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isLintParseDiagnostic" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild)) (EApp (EVar "diagIdIsSyntax") (EVar "code")))
(DTypeSig false "lintNamesOf" (TyFun (TyCon "String") (TyFun (TyCon "Args") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lintNamesOf" ((PVar "nm") (PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (EVar "nm")) (EVar "a")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "splitLintNames") (EVar "v")))))
(DTypeSig false "assertLintRuleNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintRuleNames" ((PVar "names")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "allRuleNames"))))) (EVar "names"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "bad")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: unknown rule ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " (known: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "allRuleNames")))) (ELit (LString ")"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))
(DTypeSig false "assertInternalRulesReachable" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertInternalRulesReachable" ((PVar "internalFlag") (PVar "names") (PVar "files")) (EMatch (EApp (EApp (EApp (EVar "inactiveInternalRuleUse") (EVar "internalFlag")) (EVar "names")) (EVar "files")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "assertLintTargetsNonEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintTargetsNonEmpty" ((PCons PWild PWild)) (ELit LUnit))
(DFunDef false "assertLintTargetsNonEmpty" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: no .mdk files found"))))
(DTypeSig false "assertLintTargetsExist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintTargetsExist" ((PList)) (ELit LUnit))
(DFunDef false "assertLintTargetsExist" ((PVar "targets")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EVar "lintTargetExists") (EVar "t"))))) (EVar "targets"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "missing")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka lint: these targets do not exist:")))) (DoExpr (EApp (EVar "dieMsg") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "missing"))))))))))
(DTypeSig false "assertSnapshotTargetsExist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertSnapshotTargetsExist" ((PVar "files")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "f"))))) (EVar "files"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "missing")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: these targets do not exist:")))) (DoExpr (EApp (EVar "dieMsg") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "missing"))))))))))
(DTypeSig false "assertBlessIsScoped" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "assertBlessIsScoped" ((PVar "blessOn") (PVar "targets")) (EIf (EBinOp "||" (EApp (EVar "not") (EVar "blessOn")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "targets")))) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: --bless requires explicit targets; there is no whole-suite bless")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "  name what you are approving, such as:")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "    medaka snapshot --bless --out test/snapshots/compiler compiler/frontend/lexer.mdk")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "  or, family-aware: sh test/snapshot_bless.sh --bless compiler/frontend/lexer.mdk")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))
(DTypeSig false "snapshotHelpText" (TyCon "String"))
(DFunDef false "snapshotHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka snapshot — Per-stage snapshot tests\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka snapshot [--check | --new | --bless] <paths...>\n")) (ELit (LString "                  [--out <dir>] [--stages <a,b,...>] [--isolate]\n")) (ELit (LString "\n")) (ELit (LString "One mode is REQUIRED, and the three are mutually exclusive:\n")) (ELit (LString "  --check   compare against the existing snapshot; write nothing\n")) (ELit (LString "  --new     create a MISSING snapshot; never touch an existing one\n")) (ELit (LString "  --bless   rewrite an EXISTING snapshot; never create one; requires\n")) (ELit (LString "            explicit targets (no whole-suite bless)\n")) (ELit (LString "\n")) (ELit (LString "  --out <dir>       snapshot directory (default derived from MEDAKA_ROOT)\n")) (ELit (LString "  --root <dir>      compiler/stdlib root, overriding MEDAKA_ROOT\n")) (ELit (LString "  --stages a,b,...  restrict to the named stages (default: every stage)\n")) (ELit (LString "  --isolate         run one process per fixture (debug aid for a crasher)\n")) (ELit (LString "\n")) (ELit (LString "  --worker          INTERNAL, not for direct use: the supervisor re-spawns\n")) (ELit (LString "                    this binary with --worker to render one batch in a child\n")) (ELit (LString "                    process, so a fixture that crashes the renderer does not\n")) (ELit (LString "                    take the run down. Documented because the verb parses it\n")) (ELit (LString "                    (an undocumented arm is a lie by omission), not because\n")) (ELit (LString "                    you should type it.\n")) (ELit (LString "\n")) (ELit (LString "A path may be a file or directory (recursively expanded).\n")))))
(DTypeSig false "snapshotArgSpec" (TyCon "ArgSpec"))
(DFunDef false "snapshotArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "snapshot"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "compare against the existing snapshot; write nothing"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--new")))) (ELit (LString "create a MISSING snapshot; never touch an existing one"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--bless")))) (ELit (LString "rewrite an EXISTING snapshot; requires explicit targets"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--isolate")))) (ELit (LString "run one process per fixture"))) (EApp (EVar "internal") (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--worker")))) (ELit (LString "INTERNAL: render one batch in a child process")))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")))) (ELit (LString "DIR"))) (ELit (LString "snapshot directory"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--root")))) (ELit (LString "DIR"))) (ELit (LString "compiler/stdlib root, overriding MEDAKA_ROOT"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--stages")))) (ELit (LString "a,b,..."))) (ELit (LString "restrict to the named stages")))))))
(DTypeSig false "runSnapshotCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runSnapshotCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "snapshotArgSpec")) (EVar "argv0"))) (DoLet false false (PVar "root") (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--root"))) (EVar "a")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))))) (DoLet false false (PVar "sel") (EApp (EVar "snapshotStages") (EVar "a"))) (DoLet false false (PVar "targets") (EFieldAccess (EVar "a") "positionals")) (DoExpr (EApp (EApp (EVar "assertBlessIsScoped") (EApp (EApp (EVar "flag") (ELit (LString "--bless"))) (EVar "a"))) (EVar "targets"))) (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EApp (EVar "assertSnapshotTargetsExist") (EVar "files"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "files")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka snapshot [--check|--new|--bless] [--out <dir>] [--stages <a,b,…>] <paths...>")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--worker"))) (EVar "a")) (EApp (EApp (EApp (EVar "runSnapshotWorker") (EVar "root")) (EVar "sel")) (EVar "files")) (EMatch (EApp (EVar "snapshotMode") (EVar "a")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: pass --check, --new or --bless; exactly one mode is required")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Some" (PVar "mode")) () (EBlock (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSnapshotSupervisor") (EVar "root")) (EVar "mode")) (EApp (EApp (EVar "flag") (ELit (LString "--isolate"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a"))) (EVar "sel")) (EVar "files"))) (DoExpr (EIf (EVar "ok") (ELit LUnit) (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))))
(DTypeSig false "snapshotMode" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "SnapMode")))))
(DFunDef false "snapshotMode" ((PVar "a")) (EBlock (DoLet false false (PVar "modes") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "flag") (EVar "f")) (EVar "a")))) (EListLit (ELit (LString "--check")) (ELit (LString "--new")) (ELit (LString "--bless"))))) (DoExpr (EMatch (EVar "modes") (arm (PList (PLit (LString "--check"))) () (EApp (EVar "Some") (EVar "SnapCheck"))) (arm (PList (PLit (LString "--new"))) () (EApp (EVar "Some") (EVar "SnapNew"))) (arm (PList (PLit (LString "--bless"))) () (EApp (EVar "Some") (EVar "SnapBless"))) (arm (PList) () (EVar "None")) (arm (PVar "many") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka snapshot: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "many")))) (ELit (LString " are mutually exclusive; pass one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EVar "None"))))))))
(DTypeSig false "snapshotStages" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "snapshotStages" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--stages"))) (EVar "a")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "spec")) () (EMatch (EApp (EVar "parseStages") (EVar "spec")) (arm (PCon "Ok" (PVar "names")) () (EVar "names")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka snapshot: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EListLit))))))))
(DTypeSig false "replArgSpec" (TyCon "ArgSpec"))
(DFunDef false "replArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "repl"))) (EListLit (EApp (EApp (EApp (EVar "oneOf") (EListLit (ELit (LString "--engine")))) (EListLit (ELit (LString "eval")) (ELit (LString "vm")))) (ELit (LString "evaluation engine (default: vm)"))))))
(DTypeSig false "replUsageLine" (TyCon "String"))
(DFunDef false "replUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka repl — Start the interactive REPL\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka repl     Start an interactive session that reads expressions\n")) (ELit (LString "                 from stdin, evaluates them, and prints results until\n")) (ELit (LString "                 stdin closes (EOF) or you enter :quit.\n")) (ELit (LString "\n")) (ELit (LString "Options:\n")) (ELit (LString "  --engine eval|vm   evaluation engine (default: vm)\n")))))
(DTypeSig false "judgeReplCwd" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust"))))
(DFunDef false "judgeReplCwd" ((PVar "stdlibDir")) (EApp (EVar "orExit") (EApp (EVar "judgeReplProject") (EVar "stdlibDir"))))
(DTypeSig false "runReplCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runReplCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "replUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runReplCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "replUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runReplCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "replArgSpec")) (EVar "argv"))) (DoExpr (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "startRepl") (EBinOp "/=" (EApp (EApp (EVar "lastValue") (ELit (LString "--engine"))) (EVar "a")) (EApp (EVar "Some") (ELit (LString "eval")))))) (arm (PCons (PVar "stray") PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "replArgSpec")) (EVar "stray")))) (DoExpr (EApp (EVar "dieMsg") (EVar "replUsageLine")))))))))
(DTypeSig false "startRepl" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "startRepl" ((PVar "session")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "trusted") (EApp (EVar "judgeReplCwd") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (ELam ((PVar "prelude")) (ELet false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (ELet false (PVar "preludeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "initSession") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "trusted")) (ELet false PWild (EApp (EApp (EVar "takeShippedPrelude") (EVar "unstaged")) (EVar "prelude")) (EIf (EVar "session") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "openHost") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (EVar "prelude")) (EVar "trusted"))) (ELam ((PVar "host")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "newSession") (EVar "host"))) (ELam ((PVar "opened")) (EApp (EVar "Ok") (EApp (EApp (EVar "sessionLoop") (EVar "host")) (EVar "opened"))))))) (EApp (EVar "Ok") (EApp (EVar "replLoop") (ELit LUnit))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "lspArgSpec" (TyCon "ArgSpec"))
(DFunDef false "lspArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "lsp"))) (EListLit)))
(DTypeSig false "lspUsageLine" (TyCon "String"))
(DFunDef false "lspUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka lsp — Run the Language Server Protocol server over stdio\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka lsp     Start the server; it reads JSON-RPC requests from stdin\n")) (ELit (LString "                 and writes responses to stdout until stdin closes (EOF).\n")) (ELit (LString "                 This is the normal, correct behavior for an LSP stdio\n")) (ELit (LString "                 server — it is not supposed to be interactive.\n")))))
(DTypeSig false "runLspCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLspCmd" ((PList)) (EApp (EVar "runLspServerFromEnv") (ELit LUnit)))
(DFunDef false "runLspCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "lspUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runLspCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "lspUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runLspCmd" ((PCons (PVar "bad") PWild)) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "lspArgSpec")) (EVar "bad")))) (DoExpr (EApp (EVar "dieMsg") (EVar "lspUsageLine")))))
(DTypeSig false "runLspServerFromEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLspServerFromEnv" (PWild) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "runServer") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EVar "medakaVersion"))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "mcpArgSpec" (TyCon "ArgSpec"))
(DFunDef false "mcpArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "mcp"))) (EListLit)))
(DTypeSig false "mcpUsageLine" (TyCon "String"))
(DFunDef false "mcpUsageLine" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka mcp — Run the MCP server over stdio (JSON-RPC for agents)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka mcp     Start the server; it reads JSON-RPC requests from stdin\n")) (ELit (LString "                 and writes responses to stdout until stdin closes (EOF).\n")) (ELit (LString "                 This is the normal, correct behavior for an MCP stdio\n")) (ELit (LString "                 server — it is not supposed to be interactive.\n")))))
(DTypeSig false "runMcpCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runMcpCmd" ((PList)) (EApp (EVar "runMcpServerFromEnv") (ELit LUnit)))
(DFunDef false "runMcpCmd" ((PCons (PLit (LString "--help")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "mcpUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runMcpCmd" ((PCons (PLit (LString "-h")) PWild)) (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "mcpUsageLine"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 0))))))
(DFunDef false "runMcpCmd" ((PCons (PVar "bad") PWild)) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "unknownFlagMessage") (EVar "mcpArgSpec")) (EVar "bad")))) (DoExpr (EApp (EVar "dieMsg") (EVar "mcpUsageLine")))))
(DTypeSig false "runMcpServerFromEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runMcpServerFromEnv" (PWild) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "runMcpServer") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EVar "buildSources")) (EVar "medakaVersion"))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
