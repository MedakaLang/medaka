# META
source_lines=4952
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_cmd.mdk — `medaka test` logic (doctests + property tests),
-- factored out of test_main.mdk so BOTH the interpreted driver (test_main.mdk)
-- and the native CLI (medaka_cli.mdk's runTestCmd) share one implementation.
--
-- This file is over 3,000 code lines because the driver, its report twin and the
-- three engines' per-file orchestration share one prepared pair and one abort
-- rule, so they live together.  The merged-probe glue (`mergingEngine` and
-- the functions it calls) stays here: it reads `ProgramTrees` and the property
-- phase, which `native_probe.mdk` cannot import without a cycle.
--
-- Exports:
--   runTest options report runtimeP coreP target roots
--                                         read the three sources + drive
--   rootsOrDefault target roots           default roots to [dirOf target]
--   dirOf path                            dirname on a POSIX path
--
-- Mirrors `./_build/default/bin/main.exe test <file.mdk>` byte-for-byte for the
-- doctest phase and (passing) prop phase:
--
--   running doctests in <file>
--     ok   <file>:<line>: <input>
--     FAIL <file>:<line>: <input>
--          expected: <e>
--            actual: <a>
--     ERROR <file>:<line>: <input>
--           <msg>
--   <blank>
--   <file>: P/T passed[ (F failed, E errors)]
--   Testing "<prop>" ... OK (100 tests)        -- prop phase, only if props exist
--   <blank>
--   N passed, M failed
--
-- The doctest/prop phases route EVERY file through the multi-module path
-- (DRIVER-COLLAPSE Phase 1+3): a no-import file uses the degenerate 1-module case
-- (elaborateOne/elaborateModules over [(rootId, decls)] + evalModulesRootEnvFacts); an import-bearing file loads its real sibling graph
-- (the located loader + elaborateModules + evalModulesWith), so cross-module
-- instances/values resolve.  Neither path calls the flat
-- elaborateDict/evalProgram anymore.  An import-bearing target loads and
-- elaborates its graph exactly ONCE per invocation: `prepareMulti` owns that
-- load, that elaboration and the typecheck gate derived from it.
-- `rootId` is `canonicalPathId deps roots target`,
-- the key the loader's mint gives this file when a sibling's `import <name>`
-- reaches it: measured from the outermost search root containing it, and the
-- file's own path when its spelling names another module (a stdlib module's
-- name, a dotted name); a file behind a symlinked directory is measured at
-- the target's path as typed, as an import of it is.  So a module that is
-- both a test target and a sibling's import dependency carries one key,
-- whether or not the two files share a directory: the outermost root depends
-- only on the set of roots each file's own `entrySearchRoots` walk reaches,
-- and both walk up to the same
-- `medaka.toml`.  The entry of a graph load keeps its first-root key
-- (`mintEntry`), which differs from this one for a target below its own
-- `medaka.toml`.

import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Decl(..), Expr, Loc(..)}
import tools.target_parse.{
  TestTarget(..),
  parsedTarget,
  parseTargetResult,
  targetRaw,
  targetDesugared,
  targetExamples,
}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.resolve.{
  ResError,
  ResolvedProgram,
  TrustClasses,
  internalGuardFor,
  openWalk,
  ownClasses,
  resErrorLoc,
  resolveFile,
  ResolveWalk,
  resolveGraph,
  resolveLastAgain,
  resolveProgramG2,
  resolvedCore,
  resolvedErrorsByFile,
  resolvedErrorsByModule,
  resolvedModules,
}
import driver.loader.{
  loadProgramFilesLocatedCachedSourcesNotesE,
  stdlibOwnership,
  dropPathTriple,
  modIdToPath,
  LoadError(..),
  packageFaultsOf,
  targetSearchRoots,
  canonicalPathId,
  readDeps,
  findProjectRoot,
  findProjectRootOrSelf,
  readSource,
  projectTrust,
  heldTrust,
  EntryTrust(..),
  entryTrust,
  heldEntryTrust,
}
import driver.build_cmd.{readPreludeSources, defaultMedakaRoot}
import driver.package_graph.{entryDirOfRoots}
import driver.interface_files.{
  loadPreludeInterface,
  loadPreludeElab,
  treesLoaded,
  seedStdlibTreeFiles,
  shippedModuleParser,
  withHeldPrelude,
  FileVerdict,
  SideFile(..),
  PreludeInputs(..),
  staleLine,
  preludeDeclsVerdict,
  reportStaleLine,
}
import driver.profile_select.{carryManifestProfile}
import types.typecheck.{
  TcDiag(..),
  driveInputsFor,
  elaborateModules,
  elaborateModulesChainReport,
  elaborateModulesWithReport,
}
import types.tc_types.{
  DriveInputs(..), DriveOutputs, ElabResult(..), StepKeys(..)
}
import types.publish.{TcReport}
import types.module_interface.{retainModuleInterfaces}
import types.target_profile.{selectedProfile}
import driver.main_autoprint.{valueMainCandidate}
import types.private_mangle.{mangleCtorCollisionsPair}
import types.program_facts.{ProgramFacts, factsOfElab, withSibling}
import frontend.ast.{SiblingPair, programIsCore, injectIntoLast}
import eval.eval.{
  Value(..),
  EvalEnv,
  evalOneRootEnvFacts,
  evalModulesRootEvalEnvFacts,
  evalModulesRootEnvFacts,
  currentEvalFile,
  modulePathMap,
  readOutput,
  resetOutput,
  testCapableExterns,
  seedRunRng,
  runJsonMode,
  lookupBinding,
  force,
  applyValue,
  ppValue,
}
import tools.doctest.{
  Example,
  ExResult(..),
  withPrinted,
  withoutPrinted,
  RunResult(..),
  Engine(..),
  engineName,
  DoctestBatch(..),
  doctestBatch,
  buildSynthDecls,
  withLineErrors,
  buildDetailsFrom,
  doctestFailSuffix,
  hasUseDecls,
  printDoctestDetails,
  runDetails,
  runPassed,
  runFailed,
  runErrors,
  exampleExpected,
  exampleInput,
  exampleLabel,
  exampleLine,
  synthBinderName,
  exResultJsonFields,
}
import tools.native_doctest.{runNativeDoctests}
import tools.native_test_decls.{runNativeTests, testsHeldByGroup}
import tools.test_groups.{closeGroupWalk, groupWalkEnv, openGroupWalk}
import tools.native_props.{propLines, runNativePlannedPropRequests}
import tools.native_probe.{
  NativeArmResults(..),
  NativePropLeaf,
  runMergedNativeArms,
}
import tools.probe_backend.{ProbeBackend(..), probeBackendOf, probeBackendReady}
import tools.prop_plan.{
  PlanModule(..),
  CustomPlan(..),
  GenPlan,
  PlanEnv,
  PlanError(..),
  PlanErrorReason(..),
  customPlansReachable,
  planErrorText,
}
import tools.prop_runner.{
  hasProps,
  preparePlannedPropRequests,
  streamPreparedPropRequests,
  PreparedPropRequest(..),
  PropHelper(..),
  PropResult(..),
  PropStatus(..),
  PropFailureKind(..),
  PropRequest(..),
  filterProps,
  filterPropsByName,
  propResultName,
  propResultPassed,
  propResultDetail,
  propResultEngine,
  propResultSeed,
  propResultCases,
  propResultFailureKind,
  propSeedValue,
}
import tools.prop_helpers.{PropHelpers(..), propHelpersForPlans}
import tools.eval_props.{
  EvalWorkerRequest(..),
  EvalWorkerRows(..),
  emitEvalPropPrepared,
  emitEvalPropRow,
  emitEvalTestRow,
  emitEvalPropRows,
  emitEvalPropEnd,
  decodeEvalPropRows,
  decodeEvalPropPrefix,
  propFailureKindJson,
  startEvalPropWorker,
  takeEvalPropBootstrap,
}
import tools.probe_transcript.{
  abortLine, testSeedRef, testPolicyRef, policyFlagArgs, seedAssignments,
  runUnderSeed
}
import tools.run_policy.{readPolicy}
import tools.test_pins.{
  TargetPins(..),
  PinKind(..),
  TestExpectedFailure(..),
  TestPin,
  buildPinIndex,
  targetPin,
  validatePinNames,
}
import tools.test_pins_io.{loadPinContext}
import tools.test_pins_report.{
  GradedProp,
  GradedTest,
  gradeProps,
  gradeTests,
  gradedPropPassed,
  gradedTestPassed,
  gradedPropRaw,
  gradedTestRaw,
  knownRedCountProps,
  knownRedCountTests,
  gradedPropStatus,
  gradedPropRawStatus,
  gradedPropIssue,
  gradedPropPinDetail,
  gradedTestStatus,
  gradedTestRawStatus,
  gradedTestIssue,
  gradedTestPinDetail,
}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omKeys, omLookup}
import tools.test_runner.{
  collectTests, runOneTestEnv, hasTests, uncapableExternsEnv
}
import driver.diagnostics.{
  frontEnd,
  resDiagText,
  FrontInput(..),
  FrontDriveIn(..),
  FrontOutput(..),
  FrontPolicy(..),
  FrontProgram(..),
  FrontNaming(..),
  ChainSteps(..),
  siblingPairsOf,
  chainKeyOf,
  graphIdOf,
  savedTreeKeys,
  GraphId(..),
  desugaredModPairs,
  mkDiag,
  Severity(..),
  DiagId(..),
  loadErrorDiag,
  ppDiagOrBare,
  ppDiagCliSrc,
  ppDiagCliLines,
  srcLinesArr,
  parseErrDiag,
  Diag(..),
  diagIsError,
  diagIdKind,
  diagOfResError,
  hintResErrors,
  hintResErrorPairs,
  stdlibExportsReader,
  guardedFrontWalk,
  cjAllToJsonWith,
  abortEnvelopeFields,
}
export import support.util.{rootsOrDefault}
import support.util.{
  envOr,
  listLen,
  testFileSuffix,
  joinNl,
  isNonEmptyL,
  filterList,
  endsWith,
  splitOnChar,
  contains,
  joinWith,
  splitNl,
  startsWith,
  reverseL,
  anyList,
}
import support.path.{dirOf, baseOf, joinPath, canonicalOrSelf, hostTextAt}
import support.stage_count.{forwardStageLines, stageExit, failWith}
import args.{
  ArgSpec, Args, spec, switch, value, internal, flag, flagValue, withStrictDash
}
import json.{Json(..), jObject, jArray, render}
import string.{replaceAll, trimAscii, split, words, indexOf}
import int as Int
import list.{take, drop, unique, indexed, zipWith, somes}
import test_process.{testJobs}
import support.timer.{perfEnabled, now, emitPhase}
import types.tc_diag_text.{tcDiagGoalKey}

-- `medaka test --filter <substring>`: does `needle` occur anywhere in
-- `haystack`? Same tiny definition as `prop_runner.mdk`'s copy, kept local to
-- each module rather than added to support/util.mdk.
substringMatch : String -> String -> Bool
substringMatch needle haystack = isSome (stringIndexOf needle haystack)

-- Returns True iff every doctest AND every prop passed.  A file that parses
-- clean with zero doctests/props is vacuously True (nothing ran, nothing
-- failed).  A read error — on either prelude source OR the target itself —
-- returns False (P0-212): a file that couldn't even be opened is a FAILURE,
-- not a vacuous pass, so callers that gate `exit 1` on this Bool (rather than
-- on the printed report, since the report is prose, not a signal) see it.
-- `options.engines` selects the engine(s) that run doctests, `test "…"`
-- declarations and properties — `[EngNative]` (the default),
-- `[EngInterp]` under `--engines eval`, or an explicit `--engines eval,native`
-- list. Each selected engine reports its own results.
-- `options.cases` is the prop sample count (`--cases`); `options.filter` keeps
-- the doctests, `test "…"` and `prop "…"` whose names contain it (`--filter`).
-- The prelude is read from the directory of `runtimeP`, so `coreP` must be the
-- `core.mdk` beside it; any other path is refused.
export
runTest : TestOptions ->
  Report ->
  String ->
  String ->
  String ->
  List String ->
  <IO> Bool
runTest options report runtimeP coreP target roots
  | not (besideRuntime runtimeP coreP) =
    ePutStrLn
      "error: `core.mdk` must be the one beside `runtime.mdk`, got `\{coreP}`"
    False
  | otherwise = match prepareTarget options.engines (dirOf runtimeP) target
    Err failure =>
      ePutStrLn (renderTestReportError failure)
      False
    Ok _ => runTestUnderProfile options report runtimeP target roots

-- What a target needs before anything is built, in the order it is checked:
-- the package graph of the target's load, judged as `medaka check` judges it
-- with the stdlib directory [stdlibDir]; every selected engine's tools; then
-- the target's project profile.  The first failure: a package fault as the
-- load failure `check` prints, a missing tool as the error line to print.  The
-- profile step selects the manifest's profile and reports nothing, since the
-- graph already judged the manifest.
prepareTarget : List Engine ->
  String ->
  String ->
  <IO> Result TestReportError Unit
prepareTarget engines stdlibDir target =
  match packageFaultsOf target (targetSearchRoots stdlibDir target)
    Some le => Err (loadFailure stdlibDir target le)
    None => match enginesReady engines
      Err m => Err (TestSetupError (engineNotReady target m))
      Ok _ =>
        bestEffort
          "the package graph judged the manifest above"
          (carryManifestProfile stdlibDir target)
        Ok ()

-- Every tool the selected engines need, checked before anything is built: the
-- first missing one, as the sentence that says how to supply it.
enginesReady : List Engine -> <IO> Result String Unit
enginesReady [] = Ok ()
enginesReady (engine :: rest) = match probeBackendOf engine
  Some backend => do
    _ <- probeBackendReady backend
    enginesReady rest
  None => enginesReady rest

engineNotReady : String -> String -> String
engineNotReady target reason = "error: medaka test \{target}: \{reason}"

-- Is [coreP] the `core.mdk` in the directory [runtimeP] is in?  The directories
-- are compared resolved, so `//`, `.` and a symlinked directory name the same
-- place however they are spelled.
besideRuntime : String -> String -> <IO> Bool
besideRuntime runtimeP coreP =
  baseOf coreP == "core.mdk"
    && canonicalOrSelf (dirOf coreP) == canonicalOrSelf (dirOf runtimeP)

-- `runTest` once the target's project profile is the selected one.
runTestUnderProfile : TestOptions ->
  Report ->
  String ->
  String ->
  List String ->
  <IO> Bool
runTestUnderProfile options report runtimeP path roots =
  match readPreludeSources (dirOf runtimeP)
    Err e =>
      ePutStrLn e
      False
    Ok inputs => match readSource path
      Err e =>
        ePutStrLn e
        False
      -- A parse error in the target's own source must print the same located
      -- `file:L:C:` diagnostic `medaka check` prints, not the unlocated panic that
      -- the memoized `targetDesugared`/`targetRaw` below would raise.  So gate on
      -- the non-panicking `parseTargetResult` first and render the `ParseError`
      -- through `parseErrDiag`/`ppDiagCliSrc`; returning False makes the caller
      -- exit nonzero.
      Ok source => match parseTargetResult source
        Err e =>
          ePutStrLn (ppDiagCliSrc source path (parseErrDiag path e))
          False
        Ok _ =>
          let target = TestTarget {
            path = path,
            source = source,
            decls = targetDesugared source,
            roots = roots,
          }
          let rule = gateRuleFor options.engines target
          exemptNotice rule target
          match loadTargetPins target
            Err err =>
              ePutStrLn err
              False
            Ok pins =>
              holdTestPrelude True inputs
              -- The prelude halves go through the content-keyed `desugaredPrelude`
              -- memo; only the user source is parsed and desugared fresh here.
              driveAll options report (testPrelude inputs) target rule pins

-- Hold the prelude's interface and elaborated trees for this process, so the
-- drives built by `testDriveInputs` skip core's pass.  [report] is the verb's
-- own process: it prints the trees' and the declarations' verdicts once, a stop
-- under MEDAKA_STRICT; a props worker, spawned by that process, prints nothing.
holdTestPrelude : Bool -> PreludeInputs -> <IO> Unit
holdTestPrelude report inputs =
  let _ = loadPreludeInterface inputs
  let first = not (treesLoaded ())
  let verdict = loadPreludeElab inputs
  if report && first then
    reportTestTrees verdict
    reportTestLine (staleLine DeclsFile (preludeDeclsVerdict inputs))

-- The line a stale file earns, once per process because the load is.
reportTestTrees : FileVerdict -> <IO> Unit
reportTestTrees verdict = reportTestLine (staleLine TreesFile verdict)

reportTestLine : Option String -> <IO> Unit
reportTestLine = reportStaleLine failWith None

-- A drive's inputs: keyed for the shipped trees when [coreDecls] are core's.
testDriveInputs : List SiblingPair -> List Decl -> DriveInputs
testDriveInputs sibling coreDecls =
  let held =
    withHeldPrelude coreDecls (driveInputsFor !selectedProfile False [])
  { held | diSibling = sibling }

-- The known-red ledger as it applies to [target].  Its rows' names are checked
-- against the target's declarations before any `--filter` applies, so a stale or
-- ambiguous pin cannot disappear behind one.
loadTargetPins : TestTarget -> <IO> Result String TargetPins
loadTargetPins target = do
  context <- loadPinContext target.path
  _ <- validatePinNames
    context.contextPins
    context.contextFile
    (propNamesOf target.decls)
    (testNamesOf target.decls)
  index <- buildPinIndex context.contextPins
  Ok TargetPins { file = context.contextFile, index = index }

-- ── typecheck gate (issues #260, #1229) ──────────────────────────────────────
-- `medaka test` must not GREEN-LIGHT a module whose DOCTESTS `medaka check`
-- REJECTS: the doctest driver ELABORATES the module (dict-passing) but never
-- surfaces the accumulated type errors, so a module with type errors — even ones
-- in functions no doctest exercises — passes `test` while `check` fails
-- (test-green / check-dies, the repo's #1 bug class inverted).  So type-check the
-- whole module FIRST — exactly the way `medaka
-- check` does — and fail the run (before running any example) if it doesn't check.
--
-- ⚠️ The EXEMPTION is `test "…"` / `prop "…"`-BEARING modules, NOT "everything
-- without a doctest" (issue #1229 narrowed it).  Those two phases DELIBERATELY
-- exercise eval on constructs the type checker rejects — the ported
-- eval-regression corpus (`test/ported/*.mdk`, run by `diff_compiler_ported.sh`)
-- has 0 doctests and 200+ `test "…"` assertions over `let rec` non-function RHSs,
-- `deriving (Num)`, ambiguous instances resolved by eval's arg-tag, etc.  Gating
-- those would break a suite whose entire point is eval-vs-check divergence.
--
-- ── issue #1229: the zero-doctest hole ──────────────────────────────────────
-- The exemption must not be keyed on doctests ALONE (`[] => None`): a module
-- with NO test-facing construct of any kind — no doctest, no `test "…"`, no
-- `prop "…"` — skips the gate too, prints `(no doctests found)` and exits 0
-- WITHOUT EVER BEING TYPE-CHECKED: `medaka test broken.mdk` reported success on
-- source `medaka check` rejects.  That shape has no eval-vs-check-divergence
-- rationale to preserve (there is nothing for eval to run), so it is gated now.
-- A module that type-checks and declares no tests still exits 0 with the same
-- `(no doctests found)` report — the run is no longer vacuous, it type-checked
-- the file.  It is NOT the "a gate that ran nothing must never report green"
-- case: a source file with no tests is a legitimate steady state, not a phantom
-- skip, and it is the OVERWHELMING majority of the tree — so a nonzero exit here
-- would make `medaka test <dir>` permanently red on any real project.  Derive
-- the majority rather than trusting a number in a comment:
--   for f in $(git ls-files '*.mdk'); do grep -qE '^[[:space:]]*(-- )?> ' "$f" && continue
--     grep -qE '^[[:space:]]*(prop|test) "' "$f" || echo "$f"; done | wc -l
-- (2807 of 2886 tracked `.mdk` files, measured 2026-08-09.)
-- ⚠️ That `(-- )?` is NOT optional polish.  `isInputLine` (tools/doctest.mdk) tests
-- `startsWith "-- > "` AFTER `expandBlock`/`expandLines` have trimmed each inner line
-- of a `{- … -}` lexeme and RE-PREFIXED it with `"-- "`, so a bare `> expr` inside a
-- block comment is a doctest too — and that is the DOMINANT form in stdlib.  A
-- line-comment-only `grep -- '-- >'` scores stdlib/list.mdk at 0 doctests when it has
-- 123, and mis-reports the exempt set as 36 files (including core/list) when it is 18.
-- `isInputLine` + `expandBlock` are the authority; the grep above is an approximation
-- of them, not a second definition.
--
-- ⚠️ PRECEDENCE: doctest presence WINS over the `test`/`prop` exemption — the first
-- guard below is checked first, so a module carrying BOTH is type-checked.  That is
-- deliberate (#260's fix must not be weakened by adding one `test "…"` decl) and it
-- is load-bearing for 24 tracked files that carry both, stdlib/{core,list,map,json,
-- array,…} among them — i.e. most of the stdlib would silently stop being gated if
-- the guards were reordered.  Derive that set the same block-aware way:
--   for f in $(git ls-files '*.mdk'); do grep -qE '^[[:space:]]*(-- )?> ' "$f" || continue
--     grep -qE '^[[:space:]]*(prop|test) "' "$f" && echo "$f"; done
--
-- ── issue #1680: the exemption must not be SILENT ────────────────────────────
-- The exemption above is settled and stays.  What was wrong is that it was
-- INVISIBLE: `medaka test` on
--     f : Int -> Int
--     test "t" = f "x" == 3
-- skipped the type checker without saying so and then died with a bare
-- `runtime error [E-PANIC]: unknown op '+'` — a type error rendered as an
-- interpreter crash, with nothing in the output connecting the two.  So the
-- exempted arm now ANNOUNCES itself on stderr (`typecheckSkipNotice`) before the
-- run proceeds: which module was not type-checked, which disjunct of the
-- predicate exempted it, and the `medaka check` command that WILL type-check it.
-- This is deliberately a note, not a failure — exit codes are unchanged, because
-- test/ported/*.mdk must keep exiting 0.
-- ⚠️ It goes to STDERR, not stdout: the doctest/prop/test reports on stdout are
-- parsed for counts by `test/diff_compiler_ported.sh`, and a line injected into
-- that stream would be graded as report text.  (The in-language floor gates read
-- `--json`'s `summary.passed`, not this stream.)  The ported gate classifies stderr by
-- `^runtime error \[E-PANIC\]`, which this note cannot match.
-- The exemption PREDICATE alone, with no side effect — shared by the printing
-- CLI arm (`runTest`, which pairs it with `exemptNotice`) and the silent,
-- data-returning arm (`runTestGradedReport`).
-- Doctest presence still wins over the `test`/`prop` exemption (same precedence
-- as before the factor-out).
--
-- The exemption suppresses the typechecker's VERDICT, not the typecheck: the
-- phases evaluate trees that come out of an elaboration, so an exempt module
-- is still elaborated and its type diagnostics are simply not rendered.  It is
-- not exempt from the load or from resolve: a load fault (`loadFailure`) or a name
-- error refuses the module (exit 1) before any engine runs it
-- (`exemptResolveGate`).
--
-- #1445/#2513: the exemption is narrowed by PATH, not just by decl shape —
-- `isNewVehiclePath` below excludes the `[P-TEST-SIBLING]` `*_test.mdk`
-- convention (AGENTS.md) so a test sibling that lives in the tree — under
-- `compiler/`/`stdlib/`, or in a real project's own `test/` directory — is
-- always type-checked, never silently swallowed the way `test/ported/*.mdk`
-- deliberately still is.
typecheckExempt : TestTarget -> <IO> Bool
typecheckExempt target
  | isNonEmptyL (targetExamples target.source) = False
  | isNewVehiclePath target.path = False
  | otherwise = hasProps target.decls || hasTests target.decls

-- How a file is judged before anything runs.
data GateRule =
  -- as `medaka check` judges it
  | JudgeTypes
  -- the same, of an exempt file a compiled engine has to build
  | JudgeTypesForBuild
  -- an exempt file under the interpreter alone: resolve is its only gate
  | JudgeNames
  deriving (Eq)

gateRuleFor : List Engine -> TestTarget -> <IO> GateRule
gateRuleFor engines target
  | not (typecheckExempt target) = JudgeTypes
  | typecheckFirst engines = JudgeTypesForBuild
  | otherwise = JudgeNames

-- The `[P-TEST-SIBLING]` convention (AGENTS.md): a `*_test.mdk` sibling is the
-- in-tree test vehicle (S-2), and must not inherit the `test`/`prop` exemption
-- meant for the eval-vs-check divergence corpus (`test/ported/*.mdk`) — that
-- corpus predates the convention and keeps the exemption unchanged, which it
-- does for free: not one of its files carries the `_test.mdk` suffix
-- (`git ls-files 'test/ported/*_test.mdk'` is empty).
--
-- The rule is the suffix AND one of two path shapes: a `compiler`/`stdlib`
-- SEGMENT, or a real project's own `test/` directory.  The suffix alone is too
-- wide — it also claims a scratch or synthetic `*_test.mdk` that belongs to no
-- project at all, and a directory that merely CONTAINS the text `compiler` or
-- `stdlib` in its name.
--
-- The segment half is a `/`-delimited SEGMENT match over the CANONICALIZED
-- target, not a substring test over the string the CLI was handed.  Both halves
-- are load-bearing, and a bare `substringMatch "compiler/"` got each one wrong
-- in the opposite direction:
--   • canonicalization, because the classification must not depend on the
--     invocation FORM.  `medaka test compiler/types/x_test.mdk` and, from
--     inside that directory, `medaka test x_test.mdk` name the same module; the
--     second carries no `compiler/` substring, so the substring form silently
--     re-exempted the file the convention exists to guard.
--   • segment matching, because `compiler`/`stdlib` must be real path
--     components.  A tree under `…/mycompiler/…` or `…/newstdlib/…` contains
--     the substring without containing the directory.
-- `canonicalOrSelf` returns its input unchanged on an unresolvable path, so an
-- already-relative, already-`compiler/`-rooted target still classifies the same.
--
-- The project half (`underProjectTestDir`) covers the vehicles that live
-- outside `compiler/`/`stdlib/` — `pds/test/*_test.mdk`,
-- `sqlite/test/*_test.mdk` and any future project's — which are ordinary
-- type-checkable code, not eval-vs-check divergence corpora: gating all 26
-- tracked `*_test.mdk` files outside `compiler/`/`stdlib/` surfaced four type
-- errors, every one of them ordinary (a missing `deriving`, an unimported type
-- name, an under-general signature, an unannotated ambiguous literal).  It asks
-- the filesystem instead of consulting a roster, so a project added later is in
-- scope with no edit here ([W-PROJECT-BY-MANIFEST]) — the same live derivation
-- `test/preflight.sh` and `test/diff_compiler_project_enrolment.sh` use.
--
-- The third half (`underMedakaRepoTestDir`) is this repository's OWN `test/`
-- directory, which the project half cannot reach: the medaka repo root carries
-- no `medaka.toml` of its own (`compiler/` and each sibling project has one,
-- the root does not), so `findProjectRoot` walks past it to the filesystem root
-- and answers `None`.  The repo's `test/*_test.mdk` gate-tests are ordinary
-- type-checkable code by the same argument as any project's, and were the last
-- `*_test.mdk` files still inheriting the exemption (#2679).  It too asks the
-- filesystem — the `test/` directory whose SIBLING is the compiler project —
-- rather than naming a root.
isNewVehiclePath : String -> <IO> Bool
isNewVehiclePath target =
  if endsWith testFileSuffix target then
    let canon = canonicalOrSelf target
    hasVehicleSegment canon
      || underProjectTestDir canon
      || underMedakaRepoTestDir canon
  else
    False

-- Is `compiler` or `stdlib` a whole `/`-delimited component of `path`?
hasVehicleSegment : String -> Bool
hasVehicleSegment path =
  isNonEmptyL
    (filterList
      (seg => seg == "compiler" || seg == "stdlib")
      (splitOnChar '/' path))

-- Does `target` sit directly in the `test/` directory of a REAL project — a
-- directory named exactly `test` with a `medaka.toml` at or above it?  The
-- manifest is what makes it a project ([W-PROJECT-BY-MANIFEST]); WHICH project
-- is irrelevant, so nothing here enumerates them.  A scratch tree with no
-- manifest anywhere above it answers `None` and keeps the exemption.
--
-- Takes the CANONICAL path, like its two siblings above.  `baseOf (dirOf p)`
-- is a spelling test, so on a raw argument `test/./x_test.mdk` answers `.`
-- rather than `test` and the exemption survives a path a user can type by
-- accident -- the same file, addressed two ways, typechecked one way and not
-- the other.
underProjectTestDir : String -> <IO> Bool
underProjectTestDir target =
  let d = dirOf target
  if baseOf d == "test" then isSome (findProjectRoot d) else False

-- Does `target` sit directly in the medaka repository's own `test/` directory?
-- That directory has no manifest at or above it, so `underProjectTestDir`
-- cannot see it; what identifies it instead is its SIBLING — a `test/` whose
-- parent also holds the compiler project's `medaka.toml` is this tree's `test/`
-- and no other.  Derived, not a roster, and worktree-local: it answers about
-- the checkout the target lives in, not about the one the running binary was
-- built from.
--
-- The direct-child rule matters: `test/ported/*.mdk` sits a directory deeper
-- (its `dirOf` is `…/test/ported`), so the eval-vs-check divergence corpus is
-- untouched and keeps its exemption.
underMedakaRepoTestDir : String -> <IO> Bool
underMedakaRepoTestDir target =
  let d = dirOf target
  baseOf d == "test" && fileExists (joinPath (dirOf d) "compiler/medaka.toml")

-- The exemption's announcement, on the printing arm only.  The silent twin
-- (`runTestGradedReport`, for MCP and `--json`) has no stderr channel of its own
-- and makes the same decision without it.
exemptNotice : GateRule -> TestTarget -> <IO> Unit
exemptNotice JudgeNames target = ePutStrLn (typecheckSkipNotice target)
exemptNotice _ _ = ()

-- Does the run typecheck an exempt file whole before any engine runs it?  A
-- compiled engine cannot run an ill-typed file: its build enforces the
-- typechecker's verdict, and under `--filter` it builds only the selected
-- tests, so an unselected ill-typed one would never meet a typechecker.  Both
-- arms therefore gate the file as `medaka check` does (`gateRefusal`): each error
-- is reported once, at its place in the source, where the build would report
-- it at a position in the generated probe and fail every test of the file with
-- it.  The skip note is not printed for such a run.  The interpreter arm stays
-- exempt: it runs the file untyped.  A mixed run takes the compiled engine's
-- rule.
typecheckFirst : List Engine -> Bool
typecheckFirst engines = isSome (compiledBuildName engines)

-- Setup failures have no structured location; diagnostic failures retain per-file source.
-- lint-disable-next-line rule-clone-type
public export data TestReportError =
  | TestSetupError String
  | TestDiagnosticError (List (String, String, List Diag))

renderTestReportError : TestReportError -> String
renderTestReportError (TestSetupError text) = text
renderTestReportError (TestDiagnosticError triples) =
  joinNl (flatMap renderFileErrors triples)

-- The trust judgement of a test target: `check`'s, and the held one when the
-- run is held to a policy.
targetTrust : String -> String -> <IO> EntryTrust
targetTrust target stdlibDir = match !testPolicyRef
  Some _ => heldEntryTrust target stdlibDir
  None => entryTrust target stdlibDir

-- `targetTrust` for a loaded graph.
graphTrust : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (List String, TrustClasses)
graphTrust target roots stdlibDir mods = match !testPolicyRef
  Some _ => heldTrust target roots stdlibDir mods
  None => projectTrust target roots stdlibDir mods

-- Type-check the module the way `medaka check` does.  A prelude-only (no
-- non-core imports) module goes through `frontEnd`, the single-file front end
-- `medaka check` uses, whose one drive is the prop/`test "…"` pair's
-- elaboration: the gate's verdict and the trees the phases read come off the
-- same drive.  It handles the target==prelude case (`medaka test
-- stdlib/core.mdk`, the neq-hang canary) via the shared shadow-scoping.  Both
-- arms lift the internal-extern guard only for a target `targetTrust` trusts:
-- a file under the stdlib or, in a run held to no policy, in a project that
-- grants `allow-internal`, as `medaka check` judges it.
-- Import-bearing modules are gated by `gatedDrive` below instead, off the
-- ONE elaboration the phases already need.
-- The trees are `None` for a module judged on its names alone, which nothing
-- has elaborated; an unbound name carries `check`'s import remedy.
singleFileGate : TestPrelude ->
  TestTarget ->
  GateRule ->
  <IO> Result TestReportError (Option ProgramTrees)
singleFileGate prelude target JudgeNames =
  let stdlibDir = prelude.inputs.pnStdlibDir
  let trust = targetTrust target.path stdlibDir
  let guard = internalGuardFor trust.etTrusted trust.etClass
  match (resolveProgramG2
    guard
    prelude.runtimeDecls
    prelude.coreDecls
    (targetDesugared target.source))
    [] => Ok None
    errs =>
      Err
        (TestDiagnosticError [
          (
            target.path,
            target.source,
            map
              diagOfResError
              (hintResErrors (stdlibExportsReader stdlibDir) errs),
          ),
        ])
singleFileGate prelude target _ =
  let stdlibDir = prelude.inputs.pnStdlibDir
  let rootId = singleRootId target.roots target.path
  let trust = targetTrust target.path stdlibDir
  let front = perfRow "test-gate" "single" (_ =>
    frontEnd
      (stdlibExportsReader stdlibDir)
      (d =>
        singlePairDrive
          prelude
          { target | decls = frontUserDecls d target.decls }
          d.fdResolved)
      FrontInput {
        fiInputs = testDriveInputs [] prelude.coreDecls,
        fiAllowInternal = trust.etTrusted,
        fiTrusted = [],
        fiClasses = ownClasses trust.etClass,
        fiRuntimeSrc = prelude.inputs.pnRuntimeSrc,
        fiCoreSrc = prelude.inputs.pnCoreSrc,
        fiPolicy = NeverDriveRejected,
        fiProgram =
          FrontNamedFile
            FrontNaming { fnDriveName = rootId, fnStampedUnder = "" }
            ("", "", targetRaw target.source),
      })
  let diags = flatMap snd front.foDiags
  if isNonEmptyL (filter diagIsError diags) then
    Err (TestDiagnosticError [(target.path, target.source, diags)])
  else
    Ok front.foDriven

-- The prelude a single-file elaboration runs against: none when the file under
-- test is the prelude.
livePreludeOf : List Decl -> List Decl -> List Decl
livePreludeOf coreDecls userDecls =
  if programIsCore userDecls then [] else coreDecls

-- [decls] as the single file [rootId], resolved against [runtimeDecls] and
-- [livePrelude] with no module guarded.
resolveSingle : List Decl -> List Decl -> String -> List Decl -> ResolvedProgram
resolveSingle runtimeDecls livePrelude rootId decls =
  resolveFile (openWalk runtimeDecls livePrelude) rootId decls

-- The prelude a single-file elaboration runs against and the module id it is
-- elaborated under, which is also pointed at `target`.
singleRootScope : List Decl -> TestTarget -> <IO> (List Decl, String)
singleRootScope coreDecls target =
  let rootId = singleRootId target.roots target.path
  modulePathMap := [(rootId, target.path)]
  (livePreludeOf coreDecls target.decls, rootId)

-- The tree the front end desugared from the located parse of the target: the
-- drive must read it, because a caller's own `userDecls` may come from an
-- unlocated parse, and a diagnostic raised against that tree has no range.
frontUserDecls : FrontDriveIn -> List Decl -> List Decl
frontUserDecls d fallback = match resolvedModules d.fdResolved
  (_, decls) :: _ => decls
  [] => fallback

-- `prepareSingle`'s elaboration as the gate's one drive: it poses the
-- value-main obligation the check drive poses, and keeps the pair the phases
-- go on to read.  It does not apply the target profile's capability check, so a
-- profile-gated `main` that `check` refuses can still pass this gate.
singlePairDrive : TestPrelude ->
  TestTarget ->
  ResolvedProgram ->
  <IO> (ProgramTrees, TcReport, DriveOutputs)
singlePairDrive prelude target resolved =
  let (livePrelude, rootId) = singleRootScope prelude.coreDecls target
  let rawM = [(rootId, target.decls)]
  -- [resolved] reads the whole prelude; the prelude under test resolves against
  -- none, so that one program is resolved again.
  let driven =
    if programIsCore target.decls then
      resolveSingle prelude.runtimeDecls livePrelude rootId target.decls
    else
      resolved
  let ((core, modules), facts, _, report, outputs) =
    elaborateModulesMangledReport
      (valueMainCandidate prelude.coreDecls rawM)
      driven
  let written = WrittenProgram {
    runtime = prelude.runtimeDecls,
    core = livePrelude,
    modules = rawM,
  }
  (ProgramTrees { written, core, modules, facts }, report, outputs)

-- The doctest phase elaborates its own tree under its own module path, after
-- the gate's pair was elaborated and before that pair is evaluated, so the
-- pair's module path is put back after it.
singleDoctestPhase : (Unit -> <IO> a) -> <IO> a
singleDoctestPhase phase =
  let paths = !modulePathMap
  let result = phase ()
  modulePathMap := paths
  result

-- The gate is the verbs' shared front end (`frontEnd`) over the graph as
-- loaded, with [drive] as its typecheck, so resolve runs before any drive.  A
-- graph resolve rejects is judged as `check --json` judges it: its resolve
-- errors, then a check drive of the modules the rejection does not block
-- (`DriveUnblocked`).  [drive] never sees such a graph, because its resolve
-- errors already are the verdict and a drive would add nothing to them.  An
-- admitted graph is driven by [drive], and its per-module diagnostics are
-- bucketed by the fold `check` uses.  The elaboration is `None` exactly when
-- resolve rejected the graph, and the gate is then an error.  An unbound name
-- a module under [stdlibDir] exports carries `check`'s import remedy.  The verdict is
-- read off [written], the graph as `prepareMulti` resolved it once, with
-- the internal-extern guard lifted for the modules [trusted] names.
gatedDrive : MultiRequest ->
  ResolveWalk ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  (ResolvedProgram -> <IO> (ElabResult, TcReport, DriveOutputs)) ->
  <IO> Result TestReportError (Option ElabResult)
gatedDrive request walk sources mods written drive =
  let TestTarget { path, roots, ... } = request.target
  let inputs = request.prelude.inputs
  let front =
    frontEnd
      (stdlibExportsReader inputs.pnStdlibDir)
      (d => drive d.fdResolved)
      FrontInput {
        fiInputs = { driveInputsFor !selectedProfile False [] |
          diSibling = walk.rwSibling,
        },
        fiAllowInternal = False,
        fiTrusted = walk.rwTrusted,
        fiClasses = walk.rwClasses,
        fiRuntimeSrc = inputs.pnRuntimeSrc,
        fiCoreSrc = inputs.pnCoreSrc,
        fiPolicy = DriveUnblockedOf (chainKeyOf path roots) NoSteps written,
        fiProgram = FrontGraph mods (desugaredModPairs mods),
      }
  unlessRefused front.foDriven (diagnosticGate sources front.foDiags)

-- A load failure as the diagnostic `analyzeProject` attributes to it: a parse
-- failure to the module that owns it, anything else (unknown module, cycle,
-- unreadable file, package fault) to the entry.  It refuses an exempt target
-- too: the exemption suppresses the typechecker's verdict, and a load that
-- failed gives the native probe's scratch project nothing true to report.
loadFailure : String -> String -> LoadError -> <IO> TestReportError
loadFailure stdlibDir target le =
  let tsrc = resultOr "" (readSource target)
  let (file, src, d) = loadErrorDiag (Some stdlibDir) tsrc target le
  TestDiagnosticError [(file, src, [d])]

diagnosticGate : OrdMap String ->
  List (String, List Diag) ->
  Option TestReportError
diagnosticGate sources results =
  let triples =
    map
      ((path, ds) => (
        path,
        option "" identity (omLookup path sources),
        ds,
      ))
      results
  if isNonEmptyL (filter diagIsError (flatMap ((_, _, ds) => ds) triples)) then
    Some (TestDiagnosticError triples)
  else
    None

renderFileErrors : (String, String, List Diag) -> List String
renderFileErrors (path, src, diags) =
  -- #2044: split the source ONCE, not once per diagnostic.
  map
    (ppDiagOrBare (ppDiagCliLines (srcLinesArr src) path))
    (filter diagIsError diags)

typecheckGateFail : String -> String -> String
typecheckGateFail target errText = "\{typecheckGateHead target}\n\{errText}"

-- The first line of `typecheckGateFail`, which a directory run reads off a
-- child's stderr to tell a file that failed its typecheck from a dead runner.
typecheckGateHead : String -> String
typecheckGateHead target =
  "type error in \{target}; `medaka test` requires it to `medaka check` first:"

-- The refusal of a file whose names do not resolve: a scope fault is not
-- called a type error.
nameGateFail : String -> String -> String
nameGateFail target errText = "\{nameGateHead target}\n\{errText}"

-- The first line of `nameGateFail`; a directory run reads it as it reads
-- `typecheckGateHead`.
nameGateHead : String -> String
nameGateHead target =
  "name error in \{target}; `medaka test` requires its names to resolve, as `medaka check` reports:"

-- What a gate's refusal prints: [err]'s diagnostics under the line that says
-- which kind of fault refused the file.  A file judged for a build keeps the
-- name line for a refusal that is resolve's alone, so its scope fault reads the
-- same under every engine.
gateRefusal : GateRule -> TestTarget -> TestReportError -> String
gateRefusal rule target err =
  let text = renderTestReportError err
  let namesOnly = match rule
    JudgeTypes => False
    JudgeTypesForBuild => namesAlone err
    JudgeNames => True
  if namesOnly then
    nameGateFail target.path text
  else
    typecheckGateFail target.path text

-- Is every error of [err] one of resolve's?
namesAlone : TestReportError -> Bool
namesAlone (TestSetupError _) = False
namesAlone (TestDiagnosticError triples) =
  match filter diagIsError (flatMap ((_, _, ds) => ds) triples)
    [] => False
    errors => all isNameDiag errors

isNameDiag : Diag -> Bool
isNameDiag (Diag _ ident _ _ _ _) = diagIdKind ident == "resolve"

-- The exempt gate over a loaded graph: the errors of [written], the graph as
-- `prepareMulti` resolved it with the gated arm's guard and sibling view,
-- each against its own file.  The typechecker's verdict and `R-CANNOT-DERIVE`
-- stay exempt, so this reads resolve alone; nothing is elaborated, so a graph
-- resolve rejected never reaches an elaboration, and an exempt module's one
-- elaboration drives [written] as it is.
-- An unbound name carries `check`'s import remedy (`hintResErrorPairs`).
exemptResolveGate : String ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <IO> Option TestReportError
exemptResolveGate stdlibDir sources mods written =
  diagnosticGate
    sources
    (map
      ((file, errs) => (file, map diagOfResError errs))
      (hintResErrorPairs
        (stdlibExportsReader stdlibDir)
        (resolvedErrorsByFile (map modIdToPath mods) written)))

-- The doctest examples of a loaded graph, each resolved in its module's own
-- scope: the synth bindings, under names no module can declare
-- (`buildSynthResults`), are appended to the entry of [written], the graph as
-- resolved under [walk], and the entry alone is resolved again
-- (`injectedResolved`).  A graph with no example to run is not resolved again.
-- The program is the injected drive's (`forceInjected`) when it is handed on.
examplesResolved : ResolveWalk ->
  ResolvedProgram ->
  String ->
  DoctestBatch ->
  <IO> (DoctestBatch, Option ResolvedProgram)
examplesResolved walk written stdlibDir batch =
  examplesJudged stdlibDir batch (injectedResolved walk written)

-- [written], resolved under [walk], with [synthDecls] appended to its entry,
-- its last module, and the entry alone resolved again (`resolveLastAgain`):
-- every module before it resolves as in [written].  With no binding to append
-- the program is [written] itself.
injectedResolved : ResolveWalk ->
  ResolvedProgram ->
  List Decl ->
  ResolvedProgram
injectedResolved _ written [] = written
injectedResolved walk written synthDecls =
  match reverseL (resolvedModules written)
    (_, entryDecls) :: _ =>
      resolveLastAgain walk written (entryDecls ++ synthDecls)
    [] => written

-- The single-file arm's `examplesResolved`: the target with its synth bindings,
-- resolved under the module id `runChosen` elaborates it as.  The prelude under
-- test resolves against its own declarations alone, as `runChosen` elaborates
-- it.  An example runs the module's code, so its internal externs are judged by
-- the module's trust, as the module's body is, though `medaka check` reads no
-- example.
singleExamplesResolved : TestPrelude ->
  TestTarget ->
  List Example ->
  <IO> (DoctestBatch, Option ResolvedProgram)
singleExamplesResolved prelude target examples =
  let stdlibDir = prelude.inputs.pnStdlibDir
  let livePrelude = livePreludeOf prelude.coreDecls target.decls
  let batch = doctestBatch target.decls examples
  let trust = targetTrust target.path stdlibDir
  let walk = { openWalk prelude.runtimeDecls livePrelude |
    rwAllowInternal = trust.etTrusted,
    rwClasses = ownClasses trust.etClass,
  }
  examplesJudged stdlibDir batch (synthDecls =>
    resolveFile
      walk
      (singleRootId target.roots target.path)
      (target.decls ++ synthDecls))

-- [batch] with resolve's verdict on the examples folded in, beside the program
-- [resolve] made when the examples' drive runs that same tree.
-- [resolve] judges the program the synth bindings are appended to, by the
-- errors of its entry, the module they are appended to.  An example resolve
-- rejects carries resolve's message, with `check`'s import remedy, from here
-- on, so no engine runs it; its binding is then not in the tree the drive runs,
-- so the program is not handed on.  With no binding to judge, resolve is not
-- run.
examplesJudged : String ->
  DoctestBatch ->
  (List Decl -> <IO> ResolvedProgram) ->
  <IO> (DoctestBatch, Option ResolvedProgram)
examplesJudged stdlibDir batch resolve = match buildSynthDecls batch.bindings
  [] => (batch, None)
  synthDecls =>
    let resolved = resolve synthDecls
    let errors =
      hintResErrors (stdlibExportsReader stdlibDir) (entryResErrors resolved)
    let judged =
      withLineErrors
        (resErrorLines batch.examples errors)
        batch.examples
        batch.bindings
    let whole = map isOk judged == map isOk batch.bindings
    ({ batch | bindings = judged }, if whole then Some resolved else None)

-- The errors of [resolved]'s entry, its last module.
entryResErrors : ResolvedProgram -> List ResError
entryResErrors resolved = match reverseL (resolvedErrorsByModule resolved)
  (_, errs) :: _ => errs
  [] => []

-- Resolve's first message on each line, the line an example's binding is
-- parsed on.  An error with no location rejects every example that has no
-- message of its own, so none of them runs unresolved.
resErrorLines : List Example -> List ResError -> OrdMap String
resErrorLines examples errs =
  let located =
    flatMap
      (e => match resErrorLoc e
        Some (Loc _ line _ _ _) => [(line, resErrorText e)]
        None => [])
      errs
  let unlocated =
    flatMap
      (e => match resErrorLoc e
        Some _ => []
        None => map (ex => (exampleLine ex, resErrorText e)) examples)
      errs
  firstMessagePerLine (located ++ unlocated)

resErrorText : ResError -> String
resErrorText e = "name error: \{resDiagText e}"

-- The announcement for the `test "…"`/`prop "…"` exemption (issue #1680).  Names
-- the module, the disjunct of `hasProps || hasTests` that exempted it, and the
-- command that DOES type-check it.  The note is printed before the resolve gate
-- runs, so it says a name error is refused as one.  Only an interpreter-only
-- run is exempt (`typecheckFirst`), and that run evaluates the file untyped, so
-- an ensuing panic may be an uncaught type error.
typecheckSkipNotice : TestTarget -> String
typecheckSkipNotice target =
  "note: typechecking was skipped for \{target.path}: it declares \{skipReasonDecls target.decls} and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check \{target.path}`"

-- Keep native and wasm first in mixed-engine notices.
compiledBuildName : List Engine -> Option Engine
compiledBuildName engines
  | anyList (e => probeBackendOf e == Some NativeProbe) engines = Some EngNative
  | anyList (e => probeBackendOf e == Some WasmProbe) engines = Some EngWasm
  | anyList (e => probeBackendOf e == Some VmProbe) engines = Some EngVm
  | otherwise = None

-- Which disjunct of the exemption predicate fired.  Both are reported when both
-- hold: the two are independent reasons and a reader debugging one should not be
-- told only about the other.
skipReasonDecls : List Decl -> String
skipReasonDecls userDecls
  | hasTests userDecls && hasProps userDecls =
    "`test \"…\"` and `prop \"…\"` decls"
  | hasTests userDecls = "`test \"…\"` decls"
  | otherwise = "`prop \"…\"` decls"

-- #2340: `--filter <sub>` matching NOTHING across all three phases (doctests,
-- props, `test "…"`) would otherwise report `0/0 passed` and exit 0 — a filter typo
-- would look identical to a genuinely clean run. A module that declares zero
-- doctests/props/tests to begin with (no `--filter` involved, or `--filter`
-- given but every phase was already empty) stays the existing vacuous pass
-- (P0-212, `test_cmd.mdk`'s zero-doctest note above) — this only fires when a
-- filter was GIVEN and matched nothing anywhere.
export
filterMatchedNothing : Option String -> TestTarget -> Bool
filterMatchedNothing None _ = False
filterMatchedNothing (Some sub) target =
  not
    (isNonEmptyL
        (filterExamplesByName (Some sub) (targetExamples target.source))
      || isNonEmptyL (filterPropsByName (Some sub) (filterProps target.decls))
      || isNonEmptyL
        (filterTestsByName (Some sub) (nativeRawTests target.source)))

-- ── one load, one elaboration per invocation ────────────────────────────────
-- An import-bearing target loads its graph once, with the LOCATED loader, and
-- the three phases share one elaboration of it.  The located loader is not
-- optional: a diagnostic raised while a phase EVALUATES — a doctest panic, an
-- ambiguous dispatch — carries the span of the tree it was evaluating, so the
-- placeholder-loc `loadProgram` renders those as `:0:0:`.  Where the gate's
-- verdict comes from is `prepareMulti`'s own question, answered below.
--
-- The examples' synth bindings are ordinary top-level `DFunDef`s and the prop
-- and `test "…"` phases select their bodies by decl SHAPE out of the elaborated
-- root module, so sharing the injected trees with them is inert; the injection
-- is empty for a module with no doctests.

-- A program as written: desugared, not yet elaborated.
data WrittenProgram = WrittenProgram {
  runtime : List Decl,
  core : List Decl,
  modules : List (String, List Decl),
}

-- A program as written beside its elaboration: the constructor-mangled trees
-- every phase evaluates, and the facts of the elaboration that produced them.
data ProgramTrees = ProgramTrees {
  written : WrittenProgram,
  core : List Decl,
  modules : List (String, List Decl),
  facts : ProgramFacts,
}

-- What came of elaborating the bridges custom `Arbitrary` parameters need, a
-- second graph elaboration beside the program's own: the graph with the accepted
-- [helpers] in its last module, the message for each route word whose bridge
-- the typechecker rejected, and a [fault] when a bridge changed a diagnostic
-- outside its own source, which leaves no helper in use.
data HelperValidation = HelperValidation {
  trees : ProgramTrees,
  helpers : List PropHelper,
  rejected : OrdMap String,
  fault : Option String,
}

-- What the DOCTEST phase's interpreter arm evaluates.  The two shapes are not
-- interchangeable: the single-file arm elaborates the one `__main__` unit
-- beside the whole of core, and a core file under test (`programIsCore`) runs
-- with core folded into that unit, so cross-unit constructor mangling sees a
-- different program than the pair form's shape does.
--
-- `DtSingle` carries the INPUTS, not a tree: the single-file elaboration must
-- not happen for a module that declares no doctests, and `runChosen` is the
-- first point that knows there are examples to run.  The program is the
-- examples' resolve of the tree it elaborates, when `singleExamplesResolved`
-- handed it on.
data DoctestTrees =
  | DtPair (Result String ProgramTrees)
  | DtSingle TestPrelude TestTarget (Option ResolvedProgram)

-- The gate judges the graph as written. Only a phase that runs can force
-- its prepared trees. Interpreter doctests elaborate their injected entry then;
-- every other phase receives the pair already computed by the gate.
type Prepared = Unit -> <IO> Result String ProgramTrees

-- The prelude a run is checked and evaluated against: its sources, and both
-- halves desugared.  Desugaring draws binder ids at first demand, so a verb
-- builds this once, where it first needs either half (`testPrelude`).
data TestPrelude = TestPrelude {
  inputs : PreludeInputs,
  runtimeDecls : List Decl,
  coreDecls : List Decl,
}

testPrelude : PreludeInputs -> TestPrelude
testPrelude inputs =
  let runtimeDecls = desugaredPrelude inputs.pnRuntimeSrc
  let coreDecls = desugaredPrelude inputs.pnCoreSrc
  TestPrelude { inputs, runtimeDecls, coreDecls }

-- Which elaborated trees the phases of a run read: none, the graph as written,
-- or the graph with the examples' synth bindings in its entry.
data TreeUse = TreesUnread | TreesAsWritten | TreesWithExamples deriving (Eq)

-- The interpreter's doctests read the injected tree; compiled ones build their
-- own probe.  [examples] is every example of the file, whatever `--filter`
-- keeps, so a filter does not move the interpreter's gate.
treeUseOf : List Engine -> TestTarget -> List Example -> TreeUse
treeUseOf engines target examples
  | treesUnread engines target.decls = TreesUnread
  | hasInterpEngine engines && isNonEmptyL examples = TreesWithExamples
  | otherwise = TreesAsWritten

-- Where the trees of an imported stdlib module come from: the files the
-- toolchain ships, or an elaboration of its source.
data StdlibTrees = FromShippedFiles | FromSource

-- One import-bearing target as `prepareMulti` is asked to prepare it.
data MultiRequest = MultiRequest {
  prelude : TestPrelude,
  target : TestTarget,
  rule : GateRule,
  treeUse : TreeUse,
  batch : DoctestBatch,
  stdlibTrees : StdlibTrees,
  -- a group probe already compiled the target (`heldByGroup`)
  held : Bool,
}

-- The prelude files an import's trees are read beside, when they are.
shippedTrees : MultiRequest -> Option PreludeInputs
shippedTrees request = match request.stdlibTrees
  FromShippedFiles => Some request.prelude.inputs
  FromSource => None

-- Whether the walk this process is a child of already compiled [target] with
-- every one of its tests, in a group probe (`tools/probe_group.mdk`); a target
-- with nothing to run is held the same way, with no test.  That
-- build is the emitter's strict one over this exact source, so the
-- typechecker's verdict on the file is in and the gate need not elaborate it
-- again.  A project profile judges more than the probe's build does, so a
-- target under one is always elaborated.
heldByGroup : TestOptions -> TestTarget -> <IO> Bool
heldByGroup options target = match (options.engines, options.filter)
  ([engine], None) => match probeBackendOf engine
    Some backend =>
      isNone !selectedProfile
        && testsHeldByGroup
          backend
          target.path
          target.source
          (nativeRawTests target.source)
    None => False
  _ => False

-- Load + elaborate, once, for an import-bearing target: the gate text (None when
-- the module type-checks, or is exempt) beside the trees the three phases share.
--
-- THE GATE MUST NOT READ THE DOCTEST-INJECTED TREE.  A doctest EXPRESSION is not
-- part of what `medaka check` accepts: an example need not type-check, and
-- `stdlib/async.mdk`'s `async.run (sleep …)` examples perform `<Clock>` inside
-- the synthesized `__dt_i__ () = debug (…)` functions.  Reading the injected
-- tree would therefore reject modules `check` accepts.
--
-- So the gate's source depends on whether the interpreter needs doctests:
--
--   no injection  the tree the phases need IS the graph as written, so one
--                 elaboration is both the gate and their input, and the gate is
--                 that elaboration's own per-module diagnostics (`gatedDrive`).
--                 It is the only drive of its invocation, so it records nothing.
--   injection     the phases need the injected tree and the gate must not read
--                 it, so the two cannot be one pass.  The gate is the same
--                 elaboration of the graph as written, and the phases' injected
--                 elaboration comes after it.  Both are keyed under the target's
--                 chain: the first serves or records the trees of the imports. The
--                 injected drive shares those recordings with the verbatim drive
--                 because only the entry gained example bindings.
--
-- On either arm a graph resolve rejects is never elaborated (`gatedDrive`,
-- `exemptResolveGate`); an exempt module's gate is resolve alone.
--
-- A target judged on its names alone whose trees no phase reads is not
-- elaborated; only its resolve gate runs, after the load has set
-- `modulePathMap`.
prepareMulti : MultiRequest ->
  <IO> Result TestReportError (Prepared, DoctestBatch)
prepareMulti request =
  let TestTarget { path, roots, ... } = request.target
  let PreludeInputs { pnStdlibDir = stdlibDir, pnRuntimeSrc, pnCoreSrc, ... } =
    request.prelude.inputs
  let (loaded, sources) = perfRow "test-load" path (_ =>
    loadProgramFilesLocatedCachedSourcesNotesE
      (shippedModuleParser
        (msg => reportTestLine (Some msg))
        (shippedTrees request))
      (Ref omEmpty)
      (_ => None)
      path
      roots)
  match loaded
    Err le => Err (loadFailure stdlibDir path le)
    Ok (mods, _) =>
      modulePathMap := map modIdToPath mods
      let sibling = siblingPairsOf roots mods
      -- The graph as written is resolved once, and every reader of it (the gate,
      -- the exempt gate, the examples, the injected drive) reads this value.
      -- Internal externs are judged as `medaka check` judges them.
      let (trusted, classes) =
        graphTrust path roots stdlibDir (map dropPathTriple mods)
      let walk =
        guardedFrontWalk False trusted classes sibling pnRuntimeSrc pnCoreSrc
      let written = resolveGraph walk (desugaredModPairs mods)
      let (batch, injectedProgram) =
        examplesResolved walk written stdlibDir request.batch
      let prepared =
        if (request.rule == JudgeNames || request.held)
          && request.treeUse == TreesUnread then
          unlessRefused
            (preparedPair unreadTrees)
            (exemptResolveGate stdlibDir sources mods written)
        else
          perfRow
            "test-gate"
            (if request.treeUse == TreesWithExamples then
              "check"
            else
              "elaborate")
            (_ =>
              elaborateFor
                request
                walk
                sources
                mods
                written
                (buildSynthDecls batch.bindings)
                injectedProgram)
      map (work => (work, batch)) prepared

-- [value], or a gate's refusal when it has one.
unlessRefused : a -> Option TestReportError -> Result TestReportError a
unlessRefused _ (Some err) = Err err
unlessRefused value None = Ok value

elaborateFor : MultiRequest ->
  ResolveWalk ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  List Decl ->
  Option ResolvedProgram ->
  <IO> Result TestReportError Prepared
elaborateFor request walk sources mods written synthDecls injectedProgram =
  let prelude = request.prelude
  let rawModules = desugaredModPairs mods
  if request.treeUse == TreesWithExamples then
    let drive = recordingTestDrive request walk mods
    let verbatim = drive (valueMainCandidate prelude.coreDecls rawModules)
    let injected =
      _ => perfRow "test-elab" "injected" (_ =>
        forceInjected
          prelude
          walk
          drive
          mods
          synthDecls
          written
          injectedProgram)
    map (_ => injected) (gatedDrive request walk sources mods written verbatim)
  else
    let drive = oneShotElab request walk mods
    let trees = treesOfElab prelude walk rawModules
    match request.rule
      JudgeNames =>
        let stdlibDir = prelude.inputs.pnStdlibDir
        match exemptResolveGate stdlibDir sources mods written
          Some err => Err err
          None =>
            let (elaborated, _, _) = drive written
            Ok (preparedPair (Ok (trees elaborated)))
      _ =>
        map
          (elaborated =>
            preparedPair
              (option unelaboratedTrees (e => Ok (trees e)) elaborated))
          (gatedDrive request walk sources mods written drive)

-- The graph as written supplies both the gate and the test phases. Its subject
-- remains a fresh check so a test sibling sees the subject's private bindings.
oneShotElab : MultiRequest ->
  ResolveWalk ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <IO> (ElabResult, TcReport, DriveOutputs)
oneShotElab request walk mods resolved =
  let coreDecls = resolvedCore resolved
  let decls = resolvedModules resolved
  let valueMain = valueMainCandidate coreDecls decls
  let inputs = testDriveInputs walk.rwSibling coreDecls
  let seeded = seedTestTrees request mods resolved
  match savedTreeKeys (omKeys seeded) mods resolved
    None => elaborateModulesWithReport inputs valueMain None resolved
    Some keys => elaborateModulesChainReport inputs valueMain "" keys resolved

seedTestTrees : MultiRequest ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <IO> OrdMap String
seedTestTrees request mods resolved = match shippedTrees request
  None => omEmpty
  Some inputs =>
    let (_, owned) =
      stdlibOwnership
        request.target.path
        request.target.roots
        inputs.pnStdlibDir
        (map dropPathTriple mods)
    seedStdlibTreeFiles failWith inputs owned mods (resolvedModules resolved)

-- The phases' trees: [modules] beside their elaboration.
treesOfElab : TestPrelude ->
  ResolveWalk ->
  List (String, List Decl) ->
  ElabResult ->
  ProgramTrees
treesOfElab prelude walk rawModules elaborated =
  let sibling = walk.rwSibling
  let written = WrittenProgram {
    runtime = prelude.runtimeDecls,
    core = prelude.coreDecls,
    modules = rawModules,
  }
  let (core, modules) =
    mangleCtorCollisionsPair sibling (elaborated.erCore, elaborated.erModules)
  let facts = withSibling sibling (factsOfElab elaborated)
  ProgramTrees { written, core, modules, facts }

-- Stands in for the trees of a graph resolve rejected.  Its gate is an error, so
-- no phase reads them.
unelaboratedTrees : Result String ProgramTrees
unelaboratedTrees =
  Err
    "medaka test: internal error: a graph resolve rejected has no elaborated trees"

type TestTreeDrive = Bool -> ResolvedProgram -> <IO> (ElabResult, TcReport, DriveOutputs)

-- The verbatim and injected drives share the same imports and their binders.
-- Relocate their files once so an in-process recording keeps its imports' identities.
recordingTestDrive : MultiRequest ->
  ResolveWalk ->
  List (String, String, List Decl) ->
  TestTreeDrive
recordingTestDrive request walk mods =
  let chainKey = chainKeyOf request.target.path request.target.roots
  let held = Ref None
  valueMain resolved =>
    let keys = match held.value
      Some before => before
      None =>
        retainModuleInterfaces (map ((mid, _, _) => mid) mods)
        let seeded = seedTestTrees request mods resolved
        let first = RecordingWithTrees (graphIdOf mods).giSteps seeded
        held := Some first
        first
    elaborateModulesChainReport
      (testDriveInputs walk.rwSibling (resolvedCore resolved))
      valueMain
      chainKey
      keys
      resolved

preparedPair : Result String ProgramTrees -> Prepared
preparedPair pair =
  _ =>
    injectedExampleDiags := omEmpty
    pair

-- The doctest-injected elaboration's own errors on the examples, by doctest line
-- (`exampleDiagLines`), written by the elaboration that built the trees the
-- interpreter arm runs.  The gate never reads that tree (`prepareMulti`), so an
-- example the typechecker could not complete evidence for is otherwise unknown
-- until the evaluator meets its unrouted dictionary, whose panic no example can
-- catch: `renderOneExample` reports it as that example's failure instead.
injectedExampleDiags : Ref (OrdMap String)
injectedExampleDiags = Ref omEmpty

-- Each error of [perMod]'s last module (the one the examples are injected into)
-- under its line.  An example's binding is parsed on its own doctest line
-- (`tools.doctest`'s `synthOne`), a comment line no declaration of the module
-- starts on.
exampleDiagLines : List (String, (List TcDiag, List TcDiag)) -> OrdMap String
exampleDiagLines perMod = match reverseL perMod
  (_, (errs, _)) :: _ =>
    firstMessagePerLine
      (flatMap
        (d => match d
          TcDiag _ _ (Some (Loc _ line _ _ _)) msg _ _ => [(line, msg)]
          _ => [])
        errs)
  [] => omEmpty

-- The first message of [lineMsgs] on each line, keyed by the line's decimal text.
firstMessagePerLine : List (Int, String) -> OrdMap String
firstMessagePerLine lineMsgs =
  fold
    (acc (line, msg) =>
      if omHasKey (intToString line) acc then
        acc
      else
        omInsert (intToString line) msg acc)
    omEmpty
    lineMsgs

-- The injected elaboration drives [injectedProgram], the examples' resolve of
-- this same tree, when `examplesResolved` handed it on; otherwise it derives
-- the tree from [written] by resolving the entry alone again under [walk].
forceInjected : TestPrelude ->
  ResolveWalk ->
  TestTreeDrive ->
  List (String, String, List Decl) ->
  List Decl ->
  ResolvedProgram ->
  Option ResolvedProgram ->
  <IO> Result String ProgramTrees
forceInjected prelude walk drive mods synthDecls written injectedProgram =
  let injected = injectIntoLast synthDecls (desugaredModPairs mods)
  let resolved = match injectedProgram
    Some program => program
    None => injectedResolved walk written synthDecls
  let (elab, _, _) = drive False resolved
  injectedExampleDiags := exampleDiagLines elab.erPerModule
  Ok (treesOfElab prelude walk injected elab)

-- The phases' trees, or `unreadTrees` when no phase under `engines` reads
-- them.  The gate is decided before this and does not depend on it.
phaseTrees : List Engine ->
  TestTarget ->
  Prepared ->
  <IO> Result String ProgramTrees
phaseTrees engines target prepared =
  if treesUnread engines target.decls then unreadTrees else prepared ()

-- Only the prop planner (`planModules`) and the interpreter arms read the
-- elaborated trees.  The native doctest and `test "…"` arms compile the
-- target's source in a child process and ignore them.
treesUnread : List Engine -> List Decl -> Bool
treesUnread engines userDecls =
  not (hasInterpEngine engines) && not (hasProps userDecls)

hasInterpEngine : List Engine -> Bool
hasInterpEngine [] = False
hasInterpEngine (EngInterp :: _) = True
hasInterpEngine (_ :: rest) = hasInterpEngine rest

-- Stands in for the trees whenever `treesUnread` holds.
unreadTrees : Result String ProgramTrees
unreadTrees =
  Err
    "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"

-- The single-file prop/`test "…"` arm's elaboration: the degenerate 1-module
-- list over the whole prelude (`programIsCore` ⇒ [], so `medaka test
-- stdlib/core.mdk` does not double-prepend it).  Built once and shared by the
-- two phases, rather than elaborated once in each.  Nothing is injected, so the
-- diagnostics beside it are the `helperElabDiags` of the program.
prepareSingle : TestPrelude ->
  TestTarget ->
  <IO> (ProgramTrees, List (String, TcDiag))
prepareSingle prelude target =
  let (livePrelude, rootId) = singleRootScope prelude.coreDecls target
  let written = WrittenProgram {
    runtime = prelude.runtimeDecls,
    core = livePrelude,
    modules = [(rootId, target.decls)],
  }
  perfRow "test-elab" "single" (_ => helperElaboration written [])

-- One `[perf]` row (`MEDAKA_PERF`, support/timer.mdk) around a step of the
-- harness itself, so the parent's load, gate, phase elaboration and prop
-- planning are measured beside the child builds' `emit-ir`/`clang` rows.
perfRow : String -> String -> (Unit -> <IO> a) -> <IO> a
perfRow label ops work =
  let t0 = now ()
  let result = work ()
  emitPhase (perfEnabled ()) label (now () - t0) ops
  result

-- [requests] planned against the program's root module, under the `prop-plan`
-- row.
planProps : TestTarget ->
  ProgramTrees ->
  List PropRequest ->
  <IO> Result PlanError (PlanEnv, List PreparedPropRequest)
planProps target trees requests =
  let root = rootPlanModuleId trees.written.modules target.path
  let modules = planModules trees
  let props = elaboratedRootProps trees.modules target.decls
  perfRow "prop-plan" root (_ =>
    preparePlannedPropRequests root modules requests props)

driveAll : TestOptions ->
  Report ->
  TestPrelude ->
  TestTarget ->
  GateRule ->
  TargetPins ->
  <IO> Bool
driveAll options report prelude target rule pins
  | hasUseDecls target.decls =
    driveMulti options report prelude target rule pins
  | otherwise = match singleFileGate prelude target rule
    Err err =>
      ePutStrLn (gateRefusal rule target err)
      False
    Ok held => driveSingle options report prelude target held pins

driveMulti : TestOptions ->
  Report ->
  TestPrelude ->
  TestTarget ->
  GateRule ->
  TargetPins ->
  <IO> Bool
driveMulti options report prelude target rule pins =
  currentEvalFile := target.path
  let allExamples = targetExamples target.source
  let batch =
    doctestBatch target.decls (filterExamplesByName options.filter allExamples)
  let held = heldByGroup options target
  let gated = prepareMulti MultiRequest {
    prelude = prelude,
    target = target,
    rule = rule,
    treeUse = treeUseOf options.engines target allExamples,
    batch = batch,
    stdlibTrees = FromShippedFiles,
    held = held,
  }
  match gated
    Err err =>
      ePutStrLn (gateRefusal rule target err)
      False
    Ok (prepared, judged) =>
      if filterMatchedNothing options.filter target then
        filterMatchedNothingNotice target.path
        False
      else
        let trees = phaseTrees options.engines target prepared
        let merged = multiNativeRuns options target pins trees judged
        armAbortReport options.engines
        let (doctestsOk, doctests) =
          runDoctests options report target (DtPair trees) merged judged
        let (laterOk, later) =
          runLaterPhases options report prelude target pins trees merged
        closeReport options target (doctestsOk && laterOk) (doctests :: later)

-- The prelude-only arm.  Its doctest phase evaluates a flat `elaborateOne` tree
-- and its prop/`test "…"` phases a pair, so the two cannot share one
-- elaboration; the two PHASES that can share one now do, and neither
-- elaboration happens for a module that declares nothing for it to run.
driveSingle : TestOptions ->
  Report ->
  TestPrelude ->
  TestTarget ->
  Option ProgramTrees ->
  TargetPins ->
  <IO> Bool
driveSingle options report prelude target held pins =
  currentEvalFile := target.path
  let examples =
    filterExamplesByName options.filter (targetExamples target.source)
  if filterMatchedNothing options.filter target then
    filterMatchedNothingNotice target.path
    False
  else
    let (batch, examplesProgram) =
      singleExamplesResolved prelude target examples
    let elaborate = _ => singlePhaseTrees options.engines prelude target held
    let (early, merged) = singleNativeRuns options target pins elaborate batch
    armAbortReport options.engines
    let (doctestsOk, doctests) = singleDoctestPhase (_ =>
      runDoctests
        options
        report
        target
        (DtSingle prelude target examplesProgram)
        merged
        batch)
    let (laterOk, later) =
      if runsLaterPhases options target then
        let trees = match early
          Some elaborated => elaborated
          None => elaborate ()
        runLaterPhases options report prelude target pins trees merged
      else
        (True, [])
    closeReport options target (doctestsOk && laterOk) (doctests :: later)

-- The phases after the doctests, in order: the interpreter worker, which
-- answers for both, then the properties, then the `test "…"` decls.  The
-- tallies are one per phase.
runLaterPhases : TestOptions ->
  Report ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  Option NativeArmResults ->
  <IO> (Bool, List Tally)
runLaterPhases options report prelude target pins trees merged =
  let worker = evalWorkerFor options prelude target pins trees
  let rows = EngineRows { merged, worker }
  let (propsOk, props) = runPropsPinned options report target pins trees rows
  let (testsOk, tests) = runTestDeclsPinned options report target pins rows
  (propsOk && testsOk, [props, tests])

-- `runLaterPhases` with the graded rows returned and nothing printed.
laterPhaseRows : TestOptions ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  Option NativeArmResults ->
  <IO> (List GradedProp, List GradedTest)
laterPhaseRows options prelude target pins trees merged =
  let worker = evalWorkerFor options prelude target pins trees
  let rows = EngineRows { merged, worker }
  let props = propsReportPinned options target pins trees rows
  let tests = testDeclsReportPinned options target pins rows
  (gradeProps pins props, gradeTests pins (testRowsForPins tests))

-- Ends a printed report: the total over its phases, then the seed line when
-- something failed.  Returns [ok].
closeReport : TestOptions -> TestTarget -> Bool -> List Tally -> <IO> Bool
closeReport options target ok tallies =
  printTotalLine options.engines target.path tallies
  seedHintUnless ok

-- The prelude-only arm's prop/`test "…"` pair, or `unreadTrees` when no phase
-- under `engines` reads it.  [held] is the gate's pair; only an exempt module,
-- which holds no pair, elaborates one here.
singlePhaseTrees : List Engine ->
  TestPrelude ->
  TestTarget ->
  Option ProgramTrees ->
  <IO> Result String ProgramTrees
singlePhaseTrees engines prelude target held =
  if treesUnread engines target.decls then
    unreadTrees
  else match held
    Some trees => Ok trees
    None => Ok (fst (prepareSingle prelude target))

-- The compiled arms share one merged probe when one compiled engine runs alone,
-- the file is not the prelude, and its arms would otherwise build two probes or
-- more.  The prelude keeps one probe per arm: its doctest arm is never built
-- (`nativeSkipReason`) and its property arm drops the spliced source.  A file
-- with a smoke example also keeps them.  A smoke example is a unit function its
-- own section calls (`native_doctest.mdk` `valueLine`), so a merged binary would
-- run it once; the split stands only because no gate measures the merged probe
-- for such a file.  Under a second engine the property plan would be made before the
-- interpreter's doctest elaboration, between it and the later reads of the
-- pair, so those runs keep one probe per arm.
mergingEngine : TestOptions ->
  TestTarget ->
  TargetPins ->
  DoctestBatch ->
  Option Engine
mergingEngine options target pins batch = match options.engines
  [engine] if isSome (probeBackendOf engine)
    && not (programIsCore target.decls)
    && baseOf target.path /= "core.mdk"
    && not (anyList (e => isNone (exampleExpected e)) batch.examples)
    && nativeProbeCount options target pins engine batch >= 2 => Some engine
  _ => None

-- The probes the compiled arms build one per arm: the doctests, the batch of
-- ordinary tests, each test pinned as an expected error of [engine], and the
-- properties.
nativeProbeCount : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  DoctestBatch ->
  Int
nativeProbeCount options target pins engine batch =
  let doctests = if isNonEmptyL batch.examples then 1 else 0
  let tests = match nativeTestArmsOf options target pins engine
    Some (_, pinned) => 1 + listLen pinned
    None => 0
  let props = if hasProps target.decls then 1 else 0
  doctests + tests + props

-- Whether this run evaluates the target's `test "…"` decls.
runsTests : TestOptions -> TestTarget -> Bool
runsTests options target =
  options.phases == PropsAndTests && hasTests target.decls

-- Whether anything runs after the doctests.
runsLaterPhases : TestOptions -> TestTarget -> Bool
runsLaterPhases options target =
  hasProps target.decls || runsTests options target

nativeTestArmsOf : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  Option (List (String, Int, Expr), List (String, Int, Expr))
nativeTestArmsOf options target pins engine =
  if runsTests options target then
    Some
      (nativeTestArms
        engine
        pins
        (filterTestsByName options.filter (nativeRawTests target.source)))
  else
    None

-- `nativeRunsFor` on the import-bearing arm, whose pair is already prepared.
multiNativeRuns : TestOptions ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  DoctestBatch ->
  <IO> Option NativeArmResults
multiNativeRuns options target pins trees batch =
  nativeRunsFor
    (mergingEngine options target pins batch)
    options
    target
    pins
    trees
    batch

-- `nativeRunsFor` on the prelude-only arm, with the pair it prepares early when
-- the merged probe needs it: a merged probe plans the properties before the
-- doctest phase, and the native doctest arm reads no tree, so nothing that
-- phase evaluates is elaborated in between.  The first component is that early
-- pair, None when each arm runs on a probe of its own; [trees] builds it.
singleNativeRuns : TestOptions ->
  TestTarget ->
  TargetPins ->
  (Unit -> <IO> Result String ProgramTrees) ->
  DoctestBatch ->
  <IO> (Option (Result String ProgramTrees), Option NativeArmResults)
singleNativeRuns options target pins trees batch =
  let merging = mergingEngine options target pins batch
  let early =
    if isSome merging && runsLaterPhases options target then
      Some (trees ())
    else
      None
  let merged =
    nativeRunsFor merging options target pins (optionOr unreadTrees early) batch
  (early, merged)

-- The compiled arms' results from one merged probe (`tools/native_probe.mdk`)
-- run before the phases, or None when each arm runs on a probe of its own.
-- [merging] is the engine whose arms merge (`mergingEngine`); [trees] what the
-- property phase reads.
nativeRunsFor : Option Engine ->
  TestOptions ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  DoctestBatch ->
  <IO> Option NativeArmResults
nativeRunsFor merging options target pins trees batch = do
  engine <- merging
  backend <- probeBackendOf engine
  Some
    (runMergedNativeArms
      backend
      target.path
      target.source
      target.decls
      (if isNonEmptyL batch.examples then Some batch else None)
      (nativeTestArmsOf options target pins engine)
      (nativePropPhase options target pins engine trees))

-- The compiled property phase on the leaf the merged probe hands it: the path
-- `propsReportEngines` takes for a compiled engine.
nativePropPhase : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  Result String ProgramTrees ->
  NativePropLeaf ->
  <IO> List PropResult
nativePropPhase options target pins engine trees leaf
  | not (hasProps target.decls) = []
  | otherwise = match trees
    Err _ => []
    Ok program => compiledPropRows options target pins engine leaf program

-- The merged probe's property rows when [engines] is the one engine that built
-- it, else the rows [run] computes.
nativePropRowsOr : List Engine ->
  Option NativeArmResults ->
  (Unit -> <IO> List PropResult) ->
  <IO> List PropResult
nativePropRowsOr [engine] native run = match armResultsFor engine native
  Some (NativeArmResults _ _ rows _ _) => rows
  None => run ()
nativePropRowsOr _ _ run = run ()

-- What the engines computed before the phase that reports it: the merged
-- probe's rows, and the interpreter worker's.
data EngineRows = EngineRows {
  merged : Option NativeArmResults,
  worker : EvalWorkerRows,
}

-- The merged probe's results when [engine] built it.  A probe one backend
-- built never stands for another engine's run.
armResultsFor : Engine -> Option NativeArmResults -> Option NativeArmResults
armResultsFor engine (Some (arms@(NativeArmResults backend _ _ _ _)))
  | probeBackendOf engine == Some backend = Some arms
armResultsFor _ _ = None

export
filterMatchedNothingText : String -> String
filterMatchedNothingText target =
  "medaka test: \{target}: --filter matched no doctests, props, or `test \"…\"` decls"

filterMatchedNothingNotice : String -> <IO> Unit
filterMatchedNothingNotice target = ePutStrLn (filterMatchedNothingText target)

-- ── doctest phase ────────────────────────────────────────────────────────────

-- `medaka test --filter <substring>` (#2295) keeps only examples whose input
-- expression contains the substring — doctests have no separate "name", the
-- input line IS the identity a reader would filter by.
filterExamplesByName : Option String -> List Example -> List Example
filterExamplesByName None examples = examples
filterExamplesByName (Some sub) examples =
  filterList (ex => substringMatch sub (exampleInput ex)) examples

runDoctests : TestOptions ->
  Report ->
  TestTarget ->
  DoctestTrees ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> (Bool, Tally)
runDoctests options report target trees merged batch =
  match report
    EveryRow => putStrLn ("running doctests in " ++ target.path)
    OmitPlainPasses => ()
  match batch.examples
    [] =>
      match report
        EveryRow => putStrLn "  (no doctests found)"
        OmitPlainPasses => ()
      (True, noTally)
    _ => runEngines options.engines report target.path (engine =>
      runChosenOn engine target trees merged batch)

-- Run the doctests under each requested engine in turn, AND-ing pass/fail
-- across engines. With exactly one engine (the default `[EngNative]`, or
-- `--engines eval`) no engine tag is printed and only ONE build/run happens.
-- With more than one, each engine's block is labelled so the reports (and
-- their independent pass/fail) don't run together.
runEngines : List Engine ->
  Report ->
  String ->
  (Engine -> <IO> RunResult) ->
  <IO> (Bool, Tally)
runEngines [engine] report path run = reportDoctests report path (run engine)
runEngines engines report path run = runEnginesTagged engines report path run

runEnginesTagged : List Engine ->
  Report ->
  String ->
  (Engine -> <IO> RunResult) ->
  <IO> (Bool, Tally)
runEnginesTagged engines report path run = go engines
  where
    go [] = (True, noTally)
    go (engine :: rest) =
      putStrLn ""
      putStrLn "-- \{engineName engine} --"
      let (ok, tally) = reportDoctests report path (run engine)
      let (restOk, restTally) = go rest
      (ok && restOk, tallyAdd tally restTally)

-- ── engine dispatch (#81 Stage 3) ────────────────────────────────────────────
-- The SINGLE call site that picks an execution engine. `EngInterp` runs
-- `runChosen` (today's interpreter path, verbatim); `EngNative` compiles the
-- module to a real native binary via `tools.native_doctest` (Stage 2) and runs
-- that, and `EngWasm` builds the same probe for `wasmgc/node`.  All three judge
-- through the SAME `buildDetailsFrom` seam (one inside `runChosen`, the others
-- inside `runNativeDoctests` itself) — extraction, synth generation, and
-- judging are never duplicated here, only the execution engine differs.
runChosenOn : Engine ->
  TestTarget ->
  DoctestTrees ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> RunResult
runChosenOn engine target trees merged batch = match probeBackendOf engine
  None => runChosen trees batch
  Some backend => compiledDoctests engine backend target merged batch

-- A compiled engine's doctests: the merged probe's result when that engine
-- built it, else a doctest probe of its own.
compiledDoctests : Engine ->
  ProbeBackend ->
  TestTarget ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> RunResult
compiledDoctests engine backend target merged batch =
  match armResultsFor engine merged
    Some (NativeArmResults _ result _ _ _) => result
    None =>
      runNativeDoctests backend target.path target.source target.decls batch

-- The interpreter arm.  `DtPair` is the one elaboration the whole invocation
-- shares; `DtSingle` elaborates HERE — this is the first point that knows the
-- module has examples worth a tree.
--
-- The prelude-only shape keeps the whole prelude (a user name shadows core only
-- for user code; core resolves against core), appends the synth decls,
-- dict-elaborates and runs core beside the module.  When the file under test IS the prelude
-- (`medaka test stdlib/core.mdk`) it already declares everything the prelude provides, so
-- prepending it would duplicate every top-level decl (two `Bounded Char` impls, etc.) and
-- corrupt return-position dispatch — hence `programIsCore`.  That case alone is flattened to
-- the shape `evalOneRootEnvFacts` consumes (`elaborateOne`'s), keeping the module's
-- diagnostics for the examples, and its root frame carries the examples' synth
-- bindings the same way the pair arm's does.
runChosen : DoctestTrees -> DoctestBatch -> <IO> RunResult
runChosen (DtPair (Err e)) batch = buildDetailsFrom (Err e) batch
runChosen (DtPair (Ok trees)) batch =
  -- The root's full env (locals, imports, globals); an example's synth binding
  -- is in its local cells, first in this flattened list.
  let rendered =
    let env =
      evalModulesRootEnvFacts
        trees.facts
        (testCapableExterns ())
        trees.core
        trees.modules
    renderExamples env injectedExampleDiags.value batch
  buildDetailsFrom (Ok rendered) batch
runChosen (DtSingle prelude target examplesProgram) batch =
  let allUser = target.decls ++ buildSynthDecls batch.bindings
  let isCore = programIsCore target.decls
  let livePrelude = livePreludeOf prelude.coreDecls target.decls
  let resolved = match examplesProgram
    Some program => program
    None =>
      resolveSingle
        prelude.runtimeDecls
        livePrelude
        (singleRootId target.roots target.path)
        allUser
  modulePathMap := [("__main__", target.path)]
  let elab = elaborateModules (testDriveInputs [] livePrelude) resolved
  let coreE = elab.erCore
  let modulesE = elab.erModules
  let perModule = elab.erPerModule
  let facts = factsOfElab elab
  let rendered =
    let env =
      if isCore then
        evalOneRootEnvFacts facts (testCapableExterns ()) [] (
          "__main__",
          coreE ++ flatMap snd modulesE,
        )
      else
        evalOneRootEnvFacts facts (testCapableExterns ()) coreE (
          "__main__",
          flatMap snd modulesE,
        )
    renderExamples env (exampleDiagLines perModule) batch
  buildDetailsFrom (Ok rendered) batch

-- ── The interpreter's adapter onto doctest.mdk's buildDetailsFrom seam ──────
-- buildDetailsFrom (Stage 1) wants "one rendered actual per example, or one
-- whole-file error" — not a raw interpreter env. This is the thin adapter:
-- for each example i, look up its synthesized unit function, `synthBinderName i`,
-- in the post-run env, apply it to `()`, and render the result.
renderExamples : List (String, Value e) ->
  OrdMap String ->
  DoctestBatch ->
  <e> List (Result String String)
renderExamples env diags batch =
  renderExamplesGo env diags batch.bindings 0 batch.examples

renderExamplesGo : List (String, Value e) ->
  OrdMap String ->
  List (Result String (List Decl)) ->
  Int ->
  List Example ->
  <e> List (Result String String)
renderExamplesGo env diags srs0 i0 exs0 = go srs0 i0 exs0
  where
    go _ _ [] = []
    go [] _ (_ :: _) = []
    go (sr :: srRest) i (ex :: rest) =
      renderOneExample env diags sr i ex :: go srRest (i + 1) rest

-- An example whose synth result is `Err` (it did not parse, or resolve rejected
-- it) has no binding of its own, so it is never looked up.  Its verdict is that
-- error.
--
-- No binding for `synthBinderName i` means that example's synth never ran (its
-- own decl was dropped, or the file errored before reaching it) — reported the
-- same way the interpreter always has: "could not evaluate: <expr>".
--
-- An example the typechecker reported an error on ([diags], `exampleDiagLines`) is
-- that error, never forced: its binding may carry an unrouted dictionary.
renderOneExample : List (String, Value e) ->
  OrdMap String ->
  Result String (List Decl) ->
  Int ->
  Example ->
  <e> Result String String
renderOneExample _ _ (Err synthMsg) _ _ = Err synthMsg
renderOneExample env diags (Ok _) i ex =
  match omLookup (intToString (exampleLine ex)) diags
    Some msg => Err "could not evaluate: \{exampleLabel ex}: \{msg}"
    None => match lookupBinding (synthBinderName i) env
      None => Err ("could not evaluate: " ++ exampleLabel ex)
      Some v => Ok (ppValue (force (applyValue (force v) VUnit)))

-- The loader-derived id for a single-file test target — shared by the
-- prelude-only doctest arm and `prepareSingle`.  `deps` mirrors
-- the loader's own `readDeps` of the project found from the directory the
-- target's package is found from (`entryDirOfRoots`).
--
-- Exported so a caller derives the id through this function: an id recomputed
-- inline can drift from it silently.  The doctest module identity this id feeds
-- is still open for import-bearing doctests (MedakaLang/medaka#1223).
export
singleRootId : List String -> String -> <IO> String
singleRootId roots target =
  let home = entryDirOfRoots roots target
  let deps = readDeps (findProjectRootOrSelf home)
  canonicalPathId deps roots target

-- ── doctest reporting ─────────────────────────────────────────────────────

-- The per-example lines and the `(F failed, E errors)` suffix live in
-- `compiler/tools/doctest.mdk` (#81 Stage 2), beside `RunResult`: a native engine must
-- report a `RunResult` identically to this one, and three copies of the printer
-- is how that silently stops being true.
reportDoctests : Report -> String -> RunResult -> <IO> (Bool, Tally)
reportDoctests report target result =
  printDoctestDetails target (quietDoctestRows report (runDetails result))
  let total = runPassed result + runFailed result + runErrors result
  putStr ("\n" ++ summaryLineText target plainKind (runPassed result) total)
  putStr (doctestFailSuffix result)
  putStr "\n"
  (
    runFailed result == 0 && runErrors result == 0,
    Tally {
      tallyPassed = runPassed result,
      tallyFailed = runFailed result + runErrors result,
      tallyErrors = runErrors result,
      tallyKnownRed = 0,
    },
  )

-- One phase's rows as the report's total line counts them: passed, failed
-- (failures and errors), known-red.  They are the numbers `--json` `summary`
-- carries, so the two cannot disagree.
-- `tallyErrors` counts the rows of `tallyFailed` that errored rather than
-- failed, so the total line can split them as each section's line does.
data Tally = Tally {
  tallyPassed : Int,
  tallyFailed : Int,
  tallyErrors : Int,
  tallyKnownRed : Int,
}

noTally : Tally
noTally =
  Tally { tallyPassed = 0, tallyFailed = 0, tallyErrors = 0, tallyKnownRed = 0 }

tallyAdd : Tally -> Tally -> Tally
tallyAdd (Tally p f e k) (Tally p2 f2 e2 k2) = Tally {
  tallyPassed = p + p2,
  tallyFailed = f + f2,
  tallyErrors = e + e2,
  tallyKnownRed = k + k2,
}

tallyRows : Tally -> Int
tallyRows (Tally p f _ k) = p + f + k

-- Closes a report that shows more than one section, or one section under more
-- than one engine: those print several summary lines, and a failure that
-- belongs to no summary line (a prop that did not build) is counted only here.
-- `total` keeps the line out of the `<file>: P/T passed` shape the per-engine
-- summaries have.
printTotalLine : List Engine -> String -> List Tally -> <IO> Unit
printTotalLine engines target tallies =
  let shown = count (t => tallyRows t > 0) tallies
  let several = shown >= 2 || shown >= 1 && listLen engines >= 2
  if several then
    putStrLn ("\n" ++ totalLineText target (fold tallyAdd noTally tallies))

totalLineText : String -> Tally -> String
totalLineText target (Tally p f e k) =
  summaryLineText target totalKind p (p + f + k) ++ totalLineSuffix (f - e) e k

-- The `<target>: P/T passed` line: `plainKind` for one section's summary,
-- `totalKind` for the closing total.
-- `childDied` recognises a finished report by these same pieces.
summaryLineText : String -> String -> Int -> Int -> String
summaryLineText target kind passed total =
  summaryLead target kind ++ summaryCounts passed total

summaryLead : String -> String -> String
summaryLead target kind = "\{target}: \{kind}"

plainKind : String
plainKind = ""

totalKind : String
totalKind = "total "

propertyKind : String
propertyKind = "properties "

summaryCounts : Int -> Int -> String
summaryCounts passed total =
  "\{intToString passed}\{countsSep}\{intToString total} passed"

countsSep : String
countsSep = "/"

-- A property result row opens with this prefix and carries no file name.
propRowPrefix : String -> String -> String
propRowPrefix name engine = "\{propRowLead}\{name}\" [\{engine}\{propRowArrow}"

propRowLead : String
propRowLead = "Testing \""

propRowArrow : String
propRowArrow = "] ... "

totalLineSuffix : Int -> Int -> Int -> String
totalLineSuffix 0 0 0 = ""
totalLineSuffix f e k =
  let parts = [
    if f > 0 || e == 0 then Some "\{intToString f} failed" else None,
    if e > 0 then Some "\{intToString e} errors" else None,
    if k > 0 then Some "\{intToString k} known-red" else None,
  ]
  " (\{joinWith ", " (somes parts)})"

-- ── prop phase ───────────────────────────────────────────────────────────────
-- Only runs (and prints) if the file declares props — mirrors the OCaml short
-- circuit (`Prop_runner.run_all` returns true with no output when none).

-- #2293/#2295 (a): raw-parse line lookup for `prop "…"` decls — same
-- rationale as `testLineTests` below (the elaborated body loses its ELoc, so
-- recover each prop's line from the located raw parse). Matched by
-- name (not position, unlike (b)'s `test "…"` fix): props are scoped to a name
-- match, not to (b)'s duplicate-name repair — a duplicate prop name is left
-- as is.
propLineTests : String -> List (String, Int)
propLineTests tsrc = propLines (targetDesugared tsrc)

-- ── #1292: elaborate, then rename cross-unit-colliding constructors ──────────
-- `eval.evalModulesRootEnvFacts` / `evalModulesWith` apply this rename themselves,
-- but applying it only there is not enough for `medaka test`: the `test "…"` and
-- prop phases pull their BODIES out of the SAME elaborated module list they hand
-- the driver (`elaboratedRootProps`, `collectTests`) and evaluate them in the
-- driver's env.  A body left with bare constructor references would look for a
-- cell the rename has moved.  Applying it here renames env and bodies together;
-- the driver's own call is then an idempotent no-op.  The elaboration's facts and
-- its error diagnostics, each keyed by its module, come back beside the trees.
elaborateModulesMangled : ResolvedProgram ->
  ((List Decl, List (String, List Decl)), ProgramFacts, List (String, TcDiag))
elaborateModulesMangled resolved =
  let (trees, facts, diags, _, _) = elaborateModulesMangledReport False resolved
  (trees, facts, diags)

-- `elaborateModulesMangled` beside its drive's report and outputs, with the
-- value-main obligation [valueMain] posed.
elaborateModulesMangledReport : Bool ->
  ResolvedProgram ->
  ((List Decl, List (String, List Decl)), ProgramFacts, List (String, TcDiag), TcReport, DriveOutputs)
elaborateModulesMangledReport valueMain resolved =
  let (elab, report, outputs) =
    elaborateModulesWithReport
      (testDriveInputs [] (resolvedCore resolved))
      valueMain
      None
      resolved
  match elab
    ElabResult { erCore = coreE, erModules = modulesE, erPerModule = perModule, erResidual = residual, ... } => (
      mangleCtorCollisionsPair [] (coreE, modulesE),
      factsOfElab elab,
      residual ++ perModuleErrors perModule [],
      report,
      outputs,
    )

-- Evaluate the file's `prop "…"` decls in the shared elaboration's root
-- environment.  `evalModulesRootEnvFacts` exposes the prelude globals (eq/compare)
-- the prop bodies need, and the bodies themselves come from the ELABORATED root
-- module (dict-passed call sites) so the file's own `=>`-constrained fns (set's
-- `fromList`/`wellFormed`) get their leading dict argument — raw bodies would
-- under-apply the now-dict-passed call and `force` a partial closure, so every
-- prop would "fail".
runPropsPinned : TestOptions ->
  Report ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  EngineRows ->
  <IO> (Bool, Tally)
runPropsPinned options report target pins trees rows
  | not (hasProps target.decls) = (True, noTally)
  | otherwise = match trees
    Err err =>
      ePutStrLn err
      (False, noTally)
    Ok _ =>
      let graded =
        gradeProps pins (propsReportPinned options target pins trees rows)
      let ok = printGradedPropRows None (quietPropRows report graded)
      printPropSummary target.path graded
      (
        ok,
        Tally {
          tallyPassed = cliCountPassedGradedProps graded,
          tallyFailed = cliCountFailedGradedProps graded,
          tallyErrors = 0,
          tallyKnownRed = knownRedCountProps graded,
        },
      )

-- The `<target>: properties P/T passed` line that closes the property phase,
-- as the doctest and `test` phases close with theirs; under `--quiet` it is
-- the only line a passing property leaves.
printPropSummary : String -> List GradedProp -> <IO> Unit
printPropSummary _ [] = ()
printPropSummary target rows =
  putStr
    ("\n"
      ++ summaryLineText
        target
        propertyKind
        (cliCountPassedGradedProps rows)
        (listLen rows))
  putStr
    (gradedTestSummarySuffix
      (cliCountFailedGradedProps rows)
      0
      (knownRedCountProps rows))
  putStr "\n"

-- `told` is the long detail the rows above last printed in full, with the
-- name of the property that printed it.  A file that does not build gives
-- every one of its properties the same error, and the report prints it under
-- the first only.
printGradedPropRows : Option (String, String) -> List GradedProp -> <IO> Bool
printGradedPropRows _ [] = True
printGradedPropRows told (row :: rest) =
  let raw = gradedPropRaw row
  let fullDetail = propResultDetail raw
  let ownDetail = withoutPrinted fullDetail
  let shownDetail = match toldProp told ownDetail
    Some first => "the same error as \"\{first}\", above"
    None => ownDetail
  let rawDetail = match gradedPropPinDetail row
    Some pin => "\{shownDetail}; \{pin}"
    None => shownDetail
  let detail =
    if propResultPassed raw && rawDetail == "" then
      "\{intToString (propResultCases raw)} tests passed"
    else
      rawDetail
  putStrLn
    "\{propRowPrefix (propResultName raw) (propResultEngine raw)}\{gradedPropHumanStatus row} (\{detail})"
  let _ =
    if gradedPropStatus row == "pass" then
      ()
    else
      putStrLn
        "  Seed: \{intToString (propResultSeed raw)}; Cases: \{intToString (propResultCases raw)}"
  let _ = match printedPart ownDetail fullDetail
    "" => ()
    printed => putStrLn (joinNl (map ("  " ++ _) (splitNl printed)))
  let nextTold =
    if isLongDetail ownDetail && isNone (toldProp told ownDetail) then
      Some (ownDetail, propResultName raw)
    else
      told
  let restPassed = printGradedPropRows nextTold rest
  gradedPropPassed row && restPassed

-- The lines of [full] after [plain], its first part: what the replay of a
-- failed law's counterexample printed, under the stream headings.
printedPart : String -> String -> String
printedPart plain full
  | stringLength full > stringLength plain =
    stringSlice (stringLength plain + 1) (stringLength full) full
  | otherwise = ""

-- The name of the property above that printed `detail` in full, when one did.
-- A one-line detail is as short as a pointer to it, so it is printed each time.
toldProp : Option (String, String) -> String -> Option String
toldProp (Some (shown, name)) detail =
  if shown == detail && isLongDetail detail then Some name else None
toldProp None _ = None

isLongDetail : String -> Bool
isLongDetail detail = isSome (indexOf "\n" detail)

gradedPropHumanStatus : GradedProp -> String
gradedPropHumanStatus row
  | gradedPropStatus row == "known-red" = "KNOWN-RED"
  | gradedPropPassed row = "OK"
  | otherwise = "FAILED"

-- The root module's elaborated decls — the prop and `test "…"` bodies both come
-- from here.  The root module is the LAST in the list (the loader returns
-- modules dependency-first, so the entry is last), and the degenerate 1-module
-- single-file list is its own root.  Falls back to the raw `userDecls` for an
-- empty list, which no caller produces.
elaboratedRootProps : List (String, List Decl) -> List Decl -> List Decl
elaboratedRootProps modules userDecls = optionOr userDecls (lastModule modules)

lastModule : List (String, List Decl) -> Option (List Decl)
lastModule [] = None
lastModule [(_, decls)] = Some decls
lastModule (_ :: rest) = lastModule rest

-- ── test phase (Phase 127 restored 2026-07-11) ───────────────────────────────
-- Symmetric with the prop phase: only runs (and prints) if the file declares
-- `test "…"` decls.  Each body is evaluated to an `Expectation` VALUE (panics are
-- NOT caught — a genuinely-crashing body aborts the run), and the pass/fail is
-- reported with the SAME shape as the doctest phase (RunResult/ExResult + loc +
-- summary + exit code), per P0-6.  Discovery reads the same shared elaboration
-- the prop phase does, and — like it — pulls the DTest bodies from the
-- ELABORATED root module so their `expectEqual`/… call sites carry the dict
-- argument (`import test`'s constrained assertions).

-- `engines` selects the execution engine(s) the same way the doctest phase's
-- does, and each engine's block is labelled when there is more than one.
runTestDeclsPinned : TestOptions ->
  Report ->
  TestTarget ->
  TargetPins ->
  EngineRows ->
  <IO> (Bool, Tally)
runTestDeclsPinned options report target pins rows
  | not (runsTests options target) = (True, noTally)
  | otherwise =
    let graded =
      gradeTests
        pins
        (testRowsForPins (testDeclsReportPinned options target pins rows))
    let ok = printGradedTestRows options.engines report target.path graded
    (
      ok,
      Tally {
        tallyPassed = cliCountPassedGradedTests graded,
        tallyFailed = cliCountFailedGradedTests graded,
        tallyErrors = snd (gradedTestHumanFailureCounts graded),
        tallyKnownRed = knownRedCountTests graded,
      },
    )

printGradedTestRows : List Engine ->
  Report ->
  String ->
  List GradedTest ->
  <IO> Bool
printGradedTestRows [] _ _ _ = True
printGradedTestRows [engine] report target rows =
  printGradedTestGroup
    report
    target
    (gradedTestsForEngine (engineName engine) rows)
printGradedTestRows engines report target rows =
  printGradedTestEngineGroups engines report target rows

printGradedTestEngineGroups : List Engine ->
  Report ->
  String ->
  List GradedTest ->
  <IO> Bool
printGradedTestEngineGroups xs0 report target rows = go xs0
  where
    go [] = True
    go (engine :: rest) =
      putStrLn ""
      putStrLn "-- \{engineName engine} --"
      let passed =
        printGradedTestGroup
          report
          target
          (gradedTestsForEngine (engineName engine) rows)
      let restPassed = go rest
      passed && restPassed

gradedTestsForEngine : String -> List GradedTest -> List GradedTest
gradedTestsForEngine _ [] = []
gradedTestsForEngine engine (row :: rest) =
  let next = gradedTestsForEngine engine rest
  let (rowEngine, _, _, _) = gradedTestRaw row
  if rowEngine == engine then row :: next else next

-- Reuses the doctest reporting SHAPE (`ok`/`FAIL <f>:<line>: <name>`, then the
-- `<f>: P/T passed[ (F failed, E errors)]` summary). Returns True iff every
-- test passed.
printGradedTestGroup : Report -> String -> List GradedTest -> <IO> Bool
printGradedTestGroup report target rows =
  let passed = printGradedTestLines report target (quietTestRows report rows)
  let passedCount = cliCountPassedGradedTests rows
  let (failedCount, errorCount) = gradedTestHumanFailureCounts rows
  let knownRed = knownRedCountTests rows
  let total = listLen rows
  putStr ("\n" ++ summaryLineText target plainKind passedCount total)
  putStr (gradedTestSummarySuffix failedCount errorCount knownRed)
  putStr "\n"
  passed

printGradedTestLines : Report -> String -> List GradedTest -> <IO> Bool
printGradedTestLines report target rows = go None rows
  where
    go _ [] = True
    go told (row :: rest) =
      let (engine, name, line, raw) = gradedTestRaw row
      let label = "\{name} [\{engine}]"
      if report == EveryRow then printTestRunning target line label
      let _ =
        if gradedTestStatus row == "known-red" then
          putStrLn
            "  known-red \{target}:\{intToString line}: \{label} (\{gradedTestPinDetailText row})"
        else do
          let _ = printTestVerdict target told line label raw
          match gradedTestPinDetail row
            Some detail => putStrLn "  pin: \{detail}"
            None => ()
      let restPassed = go (toldAfter told line raw) rest
      gradedTestPassed row && restPassed

-- The long error the rows above last printed in full, with the line of the
-- test that printed it.  A file that does not build gives every one of its
-- tests the same error, and the report prints it under the first only.
toldAfter : Option (String, Int) -> Int -> ExResult -> Option (String, Int)
toldAfter told line (Errored msg)
  | isSome (toldLine told msg) = told
  | otherwise = Some (msg, line)
toldAfter told _ _ = told

-- The line of the test above that printed `msg` in full, when one did.  A
-- one-line error is as short as a pointer to it, so it is printed each time.
toldLine : Option (String, Int) -> String -> Option Int
toldLine (Some (shown, line)) msg =
  if shown == msg && isSome (indexOf "\n" msg) then Some line else None
toldLine None _ = None

-- Human summaries preserve raw test failures and errors, while a held pin gets
-- its own count rather than being laundered into the pass numerator.
gradedTestHumanFailureCounts : List GradedTest -> (Int, Int)
gradedTestHumanFailureCounts [] = (0, 0)
gradedTestHumanFailureCounts (row :: rest) =
  let (failed, errors) = gradedTestHumanFailureCounts rest
  if gradedTestStatus row == "known-red" then
    (failed, errors)
  else
    let (_, _, _, raw) = gradedTestRaw row
    match raw
      Pass _ _ =>
        if gradedTestPassed row then (failed, errors) else (failed + 1, errors)
      Fail _ _ _ => (failed + 1, errors)
      Errored _ => (failed, errors + 1)

gradedTestSummarySuffix : Int -> Int -> Int -> String
gradedTestSummarySuffix failed errors knownRed
  | failed == 0 && errors == 0 && knownRed == 0 = ""
  | otherwise =
    " (\{intToString failed} failed, \{intToString errors} errors, \{intToString knownRed} known-red)"

gradedTestPinDetailText : GradedTest -> String
gradedTestPinDetailText row = optionOr "" (gradedTestPinDetail row)

testRowsForPins : List (Engine, String, Int, ExResult) ->
  List (String, String, Int, ExResult)
testRowsForPins [] = []
testRowsForPins ((engine, name, line, result) :: rest) =
  (engineName engine, name, line, result) :: testRowsForPins rest

-- The `test "…"` decls to evaluate: the elaborated root module's, with each
-- body's source line recovered from the located parse.
rootTestsOf : Option String ->
  TestTarget ->
  List (String, List Decl) ->
  List (String, Int, Expr)
rootTestsOf filterOpt target modsM =
  filterTestsByName
    filterOpt
    (attachRawLines
      (testLineTests target.source)
      (collectTests (elaboratedRootProps modsM target.decls)))

-- ── the native arm ──────────────────────────────────────────────────────────
-- The probe compiles the file's SOURCE, so it needs the RAW (parsed, not
-- desugared, not elaborated) bodies: those are what `printer.declToString` can
-- render back as ordinary bindings for the probe program.  The interpreter arm
-- needs the opposite — the elaborated bodies, whose `expectEqual` call sites
-- already carry their dictionary argument.  Both lists come from the same
-- source through the same `--filter`, so index `i` names the same test in each.
nativeRawTests : String -> List (String, Int, Expr)
nativeRawTests tsrc = collectTests (targetRaw tsrc)

-- Line map keyed by test name, from the located parse of the source held by
-- `targetDesugared` (an unlocated `parse` would leave placeholder line-1 locs).
testLineTests : String -> List (String, Int, Expr)
testLineTests tsrc = collectTests (targetDesugared tsrc)

-- `medaka test --filter <substring>` (#2295): keep only `test "…"` decls whose
-- name contains the substring.
filterTestsByName : Option String ->
  List (String, Int, Expr) ->
  List (String, Int, Expr)
filterTestsByName None tests = tests
filterTestsByName (Some sub) tests =
  filterList (t => substringMatch sub (fst3 t)) tests

fst3 : (a, b, c) -> a
fst3 (a, _, _) = a

-- The elaborated (dict-passed) body loses its leading ELoc (the marker rewrites
-- the leftmost method EVar into a dict node), so take each test's line from the
-- RAW parsed decls.
--
-- #2295 (b): matched by POSITION, not by test NAME. A name match
-- collapses two same-named `test "…"` decls onto one line and reports line 0
-- for any name it fails to find (which can also happen silently on a
-- rename mismatch between the two decl lists). `raw` and the elaborated
-- `DTest` list both come from the SAME source (`testLineTests tsrc` and
-- `collectTests rootTests` respectively) via the same desugar pipeline that
-- neither reorders nor drops/duplicates DTest decls, so the Nth raw entry and
-- the Nth elaborated entry are the SAME source `test "…"` decl regardless of
-- what either is named — a position match survives duplicate names, and a raw
-- list at least as long as the elaborated one (the normal case) never falls
-- back to `0`.
attachRawLines : List (String, Int, Expr) ->
  List (String, Int, Expr) ->
  List (String, Int, Expr)
attachRawLines _ [] = []
attachRawLines [] ((name, _, body) :: rest) =
  (name, 0, body) :: attachRawLines [] rest
attachRawLines ((_, l, _) :: rawRest) ((name, _, body) :: rest) =
  (name, l, body) :: attachRawLines rawRest rest

-- ── the eval arm's capability gate (#2588) ──────────────────────────────────
-- `medaka test` evaluates `test "…"` bodies under a capability policy
-- (eval.testCapableExterns) that binds the clock, the GC counter and stderr and
-- nothing else.  A body reaching past it — directly, or through a stdlib
-- wrapper like `runCommandOk` — would otherwise die mid-run with eval's own `unbound
-- identifier runCommand`, a message about the interpreter's internals that
-- names no test and arrives after earlier tests have already reported.
--
-- The gate answers the same question by name, before anything runs, and refuses
-- the WHOLE FILE rather than the individual test: the tests that would still
-- have run are not the point when the file as written cannot be run as asked.
-- `--native` compiles a real binary and so has no such policy, which is what
-- the diagnostic points at.
uncapableExternsMsg : String -> List String -> String
uncapableExternsMsg target names =
  "\{target}: `test \"…\"` declarations reach \{externWord names} \{joinCommas names}, which `medaka test` does not provide under the interpreter, so no test was run; run them natively with `medaka test --native \{target}`"

externWord : List String -> String
externWord [_] = "the extern"
externWord _ = "the externs"

joinCommas : List String -> String
joinCommas [] = ""
joinCommas [n] = "`\{n}`"
joinCommas (n :: rest) = "`\{n}`, " ++ joinCommas rest

-- The `running` line is part of the pinned `medaka test` output
-- (test/diff_compiler_fmt_test.mdk). It does not attribute a death: the rows
-- print after the whole phase has run, in the interpreter worker or the
-- compiled probe, and a panic is uncatchable by design, so the worker or probe
-- names the test that was running in that test's own errored row.
-- `--quiet` drops this line for every row: a row it keeps prints its location
-- and name on its own verdict line, which this line would only repeat.
printTestRunning : String -> Int -> String -> <IO> Unit
printTestRunning target line name =
  putStrLn "  running \{target}:\{intToString line}: \{name}"

-- Which rows of the human report print: every row, or (`--quiet`) every row but
-- a plain pass.  The three report printers (doctests, properties, `test "…"`
-- decls) take it; nothing else in the report depends on it.
public export data Report = EveryRow | OmitPlainPasses deriving (Eq, Debug)

-- What `--quiet` leaves of a doctest phase's rows: everything but a pass.
quietDoctestRows : Report ->
  List (Example, ExResult) ->
  List (Example, ExResult)
quietDoctestRows EveryRow rows = rows
quietDoctestRows OmitPlainPasses rows =
  filterList (row => not (isPassResult (snd row))) rows

isPassResult : ExResult -> Bool
isPassResult (Pass _ _) = True
isPassResult _ = False

-- A row that passed with no pin verdict attached.  A pin's verdict (held,
-- drained, changed) is information about the ledger, so it is never plain.
gradedTestPlainPass : GradedTest -> Bool
gradedTestPlainPass row =
  gradedTestPassed row && isNone (gradedTestPinDetail row)

gradedPropPlainPass : GradedProp -> Bool
gradedPropPlainPass row =
  gradedPropPassed row && isNone (gradedPropPinDetail row)

quietTestRows : Report -> List GradedTest -> List GradedTest
quietTestRows EveryRow rows = rows
quietTestRows OmitPlainPasses rows =
  filterList (row => not (gradedTestPlainPass row)) rows

quietPropRows : Report -> List GradedProp -> List GradedProp
quietPropRows EveryRow rows = rows
quietPropRows OmitPlainPasses rows =
  filterList (row => not (gradedPropPlainPass row)) rows

-- Prefixes every line of `msg` with the 7-space runner indent, not just the
-- first — a multi-line message (e.g. `expectNoFindings`'s `unlines`-joined
-- body) would otherwise read as outdented against the surrounding report.
indentVerdictMsg : String -> String
indentVerdictMsg msg = joinNl (map ("       " ++ _) (splitNl msg))

printTestVerdict : String ->
  Option (String, Int) ->
  Int ->
  String ->
  ExResult ->
  <IO> Unit
printTestVerdict target told line name result =
  let loc = "\{target}:\{intToString line}"
  match result
    Pass _ _ => putStrLn "  ok   \{loc}: \{name}"
    Fail msg _ _ =>
      putStrLn "  FAIL \{loc}: \{name}"
      putStrLn (indentVerdictMsg msg)
    Errored msg =>
      putStrLn "  FAIL \{loc}: \{name}"
      putStrLn (indentVerdictMsg (erroredText target told msg))

erroredText : String -> Option (String, Int) -> String -> String
erroredText target told msg = match toldLine told msg
  Some first => "the same error as \{target}:\{intToString first}, above"
  None => msg

-- ── the structured report: `--json` and `medaka mcp`'s medaka_test ───────────
-- The printing arm's run returned as data.  It loads, gates and runs a file
-- through the functions the printing arm uses, so the two cannot disagree on
-- what a file's rows are, only on how they are shown.  A file its gate refuses
-- returns that error and no rows.  The rows keep each raw result beside its pin
-- verdict; the status and the counts are read off the verdict.
--
-- Rows are under the engines the caller asks for.  An interpreter-only run cannot
-- see a miscompile, so a caller that asked for the interpreter presents its rows
-- as passing under eval, never as an unqualified pass.
--
-- Under `PropsOnly` the `test "…"` phase is not evaluated:
-- medaka_test passes it, because a panicking body would end the MCP server for a
-- result the tool does not report.
export
runTestGradedReport : TestOptions ->
  PreludeInputs ->
  TestTarget ->
  <IO> Result TestReportError GradedReport
runTestGradedReport options inputs target = do
  _ <- prepareTarget options.engines inputs.pnStdlibDir target.path
  pins <- mapErr TestSetupError (loadTargetPins target)
  reportPinned options inputs target pins

-- `runTestGradedReport` once the target's project profile is the selected one.
reportPinned : TestOptions ->
  PreludeInputs ->
  TestTarget ->
  TargetPins ->
  <IO> Result TestReportError GradedReport
reportPinned options inputs target pins =
  let prelude = testPrelude inputs
  let rule = gateRuleFor options.engines target
  -- A panic during a graded run names the target, as `driveSingle`/`driveMulti`
  -- do for the printing arm.
  currentEvalFile := target.path
  if hasUseDecls target.decls then
    reportMulti options prelude target rule pins
  else
    map
      (held => reportSingle options prelude target rule held pins)
      (singleFileGate prelude target rule)

-- The graded rows of one file that passed its gate.
public export data GradedReport = GradedReport {
  doctests : List (Engine, RunResult),
  props : List GradedProp,
  tests : List GradedTest,
  -- the file is exempt (`typecheckExempt`), and this path prints no notice
  typecheckSkipped : Bool,
}

-- The rows an envelope shows for [outcome]: none for a file refused before any
-- phase ran.
export
gradedRows : Result TestReportError GradedReport -> GradedReport
gradedRows outcome =
  resultOr
    GradedReport {
      doctests = [],
      props = [],
      tests = [],
      typecheckSkipped = False,
    }
    outcome

propNamesOf : List Decl -> List String
propNamesOf [] = []
propNamesOf ((DProp _ name _ _) :: rest) = name :: propNamesOf rest
propNamesOf (_ :: rest) = propNamesOf rest

testNamesOf : List Decl -> List String
testNamesOf [] = []
testNamesOf ((DTest _ name _) :: rest) = name :: testNamesOf rest
testNamesOf (_ :: rest) = testNamesOf rest

-- The import-bearing arm of `runTestGradedReport`: the SAME one load + one
-- elaboration + one gate `medaka test`'s printing arm uses (`driveMulti`), so
-- MCP and the CLI can never disagree about a module.
reportMulti : TestOptions ->
  TestPrelude ->
  TestTarget ->
  GateRule ->
  TargetPins ->
  <IO> Result TestReportError GradedReport
reportMulti options prelude target rule pins =
  let allExamples = targetExamples target.source
  let batch =
    doctestBatch target.decls (filterExamplesByName options.filter allExamples)
  let gated = prepareMulti MultiRequest {
    prelude = prelude,
    target = target,
    rule = rule,
    treeUse = treeUseOf options.engines target allExamples,
    batch = batch,
    stdlibTrees = FromSource,
    held = False,
  }
  map
    ((prepared, judged) =>
      let trees = phaseTrees options.engines target prepared
      let merged = multiNativeRuns options target pins trees judged
      armAbortReport options.engines
      let doctests = doctestReport options target (DtPair trees) merged judged
      let (props, tests) =
        laterPhaseRows options prelude target pins trees merged
      GradedReport {
        doctests = doctests,
        props = props,
        tests = tests,
        typecheckSkipped = rule == JudgeNames,
      })
    gated

-- The prelude-only arm: the prop and `test "…"` phases share one elaboration,
-- and neither it nor the doctest arm's flat tree is built for a module that
-- declares nothing for it to run.
reportSingle : TestOptions ->
  TestPrelude ->
  TestTarget ->
  GateRule ->
  Option ProgramTrees ->
  TargetPins ->
  <IO> GradedReport
reportSingle options prelude target rule held pins =
  let examples =
    filterExamplesByName options.filter (targetExamples target.source)
  let (batch, examplesProgram) = singleExamplesResolved prelude target examples
  let elaborate = _ => singlePhaseTrees options.engines prelude target held
  let (early, merged) = singleNativeRuns options target pins elaborate batch
  armAbortReport options.engines
  let doctests = singleDoctestPhase (_ =>
    doctestReport
      options
      target
      (DtSingle prelude target examplesProgram)
      merged
      batch)
  let (props, tests) =
    if runsLaterPhases options target then
      let trees = match early
        Some elaborated => elaborated
        None => elaborate ()
      laterPhaseRows options prelude target pins trees merged
    else
      ([], [])
  GradedReport {
    doctests = doctests,
    props = props,
    tests = tests,
    typecheckSkipped = rule == JudgeNames,
  }

-- The doctest phase as data: what each requested engine made of [batch], and
-- nothing printed.  A file with no doctests yields an empty result for every
-- engine.
doctestReport : TestOptions ->
  TestTarget ->
  DoctestTrees ->
  Option NativeArmResults ->
  DoctestBatch ->
  <IO> List (Engine, RunResult)
doctestReport options target trees merged batch = map resultOf options.engines
  where
    resultOf engine = match batch.examples
      [] => (engine, RunResult 0 0 0 0 [])
      _ => (engine, runChosenOn engine target trees merged batch)

-- Prop phase as pure data: same single-file/multi-module split as the human
-- path, with raw engine outcomes graded only after both engines complete.
-- The raw runner stays ledger-agnostic. A command report builds this index once
-- for its selected file, derives per-engine requests (including a pin's replay
-- seed/case count), then grades the raw rows separately.
propsReportPinned : TestOptions ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  EngineRows ->
  <IO> List PropResult
propsReportPinned options target pins trees rows
  | not (hasProps target.decls) = []
  | otherwise = match trees
    Err _ => []
    Ok program => nativePropRowsOr options.engines rows.merged (_ =>
      propsReportEngines options target pins program rows.worker)

-- One compiled engine's properties, run on [leaf].  Bridges are elaborated only
-- for a file with a custom `Arbitrary` parameter.  The plan that finds them is
-- made from the interpreter's requests: a pin can give each engine its own seed
-- and case count, so these are not the requests the engine runs.
compiledPropRows : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  NativePropLeaf ->
  ProgramTrees ->
  <IO> List PropResult
compiledPropRows options target pins engine leaf trees =
  let requests = propRequestsFor options target pins engine
  let structural =
    _ => leaf target.path target.source (planModules trees) requests
  match planProps target trees (propRequestsFor options target pins EngInterp)
    Err _ => structural ()
    Ok (planEnv, planned) =>
      let plans = preparedPlans planned
      match customPlansReachable planEnv plans
        [] => structural ()
        _ =>
          validateHelperPlans
              planEnv
              (helperElabDiags trees.written)
              trees.written
              plans
            |> bridgedPropRows engine leaf target requests

-- The parent keeps the native engine in-process, but isolates every interpreter
-- property batch. A language panic cannot cross this process boundary, so native
-- results still arrive after a panicking generator, shrinker, or property body.
propsReportEngines : TestOptions ->
  TestTarget ->
  TargetPins ->
  ProgramTrees ->
  EvalWorkerRows ->
  <IO> List PropResult
propsReportEngines options target pins trees worker = flatMap rowsOf options.engines
  where
    rowsOf engine = match probeBackendOf engine
      None => workerPropRows worker
      Some backend =>
        let leaf = runNativePlannedPropRequests backend
        compiledPropRows options target pins engine leaf trees

-- The evaluator child runs every selected law and `test` of a file in one
-- process, so refs and memoized globals stay shared between them. A panic
-- aborts the process: the rows it finished stand, the first request without one
-- takes the abort detail, and the rest run in a fresh child with a fresh root
-- environment. The worker is the binary the user ran when this process is the
-- `medaka test` CLI (the one caller that adopts a run seed, `initTestSeed`), so
-- its verdicts are that binary's own. A frozen test entry that calls this
-- shared library is not the CLI: its worker is the CLI beside the caller's
-- stdlib root. Either way the worker reads that same stdlib root, which
-- `superviseEvalWorker` hands it as MEDAKA_ROOT; the environment never names
-- the worker.
propWorkerCli : String -> <IO> String
propWorkerCli stdlibDir = match !testSeedRef
  Some _ => executablePath ()
  None => joinPath (dirOf stdlibDir) "medaka"

-- What the interpreter worker answered for one file is an `EvalWorkerRows`. The
-- run asks once, at the first phase it reaches, and every phase reads it.
workerPropRows : EvalWorkerRows -> List PropResult
workerPropRows (EvalWorkerRows props _) = props

workerTestRows : EvalWorkerRows -> List (String, Int, ExResult)
workerTestRows (EvalWorkerRows _ tests) = tests

appendWorkerRows : EvalWorkerRows -> EvalWorkerRows -> EvalWorkerRows
appendWorkerRows (EvalWorkerRows props tests) (EvalWorkerRows moreProps moreTests) =
  EvalWorkerRows (props ++ moreProps) (tests ++ moreTests)

-- Which phases run after the doctests: a report that carries no `test` decls
-- asks for the properties alone, and then no `test` body is evaluated.
public export data PhaseScope = PropsAndTests | PropsOnly deriving (Eq)

-- What the caller asked one run of a file to do: the engines to run it under,
-- the cases each property draws, the substring `--filter` keeps names by, and
-- the phases to run.
public export data TestOptions = TestOptions {
  engines : List Engine,
  cases : Int,
  filter : Option String,
  phases : PhaseScope,
}

-- The worker's rows for a file under [engines], or none when no interpreter
-- engine runs, the trees are unavailable, or nothing was selected.
evalWorkerFor : TestOptions ->
  TestPrelude ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  <IO> EvalWorkerRows
evalWorkerFor _ _ _ _ (Err _) = EvalWorkerRows [] []
evalWorkerFor options prelude target pins (Ok trees)
  | not (hasInterpEngine options.engines) = EvalWorkerRows [] []
  | otherwise =
    let stdlibDir = prelude.inputs.pnStdlibDir
    let props = propRequestsFor options target pins EngInterp
    let tests = match options.phases
      PropsAndTests => rootTestsOf options.filter target trees.modules
      PropsOnly => []
    superviseEvalWorker
      (propWorkerCli stdlibDir)
      (dirOf stdlibDir)
      target.path
      options.filter
      (evalWorkerRequests props tests)

-- The properties first, then each test by its position among [tests].
evalWorkerRequests : List PropRequest ->
  List (String, Int, Expr) ->
  List EvalWorkerRequest
evalWorkerRequests props tests =
  map EvalPropRequest props
    ++ map
      (indexedTest => match indexedTest
        (index, (name, line, _)) => EvalTestRequest index name line)
      (indexed tests)

-- [root] is the parent's install root: the worker reads its stdlib from there,
-- whichever binary [medaka] is. When a child's requests hold a `test`, what the
-- worker wrote to stderr reaches this process's stderr, so a body's own stderr
-- output is not lost and the panic that killed the worker is on that stream
-- too. A properties-only worker stays quiet, as the property child always was.
superviseEvalWorker : String ->
  String ->
  String ->
  Option String ->
  List EvalWorkerRequest ->
  <IO> EvalWorkerRows
superviseEvalWorker medaka root target filterOpt requests0 = run requests0
  where
    run [] = EvalWorkerRows [] []
    run requests =
      let argv =
        ["test", "--eval-worker"] ++ workerPositionals target filterOpt requests
      match runUnderSeed (["MEDAKA_ROOT=\{root}", medaka] ++ argv)
        Err message =>
          workerRuntimeRequestRows
            requests
            "could not start interpreter property worker: \{message}"
            "could not start interpreter test worker: \{message}"
        Ok (code, stdout, workerErr) =>
          let stderr = forwardStageLines workerErr
          if any isTestRequest requests then ePutStr stderr
          let propDetail =
            workerAbortDetail
              "interpreter property worker batch aborted"
              code
              stderr
          let testDetail =
            workerAbortDetail "interpreter test worker aborted" code stderr
          match takeEvalPropBootstrap stdout
            Err message =>
              if code == 0 then
                workerProtocolRows requests message
              else
                workerRuntimeRequestRows requests propDetail testDetail
            Ok (nonce, transcript) =>
              if code == 0 then
                let decoded = decodeEvalPropRows nonce requests transcript
                match decoded
                  Ok rows => rows
                  Err message => workerProtocolRows requests message
              else
                let (decided, later) =
                  attributeEvalAbort
                    requests
                    propDetail
                    testDetail
                    (decodeEvalPropPrefix nonce requests transcript)
                appendWorkerRows decided (run later)

-- [finished] is what the aborted child printed before it died, None when it
-- never prepared. The first request after the finished rows ran when the child
-- died; the ones behind it never started and run again. Returns the rows
-- decided now, and the requests to run again.
attributeEvalAbort : List EvalWorkerRequest ->
  String ->
  String ->
  Option EvalWorkerRows ->
  (EvalWorkerRows, List EvalWorkerRequest)
attributeEvalAbort requests propDetail testDetail None =
  (workerRuntimeRequestRows requests propDetail testDetail, [])
attributeEvalAbort requests propDetail testDetail (Some (finished@(EvalWorkerRows props tests))) =
  match drop (length props + length tests) requests
    [] => (workerRuntimeRequestRows requests propDetail testDetail, [])
    culprit :: later => (
      appendWorkerRows
        finished
        (workerRuntimeRequestRows
          [culprit]
          propDetail
          "\{testDetail}; the abort happened while this test was running"),
      later,
    )

-- [summary] says what aborted; the detail quotes the panic's own line from the
-- worker's stderr, and without one the first non-empty line (`abortLine`).
workerAbortDetail : String -> Int -> String -> String
workerAbortDetail summary code stderr =
  let quoted = abortLine (splitNl stderr)
  "\{summary} (exit \{intToString code})"
    ++ (if quoted == "" then "" else " — \{quoted}")

-- The target, the filter, the property count, then each request's fields: the
-- properties as name, seed, cases and the tests as index, name, line, each a
-- JSON string.
workerPositionals : String ->
  Option String ->
  List EvalWorkerRequest ->
  List String
workerPositionals target filterOpt requests =
  target
    :: render (optionOr JNull (map JString filterOpt))
    :: render (JString (intToString (length (workerPropRequests requests))))
    :: workerRequestPositionals requests

workerRequestPositionals : List EvalWorkerRequest -> List String
workerRequestPositionals [] = []
workerRequestPositionals ((EvalPropRequest (PropRequest name seed cases)) :: rest) =
  render (JString name)
    :: render (JString (intToString seed))
    :: render (JString (intToString cases))
    :: workerRequestPositionals rest
workerRequestPositionals ((EvalTestRequest index name line) :: rest) =
  render (JString (intToString index))
    :: render (JString name)
    :: render (JString (intToString line))
    :: workerRequestPositionals rest

workerPropRequests : List EvalWorkerRequest -> List PropRequest
workerPropRequests = filterMap (request => match request
  EvalPropRequest propRequest => Some propRequest
  _ => None)

isTestRequest : EvalWorkerRequest -> Bool
isTestRequest (EvalTestRequest _ _ _) = True
isTestRequest _ = False

-- Each requested test as an errored row carrying [message].
erroredTestRows : List EvalWorkerRequest ->
  String ->
  List (String, Int, ExResult)
erroredTestRows requests message =
  filterMap
    (request => match request
      EvalTestRequest _ name line => Some (name, line, Errored message)
      _ => None)
    requests

-- A property worker's runtime-error rows.
workerRuntimeRows : List PropRequest -> String -> List PropResult
workerRuntimeRows [] _ = []
workerRuntimeRows ((PropRequest name seed cases) :: rest) message =
  PropResult
      "eval"
      name
      PropErroredResult
      (Some PropRuntimeError)
      message
      seed
      cases
    :: workerRuntimeRows rest message

-- Every request errored: a property with [propDetail] as a runtime error, a
-- test with [testDetail].
workerRuntimeRequestRows : List EvalWorkerRequest ->
  String ->
  String ->
  EvalWorkerRows
workerRuntimeRequestRows requests propDetail testDetail =
  EvalWorkerRows
    (workerRuntimeRows (workerPropRequests requests) propDetail)
    (erroredTestRows requests testDetail)

-- Every request errored with [message] as a protocol error.
workerProtocolRows : List EvalWorkerRequest -> String -> EvalWorkerRows
workerProtocolRows requests message =
  EvalWorkerRows
    (map (helperProtocolResult "eval" message) (workerPropRequests requests))
    (erroredTestRows requests message)

-- The internal worker reuses the normal loading, elaboration, helper injection,
-- and actual-root-environment paths. It runs the property requests, then the
-- `test` requests, and no doctests: this child exists to contain the panics of
-- property and test evaluation.
export
runEvalWorker : String -> Option String -> List EvalWorkerRequest -> <IO> Unit
runEvalWorker target filterOpt requests =
  let nonce = startEvalPropWorker ()
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let stdlibDir = joinPath root "stdlib"
  match readPreludeSources stdlibDir
    Err message => evalWorkerDie "could not read the prelude: \{message}"
    Ok inputs => match readSource target
      Err message => evalWorkerDie "could not read worker target: \{message}"
      Ok source => match parseTargetResult source
        Err _ => evalWorkerDie "could not parse worker target"
        Ok _ =>
          let parsed = parsedTarget stdlibDir target source
          runEvalWorkerSource parsed nonce filterOpt requests inputs

evalWorkerDie : String -> <IO> Unit
evalWorkerDie message = do
  let _ = ePutStrLn "medaka test --eval-worker: \{message}"
  stageExit 1

runEvalWorkerSource : TestTarget ->
  String ->
  Option String ->
  List EvalWorkerRequest ->
  PreludeInputs ->
  <IO> Unit
runEvalWorkerSource target nonce filterOpt requests inputs =
  holdTestPrelude False inputs
  let prelude = testPrelude inputs
  let rule = gateRuleFor [EngInterp] target
  currentEvalFile := target.path
  if hasUseDecls target.decls then
    let prepared = prepareMulti MultiRequest {
      prelude = prelude,
      target = target,
      rule = rule,
      treeUse = TreesAsWritten,
      batch = DoctestBatch { examples = [], bindings = [] },
      stdlibTrees = FromSource,
      held = False,
    }
    match prepared
      Err err => evalWorkerDie (gateRefusal rule target err)
      Ok (work, _) =>
        runEvalRequestRows nonce (work ()) None target filterOpt requests
        emitEvalPropEnd nonce
  else
    -- No gate here: the parent refused an ill-typed target before spawning
    -- this worker (`driveAll`).
    let (trees, diags) = prepareSingle prelude target
    runEvalRequestRows nonce (Ok trees) (Some diags) target filterOpt requests
    emitEvalPropEnd nonce

emitWorkerRuntimeRows : String -> List PropRequest -> String -> <IO> Unit
emitWorkerRuntimeRows nonce requests detail =
  emitEvalPropRows nonce (workerRuntimeRows requests detail)

emitPlanErrorRows : String -> PlanError -> List PropRequest -> <IO> Unit
emitPlanErrorRows nonce err requests =
  emitEvalPropRows
    nonce
    (preparedResults (map (preparedPlanError "eval" err) requests))

-- `held` is the diagnostics of the elaboration that built the pair, when that
-- elaboration had the input a helper baseline needs (`helperElabDiags`); None
-- makes helper validation drive its own baseline. Every row reaches stdout
-- through [nonce]'s framing, one at a time as it is known.
runEvalRequestRows : String ->
  Result String ProgramTrees ->
  Option (List (String, TcDiag)) ->
  TestTarget ->
  Option String ->
  List EvalWorkerRequest ->
  <IO> Unit
runEvalRequestRows nonce pair held target filterOpt requests =
  let props = workerPropRequests requests
  if isNonEmptyL props then runEvalPropRows nonce pair held target props
  if any isTestRequest requests then
    runEvalTestRows nonce pair target filterOpt requests

runEvalPropRows : String ->
  Result String ProgramTrees ->
  Option (List (String, TcDiag)) ->
  TestTarget ->
  List PropRequest ->
  <IO> Unit
runEvalPropRows nonce (Err message) _ _ requests =
  emitWorkerRuntimeRows
    nonce
    requests
    "interpreter property worker could not prepare properties: \{message}"
runEvalPropRows nonce (Ok trees) held target requests =
  match planProps target trees requests
    Err err => emitPlanErrorRows nonce err requests
    Ok (planEnv, rows) =>
      let plans = preparedPlans rows
      match customPlansReachable planEnv plans
        [] => runEvalPreparedRows nonce planEnv [] rows target trees
        _ =>
          let baseline = match held
            Some diags => diags
            None => helperElabDiags trees.written
          validateHelperPlans planEnv baseline trees.written plans
            |> runValidatedEvalRequests nonce target requests

-- The rows whose bridge did not elaborate report that; the rest run over the
-- graph [validation] elaborated.
runValidatedEvalRequests : String ->
  TestTarget ->
  List PropRequest ->
  HelperValidation ->
  <IO> Unit
runValidatedEvalRequests nonce target requests validation =
  match planProps target validation.trees requests
    Err err => emitPlanErrorRows nonce err requests
    Ok (planEnv, planned) =>
      let rows = rejectUnbridged planEnv "eval" validation planned
      runEvalPreparedRows
        nonce
        planEnv
        validation.helpers
        rows
        target
        validation.trees

-- The marker goes out once the root environment exists and before the first
-- law runs; each row follows as its law finishes.
runEvalPreparedRows : String ->
  PlanEnv ->
  List PropHelper ->
  List PreparedPropRequest ->
  TestTarget ->
  ProgramTrees ->
  <IO> Unit
runEvalPreparedRows nonce env helpers rows target trees = withRootEvalEnv
  trees
  (evalEnv =>
    emitEvalPropPrepared nonce
    streamPreparedPropRequests
      env
      helpers
      rows
      (propLineTests target.source)
      evalEnv
      (programDecls trees)
      (emitEvalPropRow nonce))

-- [consume] over the root environment of [trees], inside the bracket of the
-- facts of the elaboration that produced them.
withRootEvalEnv : ProgramTrees -> (EvalEnv (Value <IO>) -> <IO> a) -> <IO> a
withRootEvalEnv trees consume =
  consume
    (evalModulesRootEvalEnvFacts
      trees.facts
      (testCapableExterns ())
      trees.core
      trees.modules)

-- The elaborated core and every elaborated module as one list.
programDecls : ProgramTrees -> List Decl
programDecls trees = trees.core ++ flatMap snd trees.modules

-- The `test` requests of the mixed [requests] list, which also holds the
-- properties before them; a row's tag is its request's position in the list.
-- The marker is already out when a property request ran first. The capability
-- refusal is the parent's own (`uncapableExternsEnv`), decided over the whole
-- file's selected tests before any body runs. Each row goes out the moment its
-- body finishes. A request whose index, name or line disagrees with the
-- worker's own selection gets an error row and runs nothing.
--
-- The program's random stream restarts from the run's seed before the first
-- body, so a test draws what it draws in a run without properties or a filter
-- (`seedTestDraws`). A worker started after a culprit restarts it too: the
-- compiler cannot read the stream's state, so the tests after a culprit draw
-- from the seed again, not from where the culprit left it.
runEvalTestRows : String ->
  Result String ProgramTrees ->
  TestTarget ->
  Option String ->
  List EvalWorkerRequest ->
  <IO> Unit
runEvalTestRows nonce (Err message) _ _ requests =
  if markerOut requests then () else emitEvalPropPrepared nonce
  emitTestRequestErrors
    nonce
    "interpreter test worker could not prepare tests: \{message}"
    requests
runEvalTestRows nonce (Ok trees) target filterOpt requests = withRootEvalEnv
  trees
  (evalEnv =>
    if markerOut requests then () else emitEvalPropPrepared nonce
    seedTestDraws ()
    let tests = rootTestsOf filterOpt target trees.modules
    let refused =
      uncapableExternsEnv
        (trees.written.runtime ++ programDecls trees)
        evalEnv
        tests
    match refused
      [] => runRequestedTests nonce evalEnv tests requests
      names =>
        emitTestRequestErrors
          nonce
          (uncapableExternsMsg target.path names)
          requests)

-- True when a property request ran first, so the `prepared` marker is out.
markerOut : List EvalWorkerRequest -> Bool
markerOut requests = isNonEmptyL (workerPropRequests requests)

-- The run's seed is the worker's MEDAKA_SEED (`runUnderSeed`).
seedTestDraws : Unit -> <IO> Unit
seedTestDraws _ = match flatMap Int.parse (getEnv "MEDAKA_SEED")
  Some seed => seedRunRng seed
  None => ()

runRequestedTests : String ->
  EvalEnv (Value <IO>) ->
  List (String, Int, Expr) ->
  List EvalWorkerRequest ->
  <IO> Unit
runRequestedTests nonce env tests requests0 = go 0 requests0
  where
    go _ [] = ()
    go tag ((EvalPropRequest _) :: rest) = go (tag + 1) rest
    go tag ((EvalTestRequest index name line) :: rest) =
      match drop index tests
        (selectedName, selectedLine, body) :: _ if selectedName == name
          && selectedLine == line =>
          resetOutput ()
          let result = runOneTestEnv env body
          emitEvalTestRow
            nonce
            tag
            name
            line
            (withPrinted (readOutput ()) "" result)
        _ =>
          emitEvalTestRow
            nonce
            tag
            name
            line
            (Errored
              "interpreter test worker selected different tests than its parent: no test \{debug name} at index \{intToString index}, line \{intToString line}")
      go (tag + 1) rest

emitTestRequestErrors : String -> String -> List EvalWorkerRequest -> <IO> Unit
emitTestRequestErrors nonce message requests0 = go 0 requests0
  where
    go _ [] = ()
    go tag ((EvalPropRequest _) :: rest) = go (tag + 1) rest
    go tag ((EvalTestRequest _ name line) :: rest) =
      emitEvalTestRow nonce tag name line (Errored message)
      go (tag + 1) rest

preparedPlans : List PreparedPropRequest -> List GenPlan
preparedPlans rows = preparedPlansGo rows []

preparedPlansGo : List PreparedPropRequest -> List GenPlan -> List GenPlan
preparedPlansGo [] acc = reverseL acc
preparedPlansGo ((PreparedRun _ _ plans) :: rest) acc =
  preparedPlansGo rest (prependPlans plans acc)
preparedPlansGo (_ :: rest) acc = preparedPlansGo rest acc

prependPlans : List GenPlan -> List GenPlan -> List GenPlan
prependPlans [] acc = acc
prependPlans (plan :: rest) acc = prependPlans rest (plan :: acc)

-- Elaborates [written] with the bridges [plans] need, dropping the plans of
-- each bridge the typechecker rejects until the rest elaborate.  Baseline
-- diagnostics are keyed by their complete typecheck goal.  A helper pass is
-- allowed to add only diagnostics located in a synthetic helper body.
-- [baseline] is the program's own elaboration diagnostics, as
-- `helperElabDiags` computes them.
validateHelperPlans : PlanEnv ->
  List (String, TcDiag) ->
  WrittenProgram ->
  List GenPlan ->
  HelperValidation
validateHelperPlans planEnv baseline written plans0 = go plans0 omEmpty
  where
    known = helperDiagIndex baseline
    withoutHelpers rejected fault = HelperValidation {
      trees = fst (helperElaboration written []),
      helpers = [],
      rejected = rejected,
      fault = fault,
    }
    go plans rejected =
      let (PropHelpers helpers decls) = propHelpersForPlans planEnv plans
      match helpers
        [] => withoutHelpers rejected None
        _ =>
          let (trees, diags) = helperElaboration written decls
          let delta = helperDiagDelta known diags
          let helperFiles = helperFileIndex helpers 0 omEmpty
          let (bad, unexpected) =
            helperDiagFailures helperFiles delta omEmpty False
          if isEmpty (omKeys bad) then
            if unexpected then
              withoutHelpers
                rejected
                (Some
                  "property helper elaboration produced an unattributed diagnostic")
            else
              HelperValidation {
                trees = trees,
                helpers = helpers,
                rejected = rejected,
                fault = None,
              }
          else
            let merged = mergeHelperFailures rejected bad
            go (filterHelperPlans planEnv merged plans) merged

-- One drive over [program] with [decls] injected into its last module: the
-- trees with their facts, and the diagnostics of the same elaboration.
helperElaboration : WrittenProgram ->
  List Decl ->
  (ProgramTrees, List (String, TcDiag))
helperElaboration program decls =
  let written = { program | modules = injectIntoLast decls program.modules }
  let ((core, modules), facts, diags) =
    elaborateModulesMangled
      (resolveGraph (openWalk written.runtime written.core) written.modules)
  (ProgramTrees { written, core, modules, facts }, diags)

-- The program's own elaboration diagnostics: the baseline a helper pass is
-- measured against.  A diagnostics-only drive, so it restores the evidence
-- table the trees evaluated after it were elaborated under.
helperElabDiags : WrittenProgram -> List (String, TcDiag)
helperElabDiags program =
  let elab =
    elaborateModules
      (testDriveInputs [] program.core)
      (resolveGraph (openWalk program.runtime program.core) program.modules)
  elab.erResidual ++ perModuleErrors elab.erPerModule []

perModuleErrors : List (String, (List TcDiag, List TcDiag)) ->
  List (String, TcDiag) ->
  List (String, TcDiag)
perModuleErrors [] acc = acc
perModuleErrors ((mid, (errors, _)) :: rest) acc =
  perModuleErrors rest (prependTcRows mid errors acc)

prependTcRows : String ->
  List TcDiag ->
  List (String, TcDiag) ->
  List (String, TcDiag)
prependTcRows _ [] acc = acc
prependTcRows mid (diag :: rest) acc =
  prependTcRows mid rest ((mid, diag) :: acc)

helperDiagIndex : List (String, TcDiag) -> OrdMap Unit
helperDiagIndex [] = omEmpty
helperDiagIndex (diag :: rest) =
  omInsert (tcDiagGoalKey diag) () (helperDiagIndex rest)

helperDiagDelta : OrdMap Unit -> List (String, TcDiag) -> List (String, TcDiag)
helperDiagDelta _ [] = []
helperDiagDelta baseline (diag :: rest)
  | omHasKey (tcDiagGoalKey diag) baseline = helperDiagDelta baseline rest
  | otherwise = diag :: helperDiagDelta baseline rest

helperFileIndex : List PropHelper -> Int -> OrdMap String -> OrdMap String
helperFileIndex [] _ acc = acc
helperFileIndex ((PropHelper word _ _) :: rest) i acc =
  helperFileIndex
    rest
    (i + 1)
    (omInsert "<property-helper:\{intToString i}>" word acc)

helperDiagFailures : OrdMap String ->
  List (String, TcDiag) ->
  OrdMap String ->
  Bool ->
  (OrdMap String, Bool)
helperDiagFailures _ [] bad unexpected = (bad, unexpected)
helperDiagFailures files ((_, TcDiag _ _ loc message _ _) :: rest) bad unexpected =
  match loc
    Some (Loc file _ _ _ _) => match omLookup file files
      Some word =>
        helperDiagFailures files rest (omInsert word message bad) unexpected
      None => helperDiagFailures files rest bad True
    None => helperDiagFailures files rest bad True

mergeHelperFailures : OrdMap String -> OrdMap String -> OrdMap String
mergeHelperFailures prior next = mergeHelperFailureKeys (omKeys next) prior next

mergeHelperFailureKeys : List String ->
  OrdMap String ->
  OrdMap String ->
  OrdMap String
mergeHelperFailureKeys [] acc _ = acc
mergeHelperFailureKeys (word :: rest) acc next = match omLookup word next
  None => mergeHelperFailureKeys rest acc next
  Some message => mergeHelperFailureKeys rest (omInsert word message acc) next

filterHelperPlans : PlanEnv -> OrdMap String -> List GenPlan -> List GenPlan
filterHelperPlans env rejected =
  filterList (planHasNoRejectedCarrier env rejected)

planHasNoRejectedCarrier : PlanEnv -> OrdMap String -> GenPlan -> Bool
planHasNoRejectedCarrier env rejected plan =
  not (anyList (customRejected rejected) (customPlansReachable env [plan]))

plansHaveNoRejectedCarrier : PlanEnv -> OrdMap String -> List GenPlan -> Bool
plansHaveNoRejectedCarrier env rejected plans =
  not (anyList (customRejected rejected) (customPlansReachable env plans))

customRejected : OrdMap String -> CustomPlan -> Bool
customRejected rejected (CustomPlan _ _ word) = omHasKey word rejected

-- One compiled engine's properties over the graph [validation] elaborated.  A
-- row whose bridge did not elaborate reports that; the rest run on [leaf].
bridgedPropRows : Engine ->
  NativePropLeaf ->
  TestTarget ->
  List PropRequest ->
  HelperValidation ->
  <IO> List PropResult
bridgedPropRows engine leaf target requests validation =
  let label = engineName engine
  match planProps target validation.trees requests
    Err err => preparedResults (map (preparedPlanError label err) requests)
    Ok (env, planned) =>
      runPreparedNativeRows
        label
        leaf
        (rejectUnbridged env label validation planned)
        target
        (planModules validation.trees)

-- Marks the rows whose bridge did not elaborate.  When elaborating the bridges
-- changed a diagnostic outside their own source, no bridge is trusted: every row
-- that needs one is a protocol error, and the structural rows run against the
-- original graph.
rejectUnbridged : PlanEnv ->
  String ->
  HelperValidation ->
  List PreparedPropRequest ->
  List PreparedPropRequest
rejectUnbridged env label validation rows = match validation.fault
  Some message => rejectPreparedProtocolCustom env label message rows
  None => rejectPreparedHelpers env label validation.rejected rows

runPreparedNativeRows : String ->
  NativePropLeaf ->
  List PreparedPropRequest ->
  TestTarget ->
  List PlanModule ->
  <IO> List PropResult
runPreparedNativeRows engine leaf rows target modules =
  mergeNativePreparedRows
    engine
    rows
    (leaf target.path target.source modules (preparedRequests rows))

preparedRequests : List PreparedPropRequest -> List PropRequest
preparedRequests [] = []
preparedRequests ((PreparedRun request _ _) :: rest) =
  request :: preparedRequests rest
preparedRequests (_ :: rest) = preparedRequests rest

preparedResults : List PreparedPropRequest -> List PropResult
preparedResults [] = []
preparedResults ((PreparedResult result) :: rest) =
  result :: preparedResults rest
preparedResults (_ :: rest) = preparedResults rest

mergeNativePreparedRows : String ->
  List PreparedPropRequest ->
  List PropResult ->
  List PropResult
mergeNativePreparedRows _ [] [] = []
mergeNativePreparedRows engine [] (_ :: _) =
  [unexpectedNativeProtocolResult engine]
mergeNativePreparedRows engine ((PreparedResult result) :: rest) native =
  propResultForEngine engine result
    :: mergeNativePreparedRows engine rest native
mergeNativePreparedRows engine ((PreparedRun request _ _) :: rest) [] =
  nativeProtocolResult engine request :: mergeNativePreparedRows engine rest []
mergeNativePreparedRows engine ((PreparedRun _ _ _) :: rest) (native :: nativeRest) =
  native :: mergeNativePreparedRows engine rest nativeRest

preparedPlanError : String -> PlanError -> PropRequest -> PreparedPropRequest
preparedPlanError engine err (PropRequest name seed cases) =
  PreparedResult
    (PropResult
      engine
      name
      PropErroredResult
      (Some PropCapabilityError)
      (planErrorText err)
      seed
      cases)

rejectPreparedHelpers : PlanEnv ->
  String ->
  OrdMap String ->
  List PreparedPropRequest ->
  List PreparedPropRequest
rejectPreparedHelpers env engine rejected requests = go requests
  where
    go [] = []
    go ((row@(PreparedResult _)) :: rest) = row :: go rest
    go ((row@(PreparedRun request _ plans)) :: rest) =
      let next = go rest
      if plansHaveNoRejectedCarrier env rejected plans then
        row :: next
      else
        PreparedResult
            (helperCapabilityResult env engine request rejected plans)
          :: next

rejectPreparedProtocolCustom : PlanEnv ->
  String ->
  String ->
  List PreparedPropRequest ->
  List PreparedPropRequest
rejectPreparedProtocolCustom env engine message requests = go requests
  where
    go [] = []
    go ((row@(PreparedResult _)) :: rest) = row :: go rest
    go ((row@(PreparedRun request _ plans)) :: rest) =
      let next = go rest
      match customPlansReachable env plans
        [] => row :: next
        _ =>
          PreparedResult (helperProtocolResult engine message request) :: next

helperProtocolResult : String -> String -> PropRequest -> PropResult
helperProtocolResult engine message (PropRequest name seed cases) =
  PropResult
    engine
    name
    PropErroredResult
    (Some PropProtocolError)
    message
    seed
    cases

helperCapabilityResult : PlanEnv ->
  String ->
  PropRequest ->
  OrdMap String ->
  List GenPlan ->
  PropResult
helperCapabilityResult env engine (PropRequest name seed cases) rejected plans =
  match firstRejectedCarrier rejected (customPlansReachable env plans)
    Some (CustomPlan _ carrier word) =>
      let detail =
        optionOr "typed helper could not be elaborated" (omLookup word rejected)
      let err =
        PlanError name "$property-helper" carrier PEUnusableArbitrary detail
      PropResult
        engine
        name
        PropErroredResult
        (Some PropCapabilityError)
        (planErrorText err)
        seed
        cases
    None =>
      PropResult
        engine
        name
        PropErroredResult
        (Some PropProtocolError)
        "property helper rejection lost its carrier"
        seed
        cases

firstRejectedCarrier : OrdMap String -> List CustomPlan -> Option CustomPlan
firstRejectedCarrier _ [] = None
firstRejectedCarrier rejected ((custom@(CustomPlan _ _ word)) :: rest)
  | omHasKey word rejected = Some custom
  | otherwise = firstRejectedCarrier rejected rest

nativeProtocolResult : String -> PropRequest -> PropResult
nativeProtocolResult engine (PropRequest name seed cases) =
  PropResult
    engine
    name
    PropErroredResult
    (Some PropProtocolError)
    "\{engine} property runner returned no selected result"
    seed
    cases

unexpectedNativeProtocolResult : String -> PropResult
unexpectedNativeProtocolResult engine =
  PropResult
    engine
    "<\{engine} property runner>"
    PropErroredResult
    (Some PropProtocolError)
    "\{engine} property runner returned an unexpected selected result"
    0
    0

propResultForEngine : String -> PropResult -> PropResult
propResultForEngine engine (PropResult _ name status kind detail seed cases) =
  PropResult engine name status kind detail seed cases

-- The loader and elaborator produce these graphs in the same dependency-first
-- order. Keep the source declarations beside their elaborated counterparts so
-- native property planning retains spelling while it keys semantics by the
-- resolved declarations; do not reconstruct names from mangled runtime tags.
planModules : ProgramTrees -> List PlanModule
planModules trees =
  PlanModule "core" trees.written.core trees.core
    :: planModulesGo trees.written.modules trees.modules

planModulesGo : List (String, List Decl) ->
  List (String, List Decl) ->
  List PlanModule
planModulesGo [] [] = []
planModulesGo ((_rawId, rawDecls) :: rawRest) ((runtimeId, runtimeDecls) :: runtimeRest) =
  PlanModule runtimeId rawDecls runtimeDecls
    :: planModulesGo rawRest runtimeRest
planModulesGo _ _ = []

rootPlanModuleId : List (String, List Decl) -> String -> String
rootPlanModuleId [] fallback = fallback
rootPlanModuleId [(moduleId, _)] _ = moduleId
rootPlanModuleId (_ :: rest) fallback = rootPlanModuleId rest fallback

propRequestsFor : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  List PropRequest
propRequestsFor options target pins engine =
  propRequestsForGo
    pins
    (engineName engine)
    (propSeedValue ())
    options.cases
    (filterPropsByName options.filter (filterProps target.decls))

propRequestsForGo : TargetPins ->
  String ->
  Int ->
  Int ->
  List Decl ->
  List PropRequest
propRequestsForGo pins engine seed cases xs0 = go xs0
  where
    go [] = []
    go ((DProp _ name _ _) :: rest) =
      let request = match targetPin pins PropPin name engine
        Some pin => PropRequest name (pinSeedOr seed pin) (pinCasesOr cases pin)
        None => PropRequest name seed cases
      request :: go rest
    go (_ :: rest) = go rest

pinSeedOr : Int -> TestPin -> Int
pinSeedOr fallback pin = optionOr fallback pin.pinSeed

pinCasesOr : Int -> TestPin -> Int
pinCasesOr fallback pin = optionOr fallback pin.pinCases

-- ── test-decl phase as pure data (#2295 (d)) ────────────────────────────────
-- One row per `test "…"` decl, which both the printing phase and `medaka test
-- --json` read, so the two report the same counts.
--
-- Each result carries the `Engine` that produced it, so `--json` can tag it.  Under `--engines eval,native` a file's tests appear once per engine —
-- the same test judged twice is two results, not one, because that is exactly
-- the disagreement a second engine exists to expose.
testDeclsReportPinned : TestOptions ->
  TestTarget ->
  TargetPins ->
  EngineRows ->
  <IO> List (Engine, String, Int, ExResult)
testDeclsReportPinned options target pins rows
  | not (runsTests options target) = []
  | otherwise = flatMap rowsOf options.engines
  where
    rowsOf engine =
      map
        (tagWithEngine engine)
        (testDeclsReportOn options target pins engine rows)

tagWithEngine : Engine ->
  (String, Int, ExResult) ->
  (Engine, String, Int, ExResult)
tagWithEngine e (name, line, result) = (e, name, line, result)

testDeclsReportOn : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  EngineRows ->
  <IO> List (String, Int, ExResult)
testDeclsReportOn options target pins engine rows = match probeBackendOf engine
  None => workerTestRows rows.worker
  Some backend =>
    compiledTestsReport options target pins engine backend rows.merged

-- A compiled engine's `test "…"` results: the merged probe's when that engine
-- built it, else the batch probe and one probe per pinned test.
compiledTestsReport : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  ProbeBackend ->
  Option NativeArmResults ->
  <IO> List (String, Int, ExResult)
compiledTestsReport options target pins engine backend merged =
  let tests = filterTestsByName options.filter (nativeRawTests target.source)
  let engineText = engineName engine
  match armResultsFor engine merged
    Some (NativeArmResults _ _ _ ordinary pinned) =>
      nativeTestsWithPinnedErrors engineText pins tests ordinary pinned
    None =>
      let (ordinary, pinned) = nativeTestArms engine pins tests
      let ordinaryResults =
        runNativeTests backend target.path target.source ordinary
      let pinnedResults =
        map (t => runNativeTests backend target.path target.source [t]) pinned
      nativeTestsWithPinnedErrors
        engineText
        pins
        tests
        ordinaryResults
        pinnedResults

notExpectedNativeError : String -> TargetPins -> (String, Int, Expr) -> Bool
notExpectedNativeError engine pins (name, _, _) =
  not (isExpectedNativeError engine pins name)

-- Is [name] pinned as an expected error of the engine named [engine]?
isExpectedNativeError : String -> TargetPins -> String -> Bool
isExpectedNativeError engine pins name =
  match targetPin pins TestPin name engine
    Some pin => match pin.pinExpected
      Some (ExpectError _) => True
      _ => False
    None => False

-- The ordinary tests, which run as one batch, and the tests pinned as an
-- expected error of [engine], each of which runs on its own so that its abort
-- cannot end the batch.
nativeTestArms : Engine ->
  TargetPins ->
  List (String, Int, Expr) ->
  (List (String, Int, Expr), List (String, Int, Expr))
nativeTestArms engine pins tests = (
  filterList (notExpectedNativeError (engineName engine) pins) tests,
  filterList
    (t => isExpectedNativeError (engineName engine) pins (fst3 t))
    tests,
)

-- Recombine the batch's results and each pinned test's own by source tuple, so
-- later ordinary tests cannot vanish behind the known abort and duplicate
-- unpinned names stay ordered.
nativeTestsWithPinnedErrors : String ->
  TargetPins ->
  List (String, Int, Expr) ->
  List ExResult ->
  List (List ExResult) ->
  List (String, Int, ExResult)
nativeTestsWithPinnedErrors engine pins xs0 ordinary0 pinned0 = go xs0 ordinary0 pinned0
  where
    go [] _ _ = []
    go ((name, line, _) :: rest) ordinary pinned =
      if isExpectedNativeError engine pins name then match pinned
        [result] :: pinnedRest =>
          (name, line, result) :: go rest ordinary pinnedRest
        _ :: pinnedRest =>
          (name, line, noSelectedResult engine) :: go rest ordinary pinnedRest
        [] => (name, line, noSelectedResult engine) :: go rest ordinary []
      else match ordinary
        [] => (name, line, noSelectedResult engine) :: go rest [] pinned
        result :: ordinaryRest =>
          (name, line, result) :: go rest ordinaryRest pinned

noSelectedResult : String -> ExResult
noSelectedResult engine =
  Errored "\{engine} test runner returned no selected result"

-- ── test: flags, engine selection, --json rendering ─────────────────────
-- Moved from `driver/medaka_cli.mdk` (S-test-verb): the engine/flag
-- vocabulary and the `--json` envelope for `medaka test`. The verb's entry
-- point (`runTestCmd`/`runTestJsonCmd`/`runTestManyTargets`) stays in
-- `medaka_cli.mdk` because it calls `requireArgs`/`dieMsg`, both defined
-- there and shared across verbs; routing those calls through here would
-- make this file import `driver.medaka_cli` while `medaka_cli.mdk` already
-- imports this module, a cycle `driver/loader.mdk` rejects.

export
testHelpText : String
testHelpText = stringConcat [
  "medaka test — Run doctests + property tests\n", "\n", "Usage:\n",
  "  medaka test [--native | --engines eval,native,wasm,vm] [--json | --quiet]\n",
  "              [--filter <substring>] [--seed <n>] [--cases <n>]\n",
  "              [--policy <file>] [file.mdk | dir]\n", "\n",
  "  --native            run doctests, properties and `test \"…\"` decls through a\n",
  "                      compiled native binary (the default; shorthand\n",
  "                      for --engines native)\n",
  "  --engines e1,e2,...  run the listed engine set (known: eval, native,\n",
  "                      wasm, vm); all selected engines must pass. `eval`\n",
  "                      walks the tree and `vm` executes bytecode. `wasm` builds for\n",
  "                      wasmgc/node and runs it under node; property tests\n",
  "                      follow this selection\n",
  "  --json               emit a {\"file\":...,\"engine\":...,\"doctests\":...,\n",
  "                      \"properties\":...,\"tests\":...,\"summary\":...} JSON\n",
  "                      object instead of human text (single file.mdk target\n",
  "                      only; agrees with the human report's pass/fail counts\n",
  "                      on all three phases)\n",
  "  --quiet              print only what is not a plain pass: a passing doctest,\n",
  "                      property or `test \"…\"` prints no line, and neither does\n",
  "                      the `running doctests in <file>` header or a test's\n",
  "                      `running` line. A failure keeps its verdict line, its\n",
  "                      detail and its seed; summary\n",
  "                      lines, refusals and the exit code do not change, on\n",
  "                      every engine. Cannot be combined with --json\n",
  "  --filter <substring> restrict to doctests/`test \"…\"`/`prop \"…\"` whose\n",
  "                      name (or, for a doctest, input expression) contains\n",
  "                      <substring>\n",
  "  --seed <n>           seed the property-test RNG (printed on every prop\n",
  "                      failure so the counterexample is replayable); never\n",
  "                      affects a program under test's own random draws\n",
  "  --cases <n>           run each property with <n> generated cases\n",
  "                      instead of the default 100\n",
  "  --policy <file>      hold the run to the policy in <file>, the file\n",
  "                      `medaka run --policy` reads. Needs `--engines vm`: only\n",
  "                      the VM starts a program under a policy. Without one, a\n",
  "                      test that starts a subprocess is refused on the VM;\n",
  "                      under a policy that grants `Exec` it runs. The report\n",
  "                      is written to standard output and each test is marked\n",
  "                      on standard error, so `Stdout` and `Stderr` are granted\n",
  "                      besides what the file grants\n", "\n",
  "  --eval-worker         internal evaluator worker, invoked by the test runner\n",
  "\n",
  "Random draws in the program under test use one seed per run: MEDAKA_SEED\n",
  "when set, else OS entropy. A run whose tests failed prints `seed: N (rerun with\n",
  "MEDAKA_SEED=N)` after the summary; a failing --json run adds a top-level\n",
  "`seed` member instead and keeps stderr empty. An abort under the eval\n",
  "engine (a runtime error, a stack overflow, running out of memory) ends the\n",
  "run with no summary: a single-file run prints the seed line on stderr after\n",
  "the error, a directory or project run prints it once on stdout, and under\n",
  "--json the run --json error envelope goes to stderr with a top-level `seed`\n",
  "(nothing on stdout).\n", "\n",
  "--native and --engines are mutually exclusive. With neither, the default\n",
  "is the native backend alone.\n", "\n",
  "--engines wasm needs MEDAKA_WASM_EMITTER set to a wasm emitter (build one\n",
  "with `sh test/wasm/build_wasm_oracle.sh`), wasm-tools and node on PATH, and\n",
  "<root>/test/wasm/run.js, where <root> is MEDAKA_ROOT, else the directory of\n",
  "the medaka binary. A missing piece is reported once per file, before\n",
  "anything is built, and that file fails.\n", "\n",
  "With no target, tests the project containing the current directory: the\n",
  "nearest directory at or above it with a medaka.toml, walked like a dir\n",
  "target. Outside any project, pass a file.mdk or dir target.\n"
]

-- Any `--`-prefixed token must be one of the known `medaka test` flags.
-- Dropping an unrecognized `--`-shaped token would let `--engines=native` (the
-- `=`-form, which nothing parses as `--engines`) vanish, so the run would fall
-- back to the default engine and exit 0 with no diagnostic.  The spec below
-- rejects it instead.
-- Declaration order is the roster order, reproducing the old
-- `testBoolFlags ++ testValueFlags` rendering.
--
-- `--seed`/`--cases` are `value`, not `intValue`, and `--engines` is `value`,
-- not `oneOf`: their rejection sentences are `parseTestIntFlag`'s and
-- `parseEngineNames`'s own hand-written ones, kept verbatim here (converging
-- them onto `args.mdk`'s `invalidValueMessage` is a separate decision).
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as a target
-- path; it is rejected as an unknown flag, like `--x`.
export
testArgSpec : ArgSpec
testArgSpec =
  withStrictDash
    (spec "test" [
      switch ["--native"] "shorthand for --engines native",
      switch ["--json"] "emit the structured-diagnostics envelope",
      switch ["--quiet"] "print failures and summaries only",
      value
        ["--engines"]
        "eval,native,wasm,vm"
        "engines to run each example under",
      value ["--filter"] "SUBSTRING" "run only matching examples",
      value ["--seed"] "N" "seed the property RNG",
      value ["--cases"] "N" "property cases per test",
      value ["--policy"] "FILE" "policy the vm engine's run is held to",
      internal
        (switch
          ["--eval-worker"]
          "INTERNAL: run the isolated interpreter worker"),
    ])

-- `--cases <n>`/`--seed <n>` must parse as integers — same "named + located"
-- rejection style as an unknown engine name (`parseEngineNames`), not a
-- silent fall-through to the default.
export
parseTestIntFlag : String -> Args -> Result String (Option Int)
parseTestIntFlag nm a = match flagValue nm a
  None => Ok None
  Some s => match Int.parse s
    Some n => Ok (Some n)
    None => Err "\{nm} requires an integer value, got `\{s}`"

-- `--cases 0`/`--cases -3` parse as integers but `findFailure`'s `run >
-- maxTests` guard makes any `n <= 0` an instant vacuous pass (0 draws,
-- exit 0) — reject non-positive `--cases` the same "named + located" way
-- as an unparseable one, instead of silently degrading to a vacuous green.
export
parseTestCasesFlag : Args -> Result String (Option Int)
parseTestCasesFlag a = match parseTestIntFlag "--cases" a
  Err msg => Err msg
  Ok None => Ok None
  Ok (Some n) =>
    if n <= 0 then
      Err "--cases requires a positive integer, got \{intToString n}"
    else
      Ok (Some n)

-- `--engines <list>` and `--native` are MUTUALLY EXCLUSIVE — not "--engines
-- silently wins". Letting one silently override the other reproduces, in
-- miniature, the exact "flag quietly does something other than what the user
-- asked" failure the whole --native/--engines split exists to remove: a user
-- who typed --native and got only `--engines`'s answer, with no diagnostic,
-- has no way to know --native was ignored. So both together is a hard error
-- naming both flags, not a silent pick.  With neither given, the default is
-- `[EngNative]`: the engine `medaka build` ships, so a test observes the
-- tail-call and TRMC space laws (docs/spec/EMITTER-SEMANTICS.md §6) and the
-- host externs the interpreter does not bind.
export
parseTestEngines : Args -> Result String (List Engine)
parseTestEngines a = match (flagValue "--engines" a, flag "--native" a)
  (Some _, True) =>
    Err
      "--native and --engines are mutually exclusive; --native is shorthand for --engines native"
  (Some spec, False) => parseEngineList spec
  (None, True) => Ok [EngNative]
  (None, False) => Ok [EngNative]

-- `--policy <file>` holds the run to a policy, as `medaka run --policy` does.
-- Only the VM starts a program under one: a native or wasm probe is a built
-- program that nothing holds, and the tree evaluator starts no subprocess.  So
-- the flag is refused unless `vm` is the only engine, where letting it apply
-- to some engines would report tests as held that were not.  The file is read
-- here, so a policy that cannot be read fails a run that builds no probe too.
export
adoptTestPolicy : Args -> List Engine -> <IO> Result String Unit
adoptTestPolicy a engines = match flagValue "--policy" a
  None => Ok ()
  Some path =>
    if not (onlyVm engines) then
      Err
        "--policy holds a run on the vm engine only, and this run's engines are \{joinWith ", " (map engineName engines)}; pass `--engines vm` with it"
    else match readFile path
      Err reason =>
        Err "cannot read the policy \{path}: \{hostTextAt path reason}"
      Ok text => match readPolicy path text
        Err reason => Err "the policy \{reason}"
        Ok _ =>
          testPolicyRef := Some path
          Ok ()

onlyVm : List Engine -> Bool
onlyVm [EngVm] = True
onlyVm _ = False

-- `--quiet` shortens the human report; `--json` has no human report to
-- shorten, so asking for both is refused rather than one flag winning.
export
parseTestQuiet : Args -> Result String Report
parseTestQuiet a = match (flag "--quiet" a, flag "--json" a)
  (True, True) =>
    Err
      "--quiet and --json do not combine; --json already prints no per-test lines"
  (True, False) => Ok OmitPlainPasses
  (False, _) => Ok EveryRow

-- Comma list of engine names (`eval`/`native`/`wasm`) — mirrors `medaka snapshot
-- --stages a,b`'s `parseStages`: an unknown name is a hard error naming the
-- known set, not a silent drop.  The list is a set that keeps first-occurrence
-- order: a repeated engine would run, and be counted, twice.
parseEngineList : String -> Result String (List Engine)
parseEngineList spec =
  let names = split "," spec |> map trimAscii |> filterList (/= "") |> unique
  match names
    [] => Err "--engines requires at least one of: eval, native, wasm, vm"
    _ => parseEngineNames names

parseEngineNames : List String -> Result String (List Engine)
parseEngineNames [] = Ok []
parseEngineNames (n :: rest) = match engineOfName n
  None => Err "unknown engine `\{n}` (known: eval, native, wasm, vm)"
  Some e => map (e :: _) (parseEngineNames rest)

engineOfName : String -> Option Engine
engineOfName "eval" = Some EngInterp
engineOfName "native" = Some EngNative
engineOfName "wasm" = Some EngWasm
engineOfName "vm" = Some EngVm
engineOfName _ = None

-- The hand-rolled flag and target readers are gone: `Args.positionals` is exactly the
-- non-flag args minus every value-taking flag's VALUE, and `flagValue` is the
-- first-occurrence read they performed.  Their final `startsWith "--"` arms
-- were already unreachable (the flag floor ran first), so nothing that could
-- silently drop a token survives.

-- ── the run's seed ──────────────────────────────────────────────────────
-- One seed per `medaka test` invocation: MEDAKA_SEED when set, else OS entropy.
-- The in-process eval engine draws from it (`seedRunRng`) and every spawned
-- native probe, props worker and per-file child gets it as MEDAKA_SEED
-- (`seedAssignments`). Entropy seeds are 56-bit so the printed value is a plain
-- decimal Int on every engine.
export
initTestSeed : Unit -> <IO> Result String Unit
initTestSeed _ = match getEnv "MEDAKA_SEED"
  Some text => match Int.parse text
    Some n => Ok (adoptTestSeed n)
    None => Err "MEDAKA_SEED must be a decimal integer, got \{debug text}"
  None => Ok (adoptTestSeed (entropySeed (osEntropyBytes 8)))

-- The first seven of the entropy bytes, big-endian: 56 bits, always a
-- non-negative Int.
entropySeed : Array Int -> Int
entropySeed bytes = fold (acc b => acc * 256 + b) 0 (take 7 (toList bytes))

adoptTestSeed : Int -> Unit
adoptTestSeed n =
  testSeedRef := Some n
  seedRunRng n

testSeedLine : Int -> String
testSeedLine n =
  "seed: \{intToString n} (rerun with MEDAKA_SEED=\{intToString n})"

-- Called where a driver is about to evaluate the target's tests in this process,
-- after its gate passed: from here an abort the runtime reports (a panic in the
-- evaluator, a trap, the stack-overflow backstop) prints the seed, under
-- `--json` inside the envelope.  It arms nothing outside the CLI `test` verb,
-- which alone adopts a seed, or for a run with no eval engine.
armAbortReport : List Engine -> Unit
armAbortReport engines = match !testSeedRef
  Some n if hasInterpEngine engines =>
    if !runJsonMode then
      setAbortReport "" (abortEnvelopeTemplate ())
    else
      setAbortReport (testSeedLine n) ""
  _ => ()

-- The envelope `runtimePanic` writes under `--json`, for a diagnostic of no
-- location, with its code text replaced by byte 0x01 and its message by byte
-- 0x02: the runtime writes the code there and the message JSON-escaped.  Each
-- replaced member is matched with its key, which only the structure can spell
-- unescaped.
abortEnvelopeTemplate : Unit -> String
abortEnvelopeTemplate _ =
  let diag = mkDiag SevError EPanic "\u{02}" None
  cjAllToJsonWith (abortEnvelopeFields ()) [(!currentEvalFile, "", [diag])]
    |> replaceAll "\"code\":\"E-PANIC\"" "\"code\":\"\u{01}\""
    |> replaceAll "\"message\":\"\\u0002\"" "\"message\":\"\u{02}\""

-- Printed once after the summary of a run in which something failed; a green
-- run prints nothing.
export
printTestSeedLine : Unit -> <IO> Unit
printTestSeedLine _ = match !testSeedRef
  Some n => putStrLn (testSeedLine n)
  None => ()

-- Passes [ok] through, printing the seed line first when the tests ran and
-- something failed. A refusal before any test ran returns False without
-- reaching this, so it prints no rerun hint.
seedHintUnless : Bool -> <IO> Bool
seedHintUnless ok =
  if ok then
    True
  else
    printTestSeedLine ()
    False

-- A per-file child prints its own seed line when its tests ran and failed; the
-- parent strips them and prints the one line itself. The Bool says whether the
-- child printed one.
dropSeedLine : String -> (String, Bool)
dropSeedLine out = match !testSeedRef
  Some n =>
    let shown = replaceAll (testSeedLine n ++ "\n") "" out
    (shown, shown /= out)
  None => (out, False)

-- Original single-file path, unchanged: read <MEDAKA_ROOT>/stdlib sources,
-- build search roots, run `runTest`, exit 1 on any failure/read-error.
export
runTestOne : TestOptions -> Report -> String -> <IO> Unit
runTestOne options report target =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let rtPath = root ++ "/stdlib/runtime.mdk"
  let corePath = root ++ "/stdlib/core.mdk"
  let stdlibDir = root ++ "/stdlib"
  let roots = targetSearchRoots stdlibDir target
  let ok = runTest options report rtPath corePath target roots
  if not ok then
    stageExit 1
  else if envOr walkAckEnv "" == target then
    putStrLn (walkAckLine target)

cliAllDoctestRunsOk : List (Engine, RunResult) -> Bool
cliAllDoctestRunsOk [] = True
cliAllDoctestRunsOk ((_, run) :: rest) =
  runFailed run == 0 && runErrors run == 0 && cliAllDoctestRunsOk rest

-- Every engine's doctest run as one: the counts add, the examples follow in
-- engine order.  The `doctests` block and the `summary` count a row once per
-- engine that ran it.
cliMergedDoctestRun : List (Engine, RunResult) -> RunResult
cliMergedDoctestRun runs = fold addRun (RunResult 0 0 0 0 []) runs
  where
    addRun (RunResult t p f e d) (_, RunResult t2 p2 f2 e2 d2) =
      RunResult (t + t2) (p + p2) (f + f2) (e + e2) (d ++ d2)

-- The same rows as mcp.mdk's `exampleJson` plus the row's `engine`, which the
-- MCP envelope leaves out because an `mcp` call runs one engine.
cliExampleJson : Engine -> (Example, ExResult) -> Json
cliExampleJson engine (ex, res) =
  jObject
    ([
        ("line", JInt (exampleLine ex)),
        ("input", JString (exampleInput ex)),
        ("engine", JString (engineName engine)),
      ]
      ++ exResultJsonFields res)

cliDoctestsJson : List (Engine, RunResult) -> Json
-- mcp.mdk's `doctestsJson` builds the same four counts from its one run;
-- sharing them would add an export to tools/doctest.mdk for two four-line
-- bodies.
cliDoctestsJson runs =
  let run = cliMergedDoctestRun runs
  jObject [
    ("total", JInt (runPassed run + runFailed run + runErrors run)),
    ("passed", JInt (runPassed run)),
    ("failed", JInt (runFailed run)),
    ("errors", JInt (runErrors run)),
    ("examples", jArray (flatMap cliEngineExamplesJson runs)),
  ]

cliEngineExamplesJson : (Engine, RunResult) -> List Json
cliEngineExamplesJson (engine, run) =
  map (cliExampleJson engine) (runDetails run)

cliTypeErrorField : Result TestReportError a -> List (String, Json)
cliTypeErrorField (Err err) =
  [("typeError", JString (renderTestReportError err))]
cliTypeErrorField (Ok _) = []

-- F7 (#1680/#1443): present only when True — see `mcp.mdk`'s
-- `typecheckSkippedField` (the CLI JSON envelope's own twin of the human
-- arm's stderr `typecheckSkipNotice`).
cliTypecheckSkippedField : Bool -> List (String, Json)
cliTypecheckSkippedField False = []
cliTypecheckSkippedField True = [("typecheckSkipped", JBool True)]

-- #2341: which engine the (possibly type-error-short-circuited) doctest run
-- reflects, mirroring `mcp.mdk`'s `doctestRunEngineNames`/`primaryEngineName`
-- pair — not shared across a module boundary (mcp.mdk already imports
-- test_cmd.mdk, so the reverse import would cycle).
-- lint-disable-next-line rule-duplicate-body
cliDoctestRunEngineNames : List (Engine, RunResult) -> List Engine
cliDoctestRunEngineNames [] = []
cliDoctestRunEngineNames ((e, _) :: rest) = e :: cliDoctestRunEngineNames rest

-- #2341: mirrors `mcp.mdk`'s `primaryEngineName`, not shared across the
-- module boundary for the same reason as `cliDoctestRunEngineNames` above.
-- lint-disable-next-line rule-duplicate-body
cliPrimaryEngineName : List Engine -> String
cliPrimaryEngineName [] = "unknown"
cliPrimaryEngineName (e :: _) = engineName e

-- Ledger-aware JSON keeps raw operands/detail and only changes the reported
-- status for a held pin. Drained and changed pins remain failures with their
-- raw outcome visible; `issue` and `pin` explain why the command is red.
export
cliGradedTestReportOk : Result TestReportError GradedReport -> Bool
cliGradedTestReportOk (Err _) = False
cliGradedTestReportOk (Ok graded) =
  cliAllDoctestRunsOk graded.doctests
    && allGradedPropsPass graded.props
    && allGradedTestsPass graded.tests

allGradedPropsPass : List GradedProp -> Bool
allGradedPropsPass [] = True
allGradedPropsPass (row :: rest) =
  gradedPropPassed row && allGradedPropsPass rest

allGradedTestsPass : List GradedTest -> Bool
allGradedTestsPass [] = True
allGradedTestsPass (row :: rest) =
  gradedTestPassed row && allGradedTestsPass rest

cliGradedPropJson : GradedProp -> Json
cliGradedPropJson row =
  let raw = gradedPropRaw row
  jObject
    ([
        ("engine", JString (propResultEngine raw)),
        ("name", JString (propResultName raw)),
        ("status", JString (gradedPropStatus row)),
        ("rawStatus", JString (gradedPropRawStatus row)),
        ("detail", JString (propResultDetail raw)),
        ("failureKind", propFailureKindJson (propResultFailureKind raw)),
        ("seed", JInt (propResultSeed raw)),
        ("cases", JInt (propResultCases raw)),
      ]
      ++ cliIssueField (gradedPropIssue row)
      ++ cliPinField (gradedPropPinDetail row))

cliGradedTestJson : GradedTest -> Json
cliGradedTestJson row =
  let (engine, name, line, raw) = gradedTestRaw row
  jObject
    ([
        ("name", JString name),
        ("line", JInt line),
        ("engine", JString engine),
        ("status", JString (gradedTestStatus row)),
        ("rawStatus", JString (gradedTestRawStatus row)),
      ]
      ++ cliRawTestOperands raw
      ++ cliIssueField (gradedTestIssue row)
      ++ cliPinField (gradedTestPinDetail row))

cliRawTestOperands : ExResult -> List (String, Json)
cliRawTestOperands (Pass expected actual) = [
  ("expected", JString expected),
  ("actual", JString actual),
]
cliRawTestOperands (Fail detail expected actual) =
  [("expected", JString expected), ("actual", JString actual)]
    ++ (if detail == "" then [] else [("detail", JString detail)])
cliRawTestOperands (Errored detail) = [("detail", JString detail)]

cliIssueField : Option Int -> List (String, Json)
cliIssueField None = []
cliIssueField (Some issue) = [("issue", JInt issue)]

cliPinField : Option String -> List (String, Json)
cliPinField None = []
cliPinField (Some detail) = [("pin", JString detail)]

cliCountPassedGradedProps : List GradedProp -> Int
cliCountPassedGradedProps [] = 0
cliCountPassedGradedProps (row :: rest) =
  (if propResultPassed (gradedPropRaw row) && gradedPropPassed row then
      1
    else
      0)
    + cliCountPassedGradedProps rest

cliCountFailedGradedProps : List GradedProp -> Int
cliCountFailedGradedProps [] = 0
cliCountFailedGradedProps (row :: rest) =
  (if gradedPropPassed row then 0 else 1) + cliCountFailedGradedProps rest

cliCountPassedGradedTests : List GradedTest -> Int
cliCountPassedGradedTests [] = 0
cliCountPassedGradedTests (row :: rest) =
  let (_, _, _, raw) = gradedTestRaw row
  (if rawTestPassed raw && gradedTestPassed row then 1 else 0)
    + cliCountPassedGradedTests rest

rawTestPassed : ExResult -> Bool
rawTestPassed (Pass _ _) = True
rawTestPassed _ = False

cliCountFailedGradedTests : List GradedTest -> Int
cliCountFailedGradedTests [] = 0
cliCountFailedGradedTests (row :: rest) =
  (if gradedTestPassed row then 0 else 1) + cliCountFailedGradedTests rest

-- The full envelope: doctests + properties (same shape medaka_test's
-- `testReportJson` uses) PLUS a `tests` array for `test "…"` decls, and a
-- `summary` folding all three phases together — the field `testReportJson`
-- cannot provide, because it never runs the `test "…"` phase.
--
-- A row is counted once per engine that ran it: the `doctests` block and the
-- `summary` add every engine's examples, and each example, property and test
-- row names its own `engine`, so the same row under two engines can be told
-- apart.  The top-level `engine` is the first-requested engine, the field
-- medaka_test's envelope carries.
export
cliGradedTestReportJson : String ->
  List Engine ->
  Result TestReportError GradedReport ->
  Json
cliGradedTestReportJson path engines outcome =
  let GradedReport { doctests, props, tests, typecheckSkipped } =
    gradedRows outcome
  let runEngines =
    if isOk outcome then cliDoctestRunEngineNames doctests else engines
  let known = knownRedCountProps props + knownRedCountTests tests
  let merged = cliMergedDoctestRun doctests
  jObject
    ([
        ("file", JString path),
        ("engine", JString (cliPrimaryEngineName runEngines)),
      ]
      ++ cliTypeErrorField outcome
      ++ cliTypecheckSkippedField typecheckSkipped
      ++ [
        ("doctests", cliDoctestsJson doctests),
        ("properties", jArray (map cliGradedPropJson props)),
        ("tests", jArray (map cliGradedTestJson tests)),
        (
          "summary",
          jObject [
            (
              "passed",
              JInt
                (runPassed merged
                  + cliCountPassedGradedProps props
                  + cliCountPassedGradedTests tests),
            ),
            (
              "failed",
              JInt
                (runFailed merged
                  + runErrors merged
                  + cliCountFailedGradedProps props
                  + cliCountFailedGradedTests tests),
            ),
            ("knownRed", JInt known),
            ("ok", JBool (cliGradedTestReportOk outcome)),
          ],
        ),
      ])

-- Adds the run seed as a top-level `seed` member when the run failed, the
-- JSON twin of the failing run's seed line; a green run and a refusal (a type
-- error, where nothing ran) keep their envelope unchanged.
export
cliSeedOnFailure : Result TestReportError GradedReport -> Json -> <IO> Json
cliSeedOnFailure outcome report = match (outcome, report, !testSeedRef)
  (Ok _, JObject pairs, Some n) if not (cliGradedTestReportOk outcome) =>
    jObject (toList pairs ++ [("seed", JInt n)])
  _ => report

-- #2589 item 2: roster-completeness for `*_test.mdk` discovery. The recursive
-- walk (`expandLintTarget`/`collectMdkFiles` in
-- `compiler/support/cli_targets.mdk`, called from `medaka_cli.mdk`'s
-- `runTestManyTargets`) already finds every
-- `_test.mdk` sibling on disk by extension alone — it cannot structurally
-- miss one (§4's "already walks `_test.mdk` siblings like any other .mdk").
-- What it CAN miss is a file that is git-TRACKED but absent from the walked
-- `files` set for some other reason (a stray symlink, a target typo, a path
-- the walk's dot-entry skip swallowed). Ported from
-- `pds/test/inlang_test_oracle_test.mdk`'s pattern — enumerate, require each
-- accounted for, fail named on a gap — WITHOUT that gate's hand-maintained
-- roster: the "expected" side here is `git ls-files` itself, so a new
-- `foo_test.mdk` needs no roster edit to be covered (#2589 item 2's
-- acceptance shape). Not a new gate script: this runs INSIDE `medaka test
-- <dir>` itself, so no new CI enrollment is needed either.
--
-- Both sides MUST be in the same path form, or every entry looks "missing"
-- on a false positive. `git ls-files` alone prints paths relative to the
-- process's CWD (not the repo root) unless told otherwise, while `files`
-- carries whatever form the CALLER's target argument was in — [T-WORKTREE-
-- PATHS] tells every agent to pass ABSOLUTE paths in a worktree, since cwd
-- resets between calls there, and `medaka test <absolute dir>` reported a
-- FALSE roster failure on an all-green run before this fix (every file
-- "git-tracked but not discovered" despite each one having just run).
-- `--full-name` makes `git ls-files` always print repo-root-relative paths
-- regardless of cwd (a pathspec can still be absolute; only the OUTPUT form
-- changes), and `stripRootPrefix` puts `files` into that same root-relative
-- form before comparing.
export
checkTestMdkRoster : String -> List String -> List String -> <IO> Bool
checkTestMdkRoster root targets files =
  match runCommand "git" (["ls-files", "--full-name", "--"] ++ targets)
    Err _ => True
    Ok (0, out, _) =>
      let tracked =
        filterList (endsWith testFileSuffix) (filterList (/= "") (splitNl out))
      let relFiles = map (stripRootPrefix root) files
      let missing = filterList (t => not (contains t relFiles)) tracked
      match missing
        [] => True
        _ =>
          ePutStrLn
            "medaka test: git-tracked but not discovered: \{joinWith ", " missing}"
          False
    Ok (_, _, _) => True

-- Drops a `root ++ "/"` prefix if `p` carries one, otherwise `p` unchanged
-- (already root-relative, e.g. when the caller's target was relative).
stripRootPrefix : String -> String -> String
stripRootPrefix root p =
  let prefix = root ++ "/"
  if startsWith prefix p then
    stringSlice (stringLength prefix) (stringLength p) p
  else
    p

-- Reconstructs the argv for a per-file CHILD `medaka test` invocation
-- (containment, below) from the already-resolved engine list/case
-- count/filter/seed/report — the knobs `runTestCmd` read from its OWN argv,
-- round-tripped rather than re-parsed by the child.
testChildArgs : TestOptions -> Report -> Option Int -> String -> List String
testChildArgs options report seedOpt f =
  [
      "test",
      f,
      "--engines",
      joinWith "," (map engineName options.engines),
      "--cases",
      intToString options.cases,
    ]
    ++ (match report
      EveryRow => []
      OmitPlainPasses => ["--quiet"])
    ++ (match options.filter
      Some s => ["--filter", s]
      None => [])
    ++ (match seedOpt
      Some s => ["--seed", intToString s]
      None => [])
    ++ policyFlagArgs ()

-- Fold over an expanded file list, aggregating whether ANY file failed
-- (tests failed, the file itself couldn't be read/parsed, or the child
-- process died). Each file runs `runTest` in its OWN child process — a
-- panic in file 3 of 20 would abort the whole in-process loop, so files
-- 4-20 print nothing (#2589 item 1). Spawning per file means a
-- dead file is contained to its own child result: its stdout up to
-- the crash still prints, it is named as died in the aggregate, and the walk
-- continues. The child is the RUNNING binary (`executablePath ()`), never
-- what `MEDAKA` names: the gate runner exports it for other purposes, and a
-- foreign value would decide every file's verdict.
export
testFilesGo : TestOptions ->
  Report ->
  String ->
  Option Int ->
  List String ->
  <IO> WalkOutcome
testFilesGo options report stdlibDir seedOpt files =
  let medaka = executablePath ()
  let childArgvs = map (testChildArgs options report seedOpt) files
  let jobs = testJobs ()
  let groups = perfRow "test-group" "build" (_ =>
    openGroupWalk medaka options.engines options.filter stdlibDir jobs files)
  let prefix =
    childJobsPrefix (min jobs (length files)) jobs
      ++ childGcMarkersPrefix (envOr "GC_MARKERS" "") jobs
      ++ groupWalkEnv groups
  let argvs =
    zipWith
      (f argv =>
        seedAssignments () ++ prefix ++ childAckPrefix f ++ [medaka] ++ argv)
      files
      childArgvs
  let walk =
    if jobs <= 1 then
      testFilesSerial "env" files argvs nothingWalked
    else
      testFilesReport files (runCommandBatch "env" jobs argvs) nothingWalked
  closeGroupWalk groups
  -- With `--filter`, a directory run fails when no file matched anything: a
  -- file whose tests all miss the filter is not a failure, but a filter that
  -- misses every file is as much an error as it is for a single file.
  { walk |
    walkFailed =
      walk.walkFailed || isSome options.filter && not walk.walkNotMissed,
  }

-- The `env` assignment that splits the core budget (an explicit
-- MEDAKA_TEST_JOBS, else every core) between the `outer` children that run at
-- once, so what each child fans out to itself does not multiply it.
childJobsPrefix : Int -> Int -> List String
childJobsPrefix outer budget =
  ["MEDAKA_TEST_JOBS=\{intToString (max 1 (budget / max 1 outer))}"]

-- Concurrent children already keep every core busy, so Boehm's per-core marker
-- threads add CPU without shortening wall. The caller's own GC_MARKERS (any
-- non-empty value) wins; a serial run (budget 1) is left on the runtime default.
childGcMarkersPrefix : String -> Int -> List String
childGcMarkersPrefix caller budget =
  if caller /= "" || budget <= 1 then [] else ["GC_MARKERS=1"]

-- A walked child that ran its file to the end and passed says so in one line,
-- which the parent removes from what it shows. A quiet child prints nothing
-- else for a file with no failing row, so its silence alone does not tell a
-- finished run from a process that ended early. The variable names the file,
-- so a `medaka test` that a test of that file starts on another file prints
-- no line.
walkAckEnv : String
walkAckEnv = "MEDAKA_TEST_WALK_ACK"

export
walkAckLine : String -> String
walkAckLine file = "medaka test: \{file}: ran to the end"

export
childAckPrefix : String -> List String
childAckPrefix file = ["\{walkAckEnv}=\{file}"]

dropAckLine : String -> String -> String
dropAckLine file out = replaceAll (walkAckLine file ++ "\n") "" out

-- What a directory walk has found so far: some file failed, some child printed
-- a seed line, and some child was not a filter miss. A child that did not start
-- or that died is not a miss, so only a child that ran and matched nothing
-- leaves the last field False.
public export data WalkOutcome = WalkOutcome {
  walkFailed : Bool,
  walkSeed : Bool,
  walkNotMissed : Bool,
}

nothingWalked : WalkOutcome
nothingWalked =
  WalkOutcome { walkFailed = False, walkSeed = False, walkNotMissed = False }

walkJoin : WalkOutcome -> WalkOutcome -> WalkOutcome
walkJoin (WalkOutcome f s n) (WalkOutcome f2 s2 n2) =
  WalkOutcome (f || f2) (s || s2) (n || n2)

-- One child at a time, each file's result printed as it completes, so a hang
-- or kill part-way keeps the earlier files' output. A batch prints nothing
-- until every file finishes.
testFilesSerial : String ->
  List String ->
  List (List String) ->
  WalkOutcome ->
  <IO> WalkOutcome
testFilesSerial medaka (f :: rest) (argv :: argvs) acc =
  let one = testFilesReport [f] [runCommand medaka argv] nothingWalked
  testFilesSerial medaka rest argvs (walkJoin acc one)
testFilesSerial _ _ _ acc = acc

-- Prints each file's captured child result in input order, so a concurrent
-- batch reads exactly like the serial walk it replaces. A child that matched
-- nothing under `--filter` is neither a failure nor a dead runner; its own
-- notice line still prints.
testFilesReport : List String ->
  List (Result String (Int, String, String)) ->
  WalkOutcome ->
  <IO> WalkOutcome
testFilesReport (f :: rest) (r :: results) acc =
  let one = match r
    Err e =>
      ePutStrLn "medaka test: \{f}: failed to start test runner: \{e}"
      WalkOutcome True False True
    Ok (code, out, err) =>
      let (shown, seenLine) = dropSeedLine (dropAckLine f out)
      putStr shown
      -- `putStr` writes to buffered <Stdout>; `ePutStr`/`ePutStrLn` below write
      -- straight through to unbuffered <Stderr>. Under a merged capture
      -- (`2>&1`), the stderr write can hit disk before this file's still-
      -- buffered stdout content flushes, splicing this file's DEAD notice
      -- into the MIDDLE of an earlier or later file's own output. Flushing
      -- here pins the ordering: this file's captured stdout is fully on disk
      -- before any stderr write for it (or the next file) can occur.
      flushStdout ()
      if code == 0 && not (childDied f code out) then
        if perfEnabled () then each ePutStrLn (perfRowsOf err)
        WalkOutcome False seenLine True
      else
        let (shownErr, seenNote) = dropSeedLine err
        ePutStr shownErr
        let missed = childMatchedNothing f code out err
        if not missed
          && childDied f code out
          && not (childGateFailed f err) then
          ePutStrLn
            "medaka test: \{f}: test runner died (child exited \{intToString code})"
        WalkOutcome (not missed) (seenLine || seenNote) (not missed)
  testFilesReport rest results (walkJoin acc one)
testFilesReport _ _ acc = acc

-- The `MEDAKA_PERF` rows on a child's stderr.  A passing child's stderr is
-- otherwise not shown, and the rows are what the caller asked to see.
perfRowsOf : String -> List String
perfRowsOf err = filter (startsWith "[perf]") (splitNl err)

-- A child matched nothing iff it printed the one notice for its file, closed no
-- report and exited 1. The notice is the child's only signal, and a file of
-- `test "…"` decls without doctests skips the whole-file typecheck, so an
-- unselected ill-typed or panicking test is a miss too; a parse error prints
-- no notice and keeps its death line, and a failed typecheck gate prints none
-- and is a failed file (`childGateFailed`).
childMatchedNothing : String -> Int -> String -> String -> Bool
childMatchedNothing file code out err =
  code == 1
    && not (anyList (reportClosingLine file) (splitNl out))
    && anyList (== filterMatchedNothingText file) (splitNl err)

-- A child whose typecheck gate refused its file printed the gate's own
-- refusal line; the located error above it is that file's failure, so it is
-- not also a dead runner.
childGateFailed : String -> String -> Bool
childGateFailed file err =
  anyList
    (l => l == typecheckGateHead file || l == nameGateHead file)
    (splitNl err)

-- A child that exits 0 printed the line that says it ran its file to the end
-- (`walkAckLine`); without it the process ended before the run did. A child
-- that exits 1 after closing its report only found failing tests; any other
-- status, or no closing line on its stdout, means it did not finish. A closing
-- line is any section's summary, so a child that exits 1 after one section's
-- summary is read as finished and gets no notice. An interpreter panic in a
-- property or `test` body cannot do that: the isolated worker turns it into an
-- errored row and the section still closes.
childDied : String -> Int -> String -> Bool
childDied file code out
  | code == 0 = not (anyList (== walkAckLine file) (splitNl out))
  | otherwise =
    code /= 1 || not (anyList (reportClosingLine file) (splitNl out))

-- A summary line for `file`, or a property result row.
reportClosingLine : String -> String -> Bool
reportClosingLine file line =
  anyList
      (kind => summaryLineFor (summaryLead file kind) line)
      [plainKind, totalKind, propertyKind]
    || startsWith propRowLead line && substringMatch propRowArrow line

summaryLineFor : String -> String -> Bool
summaryLineFor lead line
  | not (startsWith lead line) = False
  | otherwise =
    let rest = stringSlice (stringLength lead) (stringLength line) line
    match words rest
      [] => False
      count :: _ => match map Int.parse (split countsSep count)
        [Some passed, Some total] =>
          startsWith (summaryCounts passed total) rest
        _ => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false) (mem "Loc" true))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "parsedTarget" false) (mem "parseTargetResult" false) (mem "targetRaw" false) (mem "targetDesugared" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResError" false) (mem "ResolvedProgram" false) (mem "TrustClasses" false) (mem "internalGuardFor" false) (mem "openWalk" false) (mem "ownClasses" false) (mem "resErrorLoc" false) (mem "resolveFile" false) (mem "ResolveWalk" false) (mem "resolveGraph" false) (mem "resolveLastAgain" false) (mem "resolveProgramG2" false) (mem "resolvedCore" false) (mem "resolvedErrorsByFile" false) (mem "resolvedErrorsByModule" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedCachedSourcesNotesE" false) (mem "stdlibOwnership" false) (mem "dropPathTriple" false) (mem "modIdToPath" false) (mem "LoadError" true) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false) (mem "canonicalPathId" false) (mem "readDeps" false) (mem "findProjectRoot" false) (mem "findProjectRootOrSelf" false) (mem "readSource" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "EntryTrust" true) (mem "entryTrust" false) (mem "heldEntryTrust" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "readPreludeSources" false) (mem "defaultMedakaRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "loadPreludeElab" false) (mem "treesLoaded" false) (mem "seedStdlibTreeFiles" false) (mem "shippedModuleParser" false) (mem "withHeldPrelude" false) (mem "FileVerdict" false) (mem "SideFile" true) (mem "PreludeInputs" true) (mem "staleLine" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true) (mem "driveInputsFor" false) (mem "elaborateModules" false) (mem "elaborateModulesChainReport" false) (mem "elaborateModulesWithReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" false) (mem "ElabResult" true) (mem "StepKeys" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "valueMainCandidate" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisionsPair" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false) (mem "factsOfElab" false) (mem "withSibling" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" false) (mem "programIsCore" false) (mem "injectIntoLast" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "EvalEnv" false) (mem "evalOneRootEnvFacts" false) (mem "evalModulesRootEvalEnvFacts" false) (mem "evalModulesRootEnvFacts" false) (mem "currentEvalFile" false) (mem "modulePathMap" false) (mem "readOutput" false) (mem "resetOutput" false) (mem "testCapableExterns" false) (mem "seedRunRng" false) (mem "runJsonMode" false) (mem "lookupBinding" false) (mem "force" false) (mem "applyValue" false) (mem "ppValue" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "withPrinted" false) (mem "withoutPrinted" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "DoctestBatch" true) (mem "doctestBatch" false) (mem "buildSynthDecls" false) (mem "withLineErrors" false) (mem "buildDetailsFrom" false) (mem "doctestFailSuffix" false) (mem "hasUseDecls" false) (mem "printDoctestDetails" false) (mem "runDetails" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "exampleExpected" false) (mem "exampleInput" false) (mem "exampleLabel" false) (mem "exampleLine" false) (mem "synthBinderName" false) (mem "exResultJsonFields" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "runNativeTests" false) (mem "testsHeldByGroup" false))))
(DUse false (UseGroup ("tools" "test_groups") ((mem "closeGroupWalk" false) (mem "groupWalkEnv" false) (mem "openGroupWalk" false))))
(DUse false (UseGroup ("tools" "native_props") ((mem "propLines" false) (mem "runNativePlannedPropRequests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "NativePropLeaf" false) (mem "runMergedNativeArms" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "probeBackendOf" false) (mem "probeBackendReady" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanModule" true) (mem "CustomPlan" true) (mem "GenPlan" false) (mem "PlanEnv" false) (mem "PlanError" true) (mem "PlanErrorReason" true) (mem "customPlansReachable" false) (mem "planErrorText" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false) (mem "preparePlannedPropRequests" false) (mem "streamPreparedPropRequests" false) (mem "PreparedPropRequest" true) (mem "PropHelper" true) (mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" true) (mem "filterProps" false) (mem "filterPropsByName" false) (mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false) (mem "propSeedValue" false))))
(DUse false (UseGroup ("tools" "prop_helpers") ((mem "PropHelpers" true) (mem "propHelpersForPlans" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRequest" true) (mem "EvalWorkerRows" true) (mem "emitEvalPropPrepared" false) (mem "emitEvalPropRow" false) (mem "emitEvalTestRow" false) (mem "emitEvalPropRows" false) (mem "emitEvalPropEnd" false) (mem "decodeEvalPropRows" false) (mem "decodeEvalPropPrefix" false) (mem "propFailureKindJson" false) (mem "startEvalPropWorker" false) (mem "takeEvalPropBootstrap" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "abortLine" false) (mem "testSeedRef" false) (mem "testPolicyRef" false) (mem "policyFlagArgs" false) (mem "seedAssignments" false) (mem "runUnderSeed" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "readPolicy" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" true) (mem "PinKind" true) (mem "TestExpectedFailure" true) (mem "TestPin" false) (mem "buildPinIndex" false) (mem "targetPin" false) (mem "validatePinNames" false))))
(DUse false (UseGroup ("tools" "test_pins_io") ((mem "loadPinContext" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradeProps" false) (mem "gradeTests" false) (mem "gradedPropPassed" false) (mem "gradedTestPassed" false) (mem "gradedPropRaw" false) (mem "gradedTestRaw" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "gradedTestStatus" false) (mem "gradedTestRawStatus" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "collectTests" false) (mem "runOneTestEnv" false) (mem "hasTests" false) (mem "uncapableExternsEnv" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "frontEnd" false) (mem "resDiagText" false) (mem "FrontInput" true) (mem "FrontDriveIn" true) (mem "FrontOutput" true) (mem "FrontPolicy" true) (mem "FrontProgram" true) (mem "FrontNaming" true) (mem "ChainSteps" true) (mem "siblingPairsOf" false) (mem "chainKeyOf" false) (mem "graphIdOf" false) (mem "savedTreeKeys" false) (mem "GraphId" true) (mem "desugaredModPairs" false) (mem "mkDiag" false) (mem "Severity" true) (mem "DiagId" true) (mem "loadErrorDiag" false) (mem "ppDiagOrBare" false) (mem "ppDiagCliSrc" false) (mem "ppDiagCliLines" false) (mem "srcLinesArr" false) (mem "parseErrDiag" false) (mem "Diag" true) (mem "diagIsError" false) (mem "diagIdKind" false) (mem "diagOfResError" false) (mem "hintResErrors" false) (mem "hintResErrorPairs" false) (mem "stdlibExportsReader" false) (mem "guardedFrontWalk" false) (mem "cjAllToJsonWith" false) (mem "abortEnvelopeFields" false))))
(DUse true (UseGroup ("support" "util") ((mem "rootsOrDefault" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "listLen" false) (mem "testFileSuffix" false) (mem "joinNl" false) (mem "isNonEmptyL" false) (mem "filterList" false) (mem "endsWith" false) (mem "splitOnChar" false) (mem "contains" false) (mem "joinWith" false) (mem "splitNl" false) (mem "startsWith" false) (mem "reverseL" false) (mem "anyList" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false) (mem "stageExit" false) (mem "failWith" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "internal" false) (mem "flag" false) (mem "flagValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false))))
(DUse false (UseGroup ("string") ((mem "replaceAll" false) (mem "trimAscii" false) (mem "split" false) (mem "words" false) (mem "indexOf" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "drop" false) (mem "unique" false) (mem "indexed" false) (mem "zipWith" false) (mem "somes" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "tcDiagGoalKey" false))))
(DTypeSig false "substringMatch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "substringMatch" ((PVar "needle") (PVar "haystack")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "haystack"))))
(DTypeSig true "runTest" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "runTest" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "coreP") (PVar "target") (PVar "roots")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "besideRuntime") (EVar "runtimeP")) (EVar "coreP"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `core.mdk` must be the one beside `runtime.mdk`, got `")) (EApp (EVar "$core.display") (EVar "coreP"))) (ELit (LString "`"))))) (DoExpr (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "renderTestReportError") (EVar "failure")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runTestUnderProfile") (EVar "options")) (EVar "report")) (EVar "runtimeP")) (EVar "target")) (EVar "roots")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prepareTarget" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Unit")))))))
(DFunDef false "prepareTarget" ((PVar "engines") (PVar "stdlibDir") (PVar "target")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le")))) (arm (PCon "None") () (EMatch (EApp (EVar "enginesReady") (EVar "engines")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EVar "engineNotReady") (EVar "target")) (EVar "m"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "target")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))
(DTypeSig false "enginesReady" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "enginesReady" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "enginesReady" ((PCons (PVar "engine") (PVar "rest"))) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendReady") (EVar "backend"))) (ELam (PWild) (EApp (EVar "enginesReady") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "enginesReady") (EVar "rest")))))
(DTypeSig false "engineNotReady" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "engineNotReady" ((PVar "target") (PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: medaka test ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))
(DTypeSig false "besideRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "besideRuntime" ((PVar "runtimeP") (PVar "coreP")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "coreP")) (ELit (LString "core.mdk"))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "coreP"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "runtimeP"))))))
(DTypeSig false "runTestUnderProfile" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "runTestUnderProfile" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "path") (PVar "roots")) (EMatch (EApp (EVar "readPreludeSources") (EApp (EVar "dirOf") (EVar "runtimeP"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EVar "readSource") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "source")) (EVar "path")) (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "e"))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "target") (ERecordCreate "TestTarget" ((fa "path" (EVar "path")) (fa "source" (EVar "source")) (fa "decls" (EApp (EVar "targetDesugared") (EVar "source"))) (fa "roots" (EVar "roots"))))) (DoLet false false (PVar "rule") (EApp (EApp (EVar "gateRuleFor") (EFieldAccess (EVar "options") "engines")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "exemptNotice") (EVar "rule")) (EVar "target"))) (DoExpr (EMatch (EApp (EVar "loadTargetPins") (EVar "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "pins")) () (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "True")) (EVar "inputs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveAll") (EVar "options")) (EVar "report")) (EApp (EVar "testPrelude") (EVar "inputs"))) (EVar "target")) (EVar "rule")) (EVar "pins")))))))))))))))
(DTypeSig false "holdTestPrelude" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "holdTestPrelude" ((PVar "report") (PVar "inputs")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "inputs"))) (DoLet false false (PVar "first") (EApp (EVar "not") (EApp (EVar "treesLoaded") (ELit LUnit)))) (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeElab") (EVar "inputs"))) (DoExpr (EIf (EBinOp "&&" (EVar "report") (EVar "first")) (EBlock (DoExpr (EApp (EVar "reportTestTrees") (EVar "verdict"))) (DoExpr (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "inputs")))))) (ELit LUnit)))))
(DTypeSig false "reportTestTrees" (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestTrees" ((PVar "verdict")) (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EVar "verdict"))))
(DTypeSig false "reportTestLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestLine" () (EApp (EApp (EVar "reportStaleLine") (EVar "failWith")) (EVar "None")))
(DTypeSig false "testDriveInputs" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DriveInputs"))))
(DFunDef false "testDriveInputs" ((PVar "sibling") (PVar "coreDecls")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "withHeldPrelude") (EVar "coreDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)))) (DoExpr (ERecordUpdate (EVar "held") ((fa "diSibling" (EVar "sibling")))))))
(DTypeSig false "loadTargetPins" (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "TargetPins")))))
(DFunDef false "loadTargetPins" ((PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadPinContext") (EFieldAccess (EVar "target") "path"))) (ELam ((PVar "context")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "validatePinNames") (EFieldAccess (EVar "context") "contextPins")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "propNamesOf") (EFieldAccess (EVar "target") "decls"))) (EApp (EVar "testNamesOf") (EFieldAccess (EVar "target") "decls")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "buildPinIndex") (EFieldAccess (EVar "context") "contextPins"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (ERecordCreate "TargetPins" ((fa "file" (EFieldAccess (EVar "context") "contextFile")) (fa "index" (EVar "index"))))))))))))
(DTypeSig false "typecheckExempt" (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "typecheckExempt" ((PVar "target")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source"))) (EVar "False") (EIf (EApp (EVar "isNewVehiclePath") (EFieldAccess (EVar "target") "path")) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (EApp (EVar "hasTests") (EFieldAccess (EVar "target") "decls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "GateRule" () ((variant "JudgeTypes" (ConPos)) (variant "JudgeTypesForBuild" (ConPos)) (variant "JudgeNames" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GateRule")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "JudgeTypes") (PCon "JudgeTypes")) () (EVar "True")) (arm (PTuple (PCon "JudgeTypesForBuild") (PCon "JudgeTypesForBuild")) () (EVar "True")) (arm (PTuple (PCon "JudgeNames") (PCon "JudgeNames")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "gateRuleFor" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "GateRule")))))
(DFunDef false "gateRuleFor" ((PVar "engines") (PVar "target")) (EIf (EApp (EVar "not") (EApp (EVar "typecheckExempt") (EVar "target"))) (EVar "JudgeTypes") (EIf (EApp (EVar "typecheckFirst") (EVar "engines")) (EVar "JudgeTypesForBuild") (EIf (EVar "otherwise") (EVar "JudgeNames") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isNewVehiclePath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isNewVehiclePath" ((PVar "target")) (EIf (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "hasVehicleSegment") (EVar "canon")) (EApp (EVar "underProjectTestDir") (EVar "canon"))) (EApp (EVar "underMedakaRepoTestDir") (EVar "canon"))))) (EVar "False")))
(DTypeSig false "hasVehicleSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasVehicleSegment" ((PVar "path")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterList") (ELam ((PVar "seg")) (EBinOp "||" (EBinOp "==" (EVar "seg") (ELit (LString "compiler"))) (EBinOp "==" (EVar "seg") (ELit (LString "stdlib")))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "path")))))
(DTypeSig false "underProjectTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underProjectTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "d"))) (EVar "False")))))
(DTypeSig false "underMedakaRepoTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underMedakaRepoTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "d"))) (ELit (LString "compiler/medaka.toml"))))))))
(DTypeSig false "exemptNotice" (TyFun (TyCon "GateRule") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "exemptNotice" ((PCon "JudgeNames") (PVar "target")) (EApp (EVar "ePutStrLn") (EApp (EVar "typecheckSkipNotice") (EVar "target"))))
(DFunDef false "exemptNotice" (PWild PWild) (ELit LUnit))
(DTypeSig false "typecheckFirst" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "typecheckFirst" ((PVar "engines")) (EApp (EVar "isSome") (EApp (EVar "compiledBuildName") (EVar "engines"))))
(DData Public "TestReportError" () ((variant "TestSetupError" (ConPos (TyCon "String"))) (variant "TestDiagnosticError" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) ())
(DTypeSig false "renderTestReportError" (TyFun (TyCon "TestReportError") (TyCon "String")))
(DFunDef false "renderTestReportError" ((PCon "TestSetupError" (PVar "text"))) (EVar "text"))
(DFunDef false "renderTestReportError" ((PCon "TestDiagnosticError" (PVar "triples"))) (EApp (EVar "joinNl") (EApp (EApp (EVar "flatMap") (EVar "renderFileErrors")) (EVar "triples"))))
(DTypeSig false "targetTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "targetTrust" ((PVar "target") (PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "heldEntryTrust") (EVar "target")) (EVar "stdlibDir"))) (arm (PCon "None") () (EApp (EApp (EVar "entryTrust") (EVar "target")) (EVar "stdlibDir")))))
(DTypeSig false "graphTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "graphTrust" ((PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "mods")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods")))))
(DTypeSig false "singleFileGate" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ProgramTrees"))))))))
(DFunDef false "singleFileGate" ((PVar "prelude") (PVar "target") (PCon "JudgeNames")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "guard") (EApp (EApp (EVar "internalGuardFor") (EFieldAccess (EVar "trust") "etTrusted")) (EFieldAccess (EVar "trust") "etClass"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "resolveProgramG2") (EVar "guard")) (EFieldAccess (EVar "prelude") "runtimeDecls")) (EFieldAccess (EVar "prelude") "coreDecls")) (EApp (EVar "targetDesugared") (EFieldAccess (EVar "target") "source"))) (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PVar "errs") () (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EFieldAccess (EVar "target") "path") (EFieldAccess (EVar "target") "source") (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EVar "errs"))))))))))))
(DFunDef false "singleFileGate" ((PVar "prelude") (PVar "target") PWild) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "rootId") (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "singlePairDrive") (EVar "prelude")) (ERecordUpdate (EVar "target") ((fa "decls" (EApp (EApp (EVar "frontUserDecls") (EVar "d")) (EFieldAccess (EVar "target") "decls")))))) (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EFieldAccess (EVar "prelude") "coreDecls"))) (fa "fiAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "fiTrusted" (EListLit)) (fa "fiClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass"))) (fa "fiRuntimeSrc" (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnCoreSrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontNamedFile") (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EVar "rootId")) (fa "fnStampedUnder" (ELit (LString "")))))) (ETuple (ELit (LString "")) (ELit (LString "")) (EApp (EVar "targetRaw") (EFieldAccess (EVar "target") "source"))))))))))) (DoLet false false (PVar "diags") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))) (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EFieldAccess (EVar "target") "path") (EFieldAccess (EVar "target") "source") (EVar "diags"))))) (EApp (EVar "Ok") (EFieldAccess (EVar "front") "foDriven"))))))
(DTypeSig false "livePreludeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "livePreludeOf" ((PVar "coreDecls") (PVar "userDecls")) (EIf (EApp (EVar "programIsCore") (EVar "userDecls")) (EListLit) (EVar "coreDecls")))
(DTypeSig false "resolveSingle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram"))))))
(DFunDef false "resolveSingle" ((PVar "runtimeDecls") (PVar "livePrelude") (PVar "rootId") (PVar "decls")) (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "livePrelude"))) (EVar "rootId")) (EVar "decls")))
(DTypeSig false "singleRootScope" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "singleRootScope" ((PVar "coreDecls") (PVar "target")) (EBlock (DoLet false false (PVar "rootId") (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "path"))))) (DoExpr (ETuple (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EFieldAccess (EVar "target") "decls")) (EVar "rootId")))))
(DTypeSig false "frontUserDecls" (TyFun (TyCon "FrontDriveIn") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "frontUserDecls" ((PVar "d") (PVar "fallback")) (EMatch (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved")) (arm (PCons (PTuple PWild (PVar "decls")) PWild) () (EVar "decls")) (arm (PList) () (EVar "fallback"))))
(DTypeSig false "singlePairDrive" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ProgramTrees") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "singlePairDrive" ((PVar "prelude") (PVar "target") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EVar "singleRootScope") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "rawM") (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "decls")))) (DoLet false false (PVar "driven") (EIf (EApp (EVar "programIsCore") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EVar "rootId")) (EFieldAccess (EVar "target") "decls")) (EVar "resolved"))) (DoLet false false (PTuple (PTuple (PVar "core") (PVar "modules")) (PVar "facts") PWild (PVar "report") (PVar "outputs")) (EApp (EApp (EVar "elaborateModulesMangledReport") (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawM"))) (EVar "driven"))) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EVar "livePrelude")) (fa "modules" (EVar "rawM"))))) (DoExpr (ETuple (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")))) (EVar "report") (EVar "outputs")))))
(DTypeSig false "singleDoctestPhase" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "singleDoctestPhase" ((PVar "phase")) (EBlock (DoLet false false (PVar "paths") (EUnOp "!" (EVar "modulePathMap"))) (DoLet false false (PVar "result") (EApp (EVar "phase") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "paths"))) (DoExpr (EVar "result"))))
(DTypeSig false "gatedDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ElabResult")))))))))))
(DFunDef false "gatedDrive" ((PVar "request") (PVar "walk") (PVar "sources") (PVar "mods") (PVar "written") (PVar "drive")) (EBlock (DoLet false false (PRec "TestTarget" ((rf "path" None) (rf "roots" None)) true) (EFieldAccess (EVar "request") "target")) (DoLet false false (PVar "inputs") (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs")) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EFieldAccess (EVar "inputs") "pnStdlibDir"))) (ELam ((PVar "d")) (EApp (EVar "drive") (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)) ((fa "diSibling" (EFieldAccess (EVar "walk") "rwSibling"))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EFieldAccess (EVar "walk") "rwTrusted")) (fa "fiClasses" (EFieldAccess (EVar "walk") "rwClasses")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "inputs") "pnCoreSrc")) (fa "fiPolicy" (EApp (EApp (EApp (EVar "DriveUnblockedOf") (EApp (EApp (EVar "chainKeyOf") (EVar "path")) (EVar "roots"))) (EVar "NoSteps")) (EVar "written"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (EApp (EApp (EVar "unlessRefused") (EFieldAccess (EVar "front") "foDriven")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EFieldAccess (EVar "front") "foDiags"))))))
(DTypeSig false "loadFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "TestReportError"))))))
(DFunDef false "loadFailure" ((PVar "stdlibDir") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readSource") (EVar "target")))) (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "file") (EVar "src") (EListLit (EVar "d"))))))))
(DTypeSig false "diagnosticGate" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "Option") (TyCon "TestReportError")))))
(DFunDef false "diagnosticGate" ((PVar "sources") (PVar "results")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))) (EVar "ds")))) (EVar "results"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples")))) (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EVar "triples"))) (EVar "None")))))
(DTypeSig false "renderFileErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EVar "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path")))) (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig false "typecheckGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typecheckGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "typecheckGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig false "typecheckGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typecheckGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "type error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires it to `medaka check` first:"))))
(DTypeSig false "nameGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "nameGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig false "nameGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nameGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires its names to resolve, as `medaka check` reports:"))))
(DTypeSig false "gateRefusal" (TyFun (TyCon "GateRule") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TestReportError") (TyCon "String")))))
(DFunDef false "gateRefusal" ((PVar "rule") (PVar "target") (PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "renderTestReportError") (EVar "err"))) (DoLet false false (PVar "namesOnly") (EMatch (EVar "rule") (arm (PCon "JudgeTypes") () (EVar "False")) (arm (PCon "JudgeTypesForBuild") () (EApp (EVar "namesAlone") (EVar "err"))) (arm (PCon "JudgeNames") () (EVar "True")))) (DoExpr (EIf (EVar "namesOnly") (EApp (EApp (EVar "nameGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text")) (EApp (EApp (EVar "typecheckGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text"))))))
(DTypeSig false "namesAlone" (TyFun (TyCon "TestReportError") (TyCon "Bool")))
(DFunDef false "namesAlone" ((PCon "TestSetupError" PWild)) (EVar "False"))
(DFunDef false "namesAlone" ((PCon "TestDiagnosticError" (PVar "triples"))) (EMatch (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples"))) (arm (PList) () (EVar "False")) (arm (PVar "errors") () (EApp (EApp (EVar "all") (EVar "isNameDiag")) (EVar "errors")))))
(DTypeSig false "isNameDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameDiag" ((PCon "Diag" PWild (PVar "ident") PWild PWild PWild PWild)) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "ident")) (ELit (LString "resolve"))))
(DTypeSig false "exemptResolveGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError"))))))))
(DFunDef false "exemptResolveGate" ((PVar "stdlibDir") (PVar "sources") (PVar "mods") (PVar "written")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EVar "errs"))))) (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "written"))))))
(DTypeSig false "examplesResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "String") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram")))))))))
(DFunDef false "examplesResolved" ((PVar "walk") (PVar "written") (PVar "stdlibDir") (PVar "batch")) (EApp (EApp (EApp (EVar "examplesJudged") (EVar "stdlibDir")) (EVar "batch")) (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written"))))
(DTypeSig false "injectedResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "injectedResolved" (PWild (PVar "written") (PList)) (EVar "written"))
(DFunDef false "injectedResolved" ((PVar "walk") (PVar "written") (PVar "synthDecls")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedModules") (EVar "written"))) (arm (PCons (PTuple PWild (PVar "entryDecls")) PWild) () (EApp (EApp (EApp (EVar "resolveLastAgain") (EVar "walk")) (EVar "written")) (EBinOp "++" (EVar "entryDecls") (EVar "synthDecls")))) (arm (PList) () (EVar "written"))))
(DTypeSig false "singleExamplesResolved" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))
(DFunDef false "singleExamplesResolved" ((PVar "prelude") (PVar "target") (PVar "examples")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "batch") (EApp (EApp (EVar "doctestBatch") (EFieldAccess (EVar "target") "decls")) (EVar "examples"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "walk") (ERecordUpdate (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) ((fa "rwAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "rwClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass")))))) (DoExpr (EApp (EApp (EApp (EVar "examplesJudged") (EVar "stdlibDir")) (EVar "batch")) (ELam ((PVar "synthDecls")) (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EVar "synthDecls"))))))))
(DTypeSig false "examplesJudged" (TyFun (TyCon "String") (TyFun (TyCon "DoctestBatch") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "ResolvedProgram"))) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))
(DFunDef false "examplesJudged" ((PVar "stdlibDir") (PVar "batch") (PVar "resolve")) (EMatch (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")) (arm (PList) () (ETuple (EVar "batch") (EVar "None"))) (arm (PVar "synthDecls") () (EBlock (DoLet false false (PVar "resolved") (EApp (EVar "resolve") (EVar "synthDecls"))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EVar "entryResErrors") (EVar "resolved")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EVar "withLineErrors") (EApp (EApp (EVar "resErrorLines") (EFieldAccess (EVar "batch") "examples")) (EVar "errors"))) (EFieldAccess (EVar "batch") "examples")) (EFieldAccess (EVar "batch") "bindings"))) (DoLet false false (PVar "whole") (EBinOp "==" (EApp (EApp (EVar "map") (EVar "isOk")) (EVar "judged")) (EApp (EApp (EVar "map") (EVar "isOk")) (EFieldAccess (EVar "batch") "bindings")))) (DoExpr (ETuple (ERecordUpdate (EVar "batch") ((fa "bindings" (EVar "judged")))) (EIf (EVar "whole") (EApp (EVar "Some") (EVar "resolved")) (EVar "None"))))))))
(DTypeSig false "entryResErrors" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "entryResErrors" ((PVar "resolved")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedErrorsByModule") (EVar "resolved"))) (arm (PCons (PTuple PWild (PVar "errs")) PWild) () (EVar "errs")) (arm (PList) () (EListLit))))
(DTypeSig false "resErrorLines" (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "resErrorLines" ((PVar "examples") (PVar "errs")) (EBlock (DoLet false false (PVar "located") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EListLit (ETuple (EVar "line") (EApp (EVar "resErrorText") (EVar "e"))))) (arm (PCon "None") () (EListLit))))) (EVar "errs"))) (DoLet false false (PVar "unlocated") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "ex")) (ETuple (EApp (EVar "exampleLine") (EVar "ex")) (EApp (EVar "resErrorText") (EVar "e"))))) (EVar "examples")))))) (EVar "errs"))) (DoExpr (EApp (EVar "firstMessagePerLine") (EBinOp "++" (EVar "located") (EVar "unlocated"))))))
(DTypeSig false "resErrorText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorText" ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error: ")) (EApp (EVar "$core.display") (EApp (EVar "resDiagText") (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "typecheckSkipNotice" (TyFun (TyCon "TestTarget") (TyCon "String")))
(DFunDef false "typecheckSkipNotice" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: typechecking was skipped for ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "target") "path"))) (ELit (LString ": it declares "))) (EApp (EVar "$core.display") (EApp (EVar "skipReasonDecls") (EFieldAccess (EVar "target") "decls")))) (ELit (LString " and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "target") "path"))) (ELit (LString "`"))))
(DTypeSig false "compiledBuildName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyApp (TyCon "Option") (TyCon "Engine"))))
(DFunDef false "compiledBuildName" ((PVar "engines")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "NativeProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngNative")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "WasmProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngWasm")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "VmProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngVm")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "skipReasonDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "skipReasonDecls" ((PVar "userDecls")) (EIf (EBinOp "&&" (EApp (EVar "hasTests") (EVar "userDecls")) (EApp (EVar "hasProps") (EVar "userDecls"))) (ELit (LString "`test \"…\"` and `prop \"…\"` decls")) (EIf (EApp (EVar "hasTests") (EVar "userDecls")) (ELit (LString "`test \"…\"` decls")) (EIf (EVar "otherwise") (ELit (LString "`prop \"…\"` decls")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "filterMatchedNothing" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "filterMatchedNothing" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "filterMatchedNothing" ((PCon "Some" (PVar "sub")) (PVar "target")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterExamplesByName") (EApp (EVar "Some") (EVar "sub"))) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterPropsByName") (EApp (EVar "Some") (EVar "sub"))) (EApp (EVar "filterProps") (EFieldAccess (EVar "target") "decls"))))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterTestsByName") (EApp (EVar "Some") (EVar "sub"))) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source")))))))
(DData Private "WrittenProgram" () ((variant "WrittenProgram" (ConNamed (field "runtime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DData Private "ProgramTrees" () ((variant "ProgramTrees" (ConNamed (field "written" (TyCon "WrittenProgram")) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "facts" (TyCon "ProgramFacts"))))) ())
(DData Private "HelperValidation" () ((variant "HelperValidation" (ConNamed (field "trees" (TyCon "ProgramTrees")) (field "helpers" (TyApp (TyCon "List") (TyCon "PropHelper"))) (field "rejected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fault" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "DoctestTrees" () ((variant "DtPair" (ConPos (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (variant "DtSingle" (ConPos (TyCon "TestPrelude") (TyCon "TestTarget") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))) ())
(DTypeAlias false "Prepared" () (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))
(DData Private "TestPrelude" () ((variant "TestPrelude" (ConNamed (field "inputs" (TyCon "PreludeInputs")) (field "runtimeDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "coreDecls" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig false "testPrelude" (TyFun (TyCon "PreludeInputs") (TyCon "TestPrelude")))
(DFunDef false "testPrelude" ((PVar "inputs")) (EBlock (DoLet false false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (DoLet false false (PVar "coreDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (DoExpr (ERecordCreate "TestPrelude" ((fa "inputs" (EVar "inputs")) (fa "runtimeDecls" (EVar "runtimeDecls")) (fa "coreDecls" (EVar "coreDecls")))))))
(DData Private "TreeUse" () ((variant "TreesUnread" (ConPos)) (variant "TreesAsWritten" (ConPos)) (variant "TreesWithExamples" (ConPos))) ())
(DImpl true "Eq" ((TyCon "TreeUse")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TreesUnread") (PCon "TreesUnread")) () (EVar "True")) (arm (PTuple (PCon "TreesAsWritten") (PCon "TreesAsWritten")) () (EVar "True")) (arm (PTuple (PCon "TreesWithExamples") (PCon "TreesWithExamples")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "treeUseOf" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyCon "TreeUse")))))
(DFunDef false "treeUseOf" ((PVar "engines") (PVar "target") (PVar "examples")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "TreesUnread") (EIf (EBinOp "&&" (EApp (EVar "hasInterpEngine") (EVar "engines")) (EApp (EVar "isNonEmptyL") (EVar "examples"))) (EVar "TreesWithExamples") (EIf (EVar "otherwise") (EVar "TreesAsWritten") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "StdlibTrees" () ((variant "FromShippedFiles" (ConPos)) (variant "FromSource" (ConPos))) ())
(DData Private "MultiRequest" () ((variant "MultiRequest" (ConNamed (field "prelude" (TyCon "TestPrelude")) (field "target" (TyCon "TestTarget")) (field "rule" (TyCon "GateRule")) (field "treeUse" (TyCon "TreeUse")) (field "batch" (TyCon "DoctestBatch")) (field "stdlibTrees" (TyCon "StdlibTrees")) (field "held" (TyCon "Bool"))))) ())
(DTypeSig false "shippedTrees" (TyFun (TyCon "MultiRequest") (TyApp (TyCon "Option") (TyCon "PreludeInputs"))))
(DFunDef false "shippedTrees" ((PVar "request")) (EMatch (EFieldAccess (EVar "request") "stdlibTrees") (arm (PCon "FromShippedFiles") () (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs"))) (arm (PCon "FromSource") () (EVar "None"))))
(DTypeSig false "heldByGroup" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "heldByGroup" ((PVar "options") (PVar "target")) (EMatch (ETuple (EFieldAccess (EVar "options") "engines") (EFieldAccess (EVar "options") "filter")) (arm (PTuple (PList (PVar "engine")) (PCon "None")) () (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EBinOp "&&" (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EApp (EApp (EApp (EApp (EVar "testsHeldByGroup") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))) (arm (PCon "None") () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "prepareMulti" (TyFun (TyCon "MultiRequest") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyTuple (TyCon "Prepared") (TyCon "DoctestBatch"))))))
(DFunDef false "prepareMulti" ((PVar "request")) (EBlock (DoLet false false (PRec "TestTarget" ((rf "path" None) (rf "roots" None)) true) (EFieldAccess (EVar "request") "target")) (DoLet false false (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "stdlibDir")) (rf "pnRuntimeSrc" None) (rf "pnCoreSrc" None)) true) (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs")) (DoLet false false (PTuple (PVar "loaded") (PVar "sources")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-load"))) (EVar "path")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesNotesE") (EApp (EApp (EVar "shippedModuleParser") (ELam ((PVar "msg")) (EApp (EVar "reportTestLine") (EApp (EVar "Some") (EVar "msg"))))) (EApp (EVar "shippedTrees") (EVar "request")))) (EApp (EVar "Ref") (EVar "omEmpty"))) (ELam (PWild) (EVar "None"))) (EVar "path")) (EVar "roots"))))) (DoExpr (EMatch (EVar "loaded") (arm (PCon "Err" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "path")) (EVar "le")))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods")))) (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "graphTrust") (EVar "path")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "False")) (EVar "trusted")) (EVar "classes")) (EVar "sibling")) (EVar "pnRuntimeSrc")) (EVar "pnCoreSrc"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PTuple (PVar "batch") (PVar "injectedProgram")) (EApp (EApp (EApp (EApp (EVar "examplesResolved") (EVar "walk")) (EVar "written")) (EVar "stdlibDir")) (EFieldAccess (EVar "request") "batch"))) (DoLet false false (PVar "prepared") (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "request") "rule") (EVar "JudgeNames")) (EFieldAccess (EVar "request") "held")) (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesUnread"))) (EApp (EApp (EVar "unlessRefused") (EApp (EVar "preparedPair") (EVar "unreadTrees"))) (EApp (EApp (EApp (EApp (EVar "exemptResolveGate") (EVar "stdlibDir")) (EVar "sources")) (EVar "mods")) (EVar "written"))) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (EIf (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesWithExamples")) (ELit (LString "check")) (ELit (LString "elaborate")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateFor") (EVar "request")) (EVar "walk")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings"))) (EVar "injectedProgram")))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "work")) (ETuple (EVar "work") (EVar "batch")))) (EVar "prepared")))))))))
(DTypeSig false "unlessRefused" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")))))
(DFunDef false "unlessRefused" (PWild (PCon "Some" (PVar "err"))) (EApp (EVar "Err") (EVar "err")))
(DFunDef false "unlessRefused" ((PVar "value") (PCon "None")) (EApp (EVar "Ok") (EVar "value")))
(DTypeSig false "elaborateFor" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Prepared")))))))))))
(DFunDef false "elaborateFor" ((PVar "request") (PVar "walk") (PVar "sources") (PVar "mods") (PVar "written") (PVar "synthDecls") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "prelude") (EFieldAccess (EVar "request") "prelude")) (DoLet false false (PVar "rawModules") (EApp (EVar "desugaredModPairs") (EVar "mods"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesWithExamples")) (EBlock (DoLet false false (PVar "drive") (EApp (EApp (EApp (EVar "recordingTestDrive") (EVar "request")) (EVar "walk")) (EVar "mods"))) (DoLet false false (PVar "verbatim") (EApp (EVar "drive") (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawModules")))) (DoLet false false (PVar "injected") (ELam (PWild) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "injected"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "forceInjected") (EVar "prelude")) (EVar "walk")) (EVar "drive")) (EVar "mods")) (EVar "synthDecls")) (EVar "written")) (EVar "injectedProgram")))))) (DoExpr (EApp (EApp (EVar "map") (ELam (PWild) (EVar "injected"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "request")) (EVar "walk")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "verbatim"))))) (EBlock (DoLet false false (PVar "drive") (EApp (EApp (EApp (EVar "oneShotElab") (EVar "request")) (EVar "walk")) (EVar "mods"))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "walk")) (EVar "rawModules"))) (DoExpr (EMatch (EFieldAccess (EVar "request") "rule") (arm (PCon "JudgeNames") () (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "exemptResolveGate") (EVar "stdlibDir")) (EVar "sources")) (EVar "mods")) (EVar "written")) (arm (PCon "Some" (PVar "err")) () (EApp (EVar "Err") (EVar "err"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "elaborated") PWild PWild) (EApp (EVar "drive") (EVar "written"))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "preparedPair") (EApp (EVar "Ok") (EApp (EVar "trees") (EVar "elaborated")))))))))))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PVar "elaborated")) (EApp (EVar "preparedPair") (EApp (EApp (EApp (EVar "option") (EVar "unelaboratedTrees")) (ELam ((PVar "e")) (EApp (EVar "Ok") (EApp (EVar "trees") (EVar "e"))))) (EVar "elaborated"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "request")) (EVar "walk")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "drive")))))))))))
(DTypeSig false "oneShotElab" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "oneShotElab" ((PVar "request") (PVar "walk") (PVar "mods") (PVar "resolved")) (EBlock (DoLet false false (PVar "coreDecls") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "decls") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PVar "valueMain") (EApp (EApp (EVar "valueMainCandidate") (EVar "coreDecls")) (EVar "decls"))) (DoLet false false (PVar "inputs") (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "walk") "rwSibling")) (EVar "coreDecls"))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "mods")) (EVar "resolved"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "savedTreeKeys") (EApp (EVar "omKeys") (EVar "seeded"))) (EVar "mods")) (EVar "resolved")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "inputs")) (EVar "valueMain")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved")))))))
(DTypeSig false "seedTestTrees" (TyFun (TyCon "MultiRequest") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "seedTestTrees" ((PVar "request") (PVar "mods") (PVar "resolved")) (EMatch (EApp (EVar "shippedTrees") (EVar "request")) (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "inputs")) () (EBlock (DoLet false false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EFieldAccess (EFieldAccess (EVar "request") "target") "path")) (EFieldAccess (EFieldAccess (EVar "request") "target") "roots")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "seedStdlibTreeFiles") (EVar "failWith")) (EVar "inputs")) (EVar "owned")) (EVar "mods")) (EApp (EVar "resolvedModules") (EVar "resolved"))))))))
(DTypeSig false "treesOfElab" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ElabResult") (TyCon "ProgramTrees"))))))
(DFunDef false "treesOfElab" ((PVar "prelude") (PVar "walk") (PVar "rawModules") (PVar "elaborated")) (EBlock (DoLet false false (PVar "sibling") (EFieldAccess (EVar "walk") "rwSibling")) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EFieldAccess (EVar "prelude") "coreDecls")) (fa "modules" (EVar "rawModules"))))) (DoLet false false (PTuple (PVar "core") (PVar "modules")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EVar "sibling")) (ETuple (EFieldAccess (EVar "elaborated") "erCore") (EFieldAccess (EVar "elaborated") "erModules")))) (DoLet false false (PVar "facts") (EApp (EApp (EVar "withSibling") (EVar "sibling")) (EApp (EVar "factsOfElab") (EVar "elaborated")))) (DoExpr (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")))))))
(DTypeSig false "unelaboratedTrees" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))
(DFunDef false "unelaboratedTrees" () (EApp (EVar "Err") (ELit (LString "medaka test: internal error: a graph resolve rejected has no elaborated trees"))))
(DTypeAlias false "TestTreeDrive" () (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DTypeSig false "recordingTestDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "TestTreeDrive")))))
(DFunDef false "recordingTestDrive" ((PVar "request") (PVar "walk") (PVar "mods")) (EBlock (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EFieldAccess (EVar "request") "target") "path")) (EFieldAccess (EFieldAccess (EVar "request") "target") "roots"))) (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PVar "keys") (EMatch (EFieldAccess (EVar "held") "value") (arm (PCon "Some" (PVar "before")) () (EVar "before")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "mods")) (EVar "resolved"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "RecordingWithTrees") (EFieldAccess (EApp (EVar "graphIdOf") (EVar "mods")) "giSteps")) (EVar "seeded"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "held")) (EApp (EVar "Some") (EVar "first")))) (DoExpr (EVar "first")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "walk") "rwSibling")) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EVar "valueMain")) (EVar "chainKey")) (EVar "keys")) (EVar "resolved"))))))))
(DTypeSig false "preparedPair" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyCon "Prepared")))
(DFunDef false "preparedPair" ((PVar "pair")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EVar "omEmpty"))) (DoExpr (EVar "pair")))))
(DTypeSig false "injectedExampleDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "injectedExampleDiags" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "exampleDiagLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "exampleDiagLines" ((PVar "perMod")) (EMatch (EApp (EVar "reverseL") (EVar "perMod")) (arm (PCons (PTuple PWild (PTuple (PVar "errs") PWild)) PWild) () (EApp (EVar "firstMessagePerLine") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "TcDiag" PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (PVar "msg") PWild PWild) () (EListLit (ETuple (EVar "line") (EVar "msg")))) (arm PWild () (EListLit))))) (EVar "errs")))) (arm (PList) () (EVar "omEmpty"))))
(DTypeSig false "firstMessagePerLine" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "firstMessagePerLine" ((PVar "lineMsgs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "line") (PVar "msg"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "line"))) (EVar "msg")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "lineMsgs")))
(DTypeSig false "forceInjected" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "TestTreeDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))))))))
(DFunDef false "forceInjected" ((PVar "prelude") (PVar "walk") (PVar "drive") (PVar "mods") (PVar "synthDecls") (PVar "written") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "injected") (EApp (EApp (EVar "injectIntoLast") (EVar "synthDecls")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PVar "resolved") (EMatch (EVar "injectedProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written")) (EVar "synthDecls"))))) (DoLet false false (PTuple (PVar "elab") PWild PWild) (EApp (EApp (EVar "drive") (EVar "False")) (EVar "resolved"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EApp (EVar "exampleDiagLines") (EFieldAccess (EVar "elab") "erPerModule")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "walk")) (EVar "injected")) (EVar "elab"))))))
(DTypeSig false "phaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyFun (TyCon "Prepared") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))))
(DFunDef false "phaseTrees" ((PVar "engines") (PVar "target") (PVar "prepared")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "unreadTrees") (EApp (EVar "prepared") (ELit LUnit))))
(DTypeSig false "treesUnread" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "treesUnread" ((PVar "engines") (PVar "userDecls")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EVar "engines"))) (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls")))))
(DTypeSig false "hasInterpEngine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "hasInterpEngine" ((PList)) (EVar "False"))
(DFunDef false "hasInterpEngine" ((PCons (PCon "EngInterp") PWild)) (EVar "True"))
(DFunDef false "hasInterpEngine" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasInterpEngine") (EVar "rest")))
(DTypeSig false "unreadTrees" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))
(DFunDef false "unreadTrees" () (EApp (EVar "Err") (ELit (LString "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"))))
(DTypeSig false "prepareSingle" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyTuple (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))))
(DFunDef false "prepareSingle" ((PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EVar "singleRootScope") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EVar "livePrelude")) (fa "modules" (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "decls"))))))) (DoExpr (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EVar "helperElaboration") (EVar "written")) (EListLit)))))))
(DTypeSig false "perfRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))))
(DFunDef false "perfRow" ((PVar "label") (PVar "ops") (PVar "work")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EApp (EVar "perfEnabled") (ELit LUnit))) (EVar "label")) (EBinOp "-" (EApp (EVar "now") (ELit LUnit)) (EVar "t0"))) (EVar "ops"))) (DoExpr (EVar "result"))))
(DTypeSig false "planProps" (TyFun (TyCon "TestTarget") (TyFun (TyCon "ProgramTrees") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyTuple (TyCon "PlanEnv") (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))))
(DFunDef false "planProps" ((PVar "target") (PVar "trees") (PVar "requests")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EFieldAccess (EFieldAccess (EVar "trees") "written") "modules")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "modules") (EApp (EVar "planModules") (EVar "trees"))) (DoLet false false (PVar "props") (EApp (EApp (EVar "elaboratedRootProps") (EFieldAccess (EVar "trees") "modules")) (EFieldAccess (EVar "target") "decls"))) (DoExpr (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "prop-plan"))) (EVar "root")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "preparePlannedPropRequests") (EVar "root")) (EVar "modules")) (EVar "requests")) (EVar "props")))))))
(DTypeSig false "driveAll" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "driveAll" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "rule") (PVar "pins")) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveMulti") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "rule")) (EVar "pins")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "singleFileGate") (EVar "prelude")) (EVar "target")) (EVar "rule")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "gateRefusal") (EVar "rule")) (EVar "target")) (EVar "err")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "held")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveSingle") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "held")) (EVar "pins")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "driveMulti" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "driveMulti" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "rule") (PVar "pins")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "allExamples") (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source"))) (DoLet false false (PVar "batch") (EApp (EApp (EVar "doctestBatch") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EVar "allExamples")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "heldByGroup") (EVar "options")) (EVar "target"))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "rule" (EVar "rule")) (fa "treeUse" (EApp (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "allExamples"))) (fa "batch" (EVar "batch")) (fa "stdlibTrees" (EVar "FromShippedFiles")) (fa "held" (EVar "held")))))) (DoExpr (EMatch (EVar "gated") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "gateRefusal") (EVar "rule")) (EVar "target")) (EVar "err")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "judged"))) () (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EVar "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "options")) (EVar "report")) (EVar "target")) (EApp (EVar "DtPair") (EVar "trees"))) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeReport") (EVar "options")) (EVar "target")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))))
(DTypeSig false "driveSingle" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "driveSingle" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "held") (PVar "pins")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EVar "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PTuple (PVar "batch") (PVar "examplesProgram")) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "prelude")) (EVar "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EVar "singleDoctestPhase") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "options")) (EVar "report")) (EVar "target")) (EApp (EApp (EApp (EVar "DtSingle") (EVar "prelude")) (EVar "target")) (EVar "examplesProgram"))) (EVar "merged")) (EVar "batch"))))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged")))) (ETuple (EVar "True") (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeReport") (EVar "options")) (EVar "target")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))
(DTypeSig false "runLaterPhases" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Tally"))))))))))))
(DFunDef false "runLaterPhases" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "pins") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (ERecordCreate "EngineRows" ((fa "merged" (EVar "merged")) (fa "worker" (EVar "worker"))))) (DoLet false false (PTuple (PVar "propsOk") (PVar "props")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "pins")) (EVar "rows"))) (DoExpr (ETuple (EBinOp "&&" (EVar "propsOk") (EVar "testsOk")) (EListLit (EVar "props") (EVar "tests"))))))
(DTypeSig false "laterPhaseRows" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")))))))))))
(DFunDef false "laterPhaseRows" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (ERecordCreate "EngineRows" ((fa "merged" (EVar "merged")) (fa "worker" (EVar "worker"))))) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "rows"))) (DoExpr (ETuple (EApp (EApp (EVar "gradeProps") (EVar "pins")) (EVar "props")) (EApp (EApp (EVar "gradeTests") (EVar "pins")) (EApp (EVar "testRowsForPins") (EVar "tests")))))))
(DTypeSig false "closeReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "closeReport" ((PVar "options") (PVar "target") (PVar "ok") (PVar "tallies")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "target") "path")) (EVar "tallies"))) (DoExpr (EApp (EVar "seedHintUnless") (EVar "ok")))))
(DTypeSig false "singlePhaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))))))))
(DFunDef false "singlePhaseTrees" ((PVar "engines") (PVar "prelude") (PVar "target") (PVar "held")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "unreadTrees") (EMatch (EVar "held") (arm (PCon "Some" (PVar "trees")) () (EApp (EVar "Ok") (EVar "trees"))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "fst") (EApp (EApp (EVar "prepareSingle") (EVar "prelude")) (EVar "target"))))))))
(DTypeSig false "mergingEngine" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "Engine")))))))
(DFunDef false "mergingEngine" ((PVar "options") (PVar "target") (PVar "pins") (PVar "batch")) (EMatch (EFieldAccess (EVar "options") "engines") (arm (PList (PVar "engine")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "probeBackendOf") (EVar "engine"))) (EApp (EVar "not") (EApp (EVar "programIsCore") (EFieldAccess (EVar "target") "decls")))) (EBinOp "/=" (EApp (EVar "baseOf") (EFieldAccess (EVar "target") "path")) (ELit (LString "core.mdk")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EVar "exampleExpected") (EVar "e"))))) (EFieldAccess (EVar "batch") "examples")))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EApp (EVar "nativeProbeCount") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "batch")) (ELit (LInt 2)))))) (EApp (EVar "Some") (EVar "engine"))) (arm PWild () (EVar "None"))))
(DTypeSig false "nativeProbeCount" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "DoctestBatch") (TyCon "Int")))))))
(DFunDef false "nativeProbeCount" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "batch")) (EBlock (DoLet false false (PVar "doctests") (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "tests") (EMatch (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (arm (PCon "Some" (PTuple PWild (PVar "pinned"))) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "pinned")))) (arm (PCon "None") () (ELit (LInt 0))))) (DoLet false false (PVar "props") (EIf (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "+" (EBinOp "+" (EVar "doctests") (EVar "tests")) (EVar "props")))))
(DTypeSig false "runsTests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "runsTests" ((PVar "options") (PVar "target")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "options") "phases") (EVar "PropsAndTests")) (EApp (EVar "hasTests") (EFieldAccess (EVar "target") "decls"))))
(DTypeSig false "runsLaterPhases" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "runsLaterPhases" ((PVar "options") (PVar "target")) (EBinOp "||" (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))))
(DTypeSig false "nativeTestArmsOf" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))))
(DFunDef false "nativeTestArmsOf" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine")) (EIf (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "pins")) (EApp (EApp (EVar "filterTestsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))) (EVar "None")))
(DTypeSig false "multiNativeRuns" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))))))
(DFunDef false "multiNativeRuns" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EApp (EApp (EApp (EApp (EVar "mergingEngine") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "batch"))) (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "batch")))
(DTypeSig false "singleNativeRuns" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))) (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))
(DFunDef false "singleNativeRuns" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EBlock (DoLet false false (PVar "merging") (EApp (EApp (EApp (EApp (EVar "mergingEngine") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "batch"))) (DoLet false false (PVar "early") (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "merging")) (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target"))) (EApp (EVar "Some") (EApp (EVar "trees") (ELit LUnit))) (EVar "None"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EVar "merging")) (EVar "options")) (EVar "target")) (EVar "pins")) (EApp (EApp (EVar "optionOr") (EVar "unreadTrees")) (EVar "early"))) (EVar "batch"))) (DoExpr (ETuple (EVar "early") (EVar "merged")))))
(DTypeSig false "nativeRunsFor" (TyFun (TyApp (TyCon "Option") (TyCon "Engine")) (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))
(DFunDef false "nativeRunsFor" ((PVar "merging") (PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EApp (EApp (EVar "$core.andThen") (EVar "merging")) (ELam ((PVar "engine")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendOf") (EVar "engine"))) (ELam ((PVar "backend")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runMergedNativeArms") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EFieldAccess (EVar "target") "decls")) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (EApp (EVar "Some") (EVar "batch")) (EVar "None"))) (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "nativePropPhase") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "trees")))))))))
(DTypeSig false "nativePropPhase" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "NativePropLeaf") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "nativePropPhase" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "trees") (PVar "leaf")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "program")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledPropRows") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "leaf")) (EVar "program")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nativePropRowsOr" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))
(DFunDef false "nativePropRowsOr" ((PList (PVar "engine")) (PVar "native") (PVar "run")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild (PVar "rows") PWild PWild)) () (EVar "rows")) (arm (PCon "None") () (EApp (EVar "run") (ELit LUnit)))))
(DFunDef false "nativePropRowsOr" (PWild PWild (PVar "run")) (EApp (EVar "run") (ELit LUnit)))
(DData Private "EngineRows" () ((variant "EngineRows" (ConNamed (field "merged" (TyApp (TyCon "Option") (TyCon "NativeArmResults"))) (field "worker" (TyCon "EvalWorkerRows"))))) ())
(DTypeSig false "armResultsFor" (TyFun (TyCon "Engine") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))
(DFunDef false "armResultsFor" ((PVar "engine") (PCon "Some" (PAs "arms" (PCon "NativeArmResults" (PVar "backend") PWild PWild PWild PWild)))) (EIf (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "engine")) (EApp (EVar "Some") (EVar "backend"))) (EApp (EVar "Some") (EVar "arms")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "armResultsFor" (PWild PWild) (EVar "None"))
(DTypeSig true "filterMatchedNothingText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "filterMatchedNothingText" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": --filter matched no doctests, props, or `test \"…\"` decls"))))
(DTypeSig false "filterMatchedNothingNotice" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "filterMatchedNothingNotice" ((PVar "target")) (EApp (EVar "ePutStrLn") (EApp (EVar "filterMatchedNothingText") (EVar "target"))))
(DTypeSig false "filterExamplesByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyCon "Example")))))
(DFunDef false "filterExamplesByName" ((PCon "None") (PVar "examples")) (EVar "examples"))
(DFunDef false "filterExamplesByName" ((PCon "Some" (PVar "sub")) (PVar "examples")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ex")) (EApp (EApp (EVar "substringMatch") (EVar "sub")) (EApp (EVar "exampleInput") (EVar "ex"))))) (EVar "examples")))
(DTypeSig false "runDoctests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))
(DFunDef false "runDoctests" ((PVar "options") (PVar "report") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "running doctests in ")) (EFieldAccess (EVar "target") "path")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (ELit (LString "  (no doctests found)")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (ETuple (EVar "True") (EVar "noTally"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "runEngines") (EFieldAccess (EVar "options") "engines")) (EVar "report")) (EFieldAccess (EVar "target") "path")) (ELam ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "trees")) (EVar "merged")) (EVar "batch")))))))))
(DTypeSig false "runEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEngines" ((PList (PVar "engine")) (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine"))))
(DFunDef false "runEngines" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "engines")) (EVar "report")) (EVar "path")) (EVar "run")))
(DTypeSig false "runEnginesTagged" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEnginesTagged" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EVar "True") (EVar "noTally"))) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PTuple (PVar "ok") (PVar "tally")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine")))) (DoLet false false (PTuple (PVar "restOk") (PVar "restTally")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "&&" (EVar "ok") (EVar "restOk")) (EApp (EApp (EVar "tallyAdd") (EVar "tally")) (EVar "restTally")))))))) (EApp (EVar "go") (EVar "engines"))))
(DTypeSig false "runChosenOn" (TyFun (TyCon "Engine") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "runChosenOn" ((PVar "engine") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EVar "runChosen") (EVar "trees")) (EVar "batch"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EVar "compiledDoctests") (EVar "engine")) (EVar "backend")) (EVar "target")) (EVar "merged")) (EVar "batch")))))
(DTypeSig false "compiledDoctests" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "compiledDoctests" ((PVar "engine") (PVar "backend") (PVar "target") (PVar "merged") (PVar "batch")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild (PVar "result") PWild PWild PWild)) () (EVar "result")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runNativeDoctests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EFieldAccess (EVar "target") "decls")) (EVar "batch")))))
(DTypeSig false "runChosen" (TyFun (TyCon "DoctestTrees") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult")))))
(DFunDef false "runChosen" ((PCon "DtPair" (PCon "Err" (PVar "e"))) (PVar "batch")) (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Err") (EVar "e"))) (EVar "batch")))
(DFunDef false "runChosen" ((PCon "DtPair" (PCon "Ok" (PVar "trees"))) (PVar "batch")) (EBlock (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))) (DoExpr (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EFieldAccess (EVar "injectedExampleDiags") "value")) (EVar "batch"))))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "batch")))))
(DFunDef false "runChosen" ((PCon "DtSingle" (PVar "prelude") (PVar "target") (PVar "examplesProgram")) (PVar "batch")) (EBlock (DoLet false false (PVar "allUser") (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")))) (DoLet false false (PVar "isCore") (EApp (EVar "programIsCore") (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "resolved") (EMatch (EVar "examplesProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (EVar "allUser"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (ELit (LString "__main__")) (EFieldAccess (EVar "target") "path"))))) (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EVar "livePrelude"))) (EVar "resolved"))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "perModule") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EIf (EVar "isCore") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "coreE") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE"))))) (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreE")) (ETuple (ELit (LString "__main__")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE")))))) (DoExpr (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EApp (EVar "exampleDiagLines") (EVar "perModule"))) (EVar "batch"))))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "batch")))))
(DTypeSig false "renderExamples" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "DoctestBatch") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "renderExamples" ((PVar "env") (PVar "diags") (PVar "batch")) (EApp (EApp (EApp (EApp (EApp (EVar "renderExamplesGo") (EVar "env")) (EVar "diags")) (EFieldAccess (EVar "batch") "bindings")) (ELit (LInt 0))) (EFieldAccess (EVar "batch") "examples")))
(DTypeSig false "renderExamplesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "renderExamplesGo" ((PVar "env") (PVar "diags") (PVar "srs0") (PVar "i0") (PVar "exs0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PList) PWild (PCons PWild PWild)) (EListLit)) (clause ((PCons (PVar "sr") (PVar "srRest")) (PVar "i") (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "renderOneExample") (EVar "env")) (EVar "diags")) (EVar "sr")) (EVar "i")) (EVar "ex")) (EApp (EApp (EApp (EVar "go") (EVar "srRest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EApp (EVar "go") (EVar "srs0")) (EVar "i0")) (EVar "exs0"))))
(DTypeSig false "renderOneExample" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderOneExample" (PWild PWild (PCon "Err" (PVar "synthMsg")) PWild PWild) (EApp (EVar "Err") (EVar "synthMsg")))
(DFunDef false "renderOneExample" ((PVar "env") (PVar "diags") (PCon "Ok" PWild) (PVar "i") (PVar "ex")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EApp (EVar "exampleLine") (EVar "ex")))) (EVar "diags")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupBinding") (EApp (EVar "synthBinderName") (EVar "i"))) (EVar "env")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "exampleLabel") (EVar "ex"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EApp (EVar "ppValue") (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))))))))
(DTypeSig true "singleRootId" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "singleRootId" ((PVar "roots") (PVar "target")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "target"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoExpr (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "target")))))
(DTypeSig false "reportDoctests" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "RunResult") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))
(DFunDef false "reportDoctests" ((PVar "report") (PVar "target") (PVar "result")) (EBlock (DoExpr (EApp (EApp (EVar "printDoctestDetails") (EVar "target")) (EApp (EApp (EVar "quietDoctestRows") (EVar "report")) (EApp (EVar "runDetails") (EVar "result"))))) (DoLet false false (PVar "total") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "result")) (EApp (EVar "runFailed") (EVar "result"))) (EApp (EVar "runErrors") (EVar "result")))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "plainKind")) (EApp (EVar "runPassed") (EVar "result"))) (EVar "total"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "doctestFailSuffix") (EVar "result")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (ETuple (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "result")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "result")) (ELit (LInt 0)))) (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "runPassed") (EVar "result"))) (fa "tallyFailed" (EBinOp "+" (EApp (EVar "runFailed") (EVar "result")) (EApp (EVar "runErrors") (EVar "result")))) (fa "tallyErrors" (EApp (EVar "runErrors") (EVar "result"))) (fa "tallyKnownRed" (ELit (LInt 0)))))))))
(DData Private "Tally" () ((variant "Tally" (ConNamed (field "tallyPassed" (TyCon "Int")) (field "tallyFailed" (TyCon "Int")) (field "tallyErrors" (TyCon "Int")) (field "tallyKnownRed" (TyCon "Int"))))) ())
(DTypeSig false "noTally" (TyCon "Tally"))
(DFunDef false "noTally" () (ERecordCreate "Tally" ((fa "tallyPassed" (ELit (LInt 0))) (fa "tallyFailed" (ELit (LInt 0))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (ELit (LInt 0))))))
(DTypeSig false "tallyAdd" (TyFun (TyCon "Tally") (TyFun (TyCon "Tally") (TyCon "Tally"))))
(DFunDef false "tallyAdd" ((PCon "Tally" (PVar "p") (PVar "f") (PVar "e") (PVar "k")) (PCon "Tally" (PVar "p2") (PVar "f2") (PVar "e2") (PVar "k2"))) (ERecordCreate "Tally" ((fa "tallyPassed" (EBinOp "+" (EVar "p") (EVar "p2"))) (fa "tallyFailed" (EBinOp "+" (EVar "f") (EVar "f2"))) (fa "tallyErrors" (EBinOp "+" (EVar "e") (EVar "e2"))) (fa "tallyKnownRed" (EBinOp "+" (EVar "k") (EVar "k2"))))))
(DTypeSig false "tallyRows" (TyFun (TyCon "Tally") (TyCon "Int")))
(DFunDef false "tallyRows" ((PCon "Tally" (PVar "p") (PVar "f") PWild (PVar "k"))) (EBinOp "+" (EBinOp "+" (EVar "p") (EVar "f")) (EVar "k")))
(DTypeSig false "printTotalLine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printTotalLine" ((PVar "engines") (PVar "target") (PVar "tallies")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "count") (ELam ((PVar "t")) (EBinOp ">" (EApp (EVar "tallyRows") (EVar "t")) (ELit (LInt 0))))) (EVar "tallies"))) (DoLet false false (PVar "several") (EBinOp "||" (EBinOp ">=" (EVar "shown") (ELit (LInt 2))) (EBinOp "&&" (EBinOp ">=" (EVar "shown") (ELit (LInt 1))) (EBinOp ">=" (EApp (EVar "listLen") (EVar "engines")) (ELit (LInt 2)))))) (DoExpr (EIf (EVar "several") (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EVar "totalLineText") (EVar "target")) (EApp (EApp (EApp (EVar "fold") (EVar "tallyAdd")) (EVar "noTally")) (EVar "tallies"))))) (ELit LUnit)))))
(DTypeSig false "totalLineText" (TyFun (TyCon "String") (TyFun (TyCon "Tally") (TyCon "String"))))
(DFunDef false "totalLineText" ((PVar "target") (PCon "Tally" (PVar "p") (PVar "f") (PVar "e") (PVar "k"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "totalKind")) (EVar "p")) (EBinOp "+" (EBinOp "+" (EVar "p") (EVar "f")) (EVar "k"))) (EApp (EApp (EApp (EVar "totalLineSuffix") (EBinOp "-" (EVar "f") (EVar "e"))) (EVar "e")) (EVar "k"))))
(DTypeSig false "summaryLineText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "summaryLineText" ((PVar "target") (PVar "kind") (PVar "passed") (PVar "total")) (EBinOp "++" (EApp (EApp (EVar "summaryLead") (EVar "target")) (EVar "kind")) (EApp (EApp (EVar "summaryCounts") (EVar "passed")) (EVar "total"))))
(DTypeSig false "summaryLead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "summaryLead" ((PVar "target") (PVar "kind")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))))
(DTypeSig false "plainKind" (TyCon "String"))
(DFunDef false "plainKind" () (ELit (LString "")))
(DTypeSig false "totalKind" (TyCon "String"))
(DFunDef false "totalKind" () (ELit (LString "total ")))
(DTypeSig false "propertyKind" (TyCon "String"))
(DFunDef false "propertyKind" () (ELit (LString "properties ")))
(DTypeSig false "summaryCounts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "summaryCounts" ((PVar "passed") (PVar "total")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "passed")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "countsSep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " passed"))))
(DTypeSig false "countsSep" (TyCon "String"))
(DFunDef false "countsSep" () (ELit (LString "/")))
(DTypeSig false "propRowPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "propRowPrefix" ((PVar "name") (PVar "engine")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "propRowLead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\" ["))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "propRowArrow"))) (ELit (LString ""))))
(DTypeSig false "propRowLead" (TyCon "String"))
(DFunDef false "propRowLead" () (ELit (LString "Testing \"")))
(DTypeSig false "propRowArrow" (TyCon "String"))
(DFunDef false "propRowArrow" () (ELit (LString "] ... ")))
(DTypeSig false "totalLineSuffix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "totalLineSuffix" ((PLit (LInt 0)) (PLit (LInt 0)) (PLit (LInt 0))) (ELit (LString "")))
(DFunDef false "totalLineSuffix" ((PVar "f") (PVar "e") (PVar "k")) (EBlock (DoLet false false (PVar "parts") (EListLit (EIf (EBinOp "||" (EBinOp ">" (EVar "f") (ELit (LInt 0))) (EBinOp "==" (EVar "e") (ELit (LInt 0)))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "f")))) (ELit (LString " failed")))) (EVar "None")) (EIf (EBinOp ">" (EVar "e") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "e")))) (ELit (LString " errors")))) (EVar "None")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " known-red")))) (EVar "None")))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "somes") (EVar "parts"))))) (ELit (LString ")"))))))
(DTypeSig false "propLineTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "propLineTests" ((PVar "tsrc")) (EApp (EVar "propLines") (EApp (EVar "targetDesugared") (EVar "tsrc"))))
(DTypeSig false "elaborateModulesMangled" (TyFun (TyCon "ResolvedProgram") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "elaborateModulesMangled" ((PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "facts") (PVar "diags") PWild PWild) (EApp (EApp (EVar "elaborateModulesMangledReport") (EVar "False")) (EVar "resolved"))) (DoExpr (ETuple (EVar "trees") (EVar "facts") (EVar "diags")))))
(DTypeSig false "elaborateModulesMangledReport" (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyCon "TcReport") (TyCon "DriveOutputs")))))
(DFunDef false "elaborateModulesMangledReport" ((PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "elab") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (DoExpr (EMatch (EVar "elab") (arm (PRec "ElabResult" ((rf "erCore" (PVar "coreE")) (rf "erModules" (PVar "modulesE")) (rf "erPerModule" (PVar "perModule")) (rf "erResidual" (PVar "residual"))) true) () (ETuple (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EVar "coreE") (EVar "modulesE"))) (EApp (EVar "factsOfElab") (EVar "elab")) (EBinOp "++" (EVar "residual") (EApp (EApp (EVar "perModuleErrors") (EVar "perModule")) (EListLit))) (EVar "report") (EVar "outputs")))))))
(DTypeSig false "runPropsPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))
(DFunDef false "runPropsPinned" ((PVar "options") (PVar "report") (PVar "target") (PVar "pins") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (ETuple (EVar "False") (EVar "noTally"))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeProps") (EVar "pins")) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows")))) (DoLet false false (PVar "ok") (EApp (EApp (EVar "printGradedPropRows") (EVar "None")) (EApp (EApp (EVar "quietPropRows") (EVar "report")) (EVar "graded")))) (DoExpr (EApp (EApp (EVar "printPropSummary") (EFieldAccess (EVar "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedProps") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedProps") (EVar "graded"))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountProps") (EVar "graded")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printPropSummary" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printPropSummary" (PWild (PList)) (ELit LUnit))
(DFunDef false "printPropSummary" ((PVar "target") (PVar "rows")) (EBlock (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "propertyKind")) (EApp (EVar "cliCountPassedGradedProps") (EVar "rows"))) (EApp (EVar "listLen") (EVar "rows")))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "gradedTestSummarySuffix") (EApp (EVar "cliCountFailedGradedProps") (EVar "rows"))) (ELit (LInt 0))) (EApp (EVar "knownRedCountProps") (EVar "rows"))))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n"))))))
(DTypeSig false "printGradedPropRows" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "printGradedPropRows" (PWild (PList)) (EVar "True"))
(DFunDef false "printGradedPropRows" ((PVar "told") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoLet false false (PVar "fullDetail") (EApp (EVar "propResultDetail") (EVar "raw"))) (DoLet false false (PVar "ownDetail") (EApp (EVar "withoutPrinted") (EVar "fullDetail"))) (DoLet false false (PVar "shownDetail") (EMatch (EApp (EApp (EVar "toldProp") (EVar "told")) (EVar "ownDetail")) (arm (PCon "Some" (PVar "first")) () (EBinOp "++" (EBinOp "++" (ELit (LString "the same error as \"")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "\", above")))) (arm (PCon "None") () (EVar "ownDetail")))) (DoLet false false (PVar "rawDetail") (EMatch (EApp (EVar "gradedPropPinDetail") (EVar "row")) (arm (PCon "Some" (PVar "pin")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shownDetail"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "pin"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "shownDetail")))) (DoLet false false (PVar "detail") (EIf (EBinOp "&&" (EApp (EVar "propResultPassed") (EVar "raw")) (EBinOp "==" (EVar "rawDetail") (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultCases") (EVar "raw"))))) (ELit (LString " tests passed"))) (EVar "rawDetail"))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "propRowPrefix") (EApp (EVar "propResultName") (EVar "raw"))) (EApp (EVar "propResultEngine") (EVar "raw"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "gradedPropHumanStatus") (EVar "row")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ")"))))) (DoLet false false PWild (EIf (EBinOp "==" (EApp (EVar "gradedPropStatus") (EVar "row")) (ELit (LString "pass"))) (ELit LUnit) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  Seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultSeed") (EVar "raw"))))) (ELit (LString "; Cases: "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultCases") (EVar "raw"))))) (ELit (LString "")))))) (DoLet false false PWild (EMatch (EApp (EApp (EVar "printedPart") (EVar "ownDetail")) (EVar "fullDetail")) (arm (PLit (LString "")) () (ELit LUnit)) (arm (PVar "printed") () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EVar "splitNl") (EVar "printed")))))))) (DoLet false false (PVar "nextTold") (EIf (EBinOp "&&" (EApp (EVar "isLongDetail") (EVar "ownDetail")) (EApp (EVar "isNone") (EApp (EApp (EVar "toldProp") (EVar "told")) (EVar "ownDetail")))) (EApp (EVar "Some") (ETuple (EVar "ownDetail") (EApp (EVar "propResultName") (EVar "raw")))) (EVar "told"))) (DoLet false false (PVar "restPassed") (EApp (EApp (EVar "printGradedPropRows") (EVar "nextTold")) (EVar "rest"))) (DoExpr (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EVar "restPassed")))))
(DTypeSig false "printedPart" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "printedPart" ((PVar "plain") (PVar "full")) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "full")) (EApp (EVar "stringLength") (EVar "plain"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "plain")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "full"))) (EVar "full")) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "toldProp" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "toldProp" ((PCon "Some" (PTuple (PVar "shown") (PVar "name"))) (PVar "detail")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "shown") (EVar "detail")) (EApp (EVar "isLongDetail") (EVar "detail"))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))
(DFunDef false "toldProp" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "isLongDetail" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLongDetail" ((PVar "detail")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "detail"))))
(DTypeSig false "gradedPropHumanStatus" (TyFun (TyCon "GradedProp") (TyCon "String")))
(DFunDef false "gradedPropHumanStatus" ((PVar "row")) (EIf (EBinOp "==" (EApp (EVar "gradedPropStatus") (EVar "row")) (ELit (LString "known-red"))) (ELit (LString "KNOWN-RED")) (EIf (EApp (EVar "gradedPropPassed") (EVar "row")) (ELit (LString "OK")) (EIf (EVar "otherwise") (ELit (LString "FAILED")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "elaboratedRootProps" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "elaboratedRootProps" ((PVar "modules") (PVar "userDecls")) (EApp (EApp (EVar "optionOr") (EVar "userDecls")) (EApp (EVar "lastModule") (EVar "modules"))))
(DTypeSig false "lastModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "lastModule" ((PList)) (EVar "None"))
(DFunDef false "lastModule" ((PList (PTuple PWild (PVar "decls")))) (EApp (EVar "Some") (EVar "decls")))
(DFunDef false "lastModule" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastModule") (EVar "rest")))
(DTypeSig false "runTestDeclsPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))
(DFunDef false "runTestDeclsPinned" ((PVar "options") (PVar "report") (PVar "target") (PVar "pins") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeTests") (EVar "pins")) (EApp (EVar "testRowsForPins") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "rows"))))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EVar "printGradedTestRows") (EFieldAccess (EVar "options") "engines")) (EVar "report")) (EFieldAccess (EVar "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedTests") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedTests") (EVar "graded"))) (fa "tallyErrors" (EApp (EVar "snd") (EApp (EVar "gradedTestHumanFailureCounts") (EVar "graded")))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountTests") (EVar "graded")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printGradedTestRows" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "printGradedTestRows" ((PList) PWild PWild PWild) (EVar "True"))
(DFunDef false "printGradedTestRows" ((PList (PVar "engine")) (PVar "report") (PVar "target") (PVar "rows")) (EApp (EApp (EApp (EVar "printGradedTestGroup") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "gradedTestsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "rows"))))
(DFunDef false "printGradedTestRows" ((PVar "engines") (PVar "report") (PVar "target") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "printGradedTestEngineGroups") (EVar "engines")) (EVar "report")) (EVar "target")) (EVar "rows")))
(DTypeSig false "printGradedTestEngineGroups" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "printGradedTestEngineGroups" ((PVar "xs0") (PVar "report") (PVar "target") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PVar "passed") (EApp (EApp (EApp (EVar "printGradedTestGroup") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "gradedTestsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "rows")))) (DoLet false false (PVar "restPassed") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EBinOp "&&" (EVar "passed") (EVar "restPassed"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "gradedTestsForEngine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "GradedTest")))))
(DFunDef false "gradedTestsForEngine" (PWild (PList)) (EListLit))
(DFunDef false "gradedTestsForEngine" ((PVar "engine") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "gradedTestsForEngine") (EVar "engine")) (EVar "rest"))) (DoLet false false (PTuple (PVar "rowEngine") PWild PWild PWild) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EIf (EBinOp "==" (EVar "rowEngine") (EVar "engine")) (EBinOp "::" (EVar "row") (EVar "next")) (EVar "next")))))
(DTypeSig false "printGradedTestGroup" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestGroup" ((PVar "report") (PVar "target") (PVar "rows")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EApp (EVar "printGradedTestLines") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "quietTestRows") (EVar "report")) (EVar "rows")))) (DoLet false false (PVar "passedCount") (EApp (EVar "cliCountPassedGradedTests") (EVar "rows"))) (DoLet false false (PTuple (PVar "failedCount") (PVar "errorCount")) (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rows"))) (DoLet false false (PVar "knownRed") (EApp (EVar "knownRedCountTests") (EVar "rows"))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "rows"))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "plainKind")) (EVar "passedCount")) (EVar "total"))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "gradedTestSummarySuffix") (EVar "failedCount")) (EVar "errorCount")) (EVar "knownRed")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (EVar "passed"))))
(DTypeSig false "printGradedTestLines" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestLines" ((PVar "report") (PVar "target") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "told") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "]")))) (DoExpr (EIf (EBinOp "==" (EVar "report") (EVar "EveryRow")) (EApp (EApp (EApp (EVar "printTestRunning") (EVar "target")) (EVar "line")) (EVar "label")) (ELit LUnit))) (DoLet false false PWild (EIf (EBinOp "==" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  known-red ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "gradedTestPinDetailText") (EVar "row")))) (ELit (LString ")")))) (ELet false PWild (EApp (EApp (EApp (EApp (EApp (EVar "printTestVerdict") (EVar "target")) (EVar "told")) (EVar "line")) (EVar "label")) (EVar "raw")) (EMatch (EApp (EVar "gradedTestPinDetail") (EVar "row")) (arm (PCon "Some" (PVar "detail")) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "  pin: ")) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit)))))) (DoLet false false (PVar "restPassed") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "toldAfter") (EVar "told")) (EVar "line")) (EVar "raw"))) (EVar "rest"))) (DoExpr (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EVar "restPassed"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "rows"))))
(DTypeSig false "toldAfter" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "ExResult") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "toldAfter" ((PVar "told") (PVar "line") (PCon "Errored" (PVar "msg"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "toldLine") (EVar "told")) (EVar "msg"))) (EVar "told") (EIf (EVar "otherwise") (EApp (EVar "Some") (ETuple (EVar "msg") (EVar "line"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "toldAfter" ((PVar "told") PWild PWild) (EVar "told"))
(DTypeSig false "toldLine" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "toldLine" ((PCon "Some" (PTuple (PVar "shown") (PVar "line"))) (PVar "msg")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "shown") (EVar "msg")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "msg")))) (EApp (EVar "Some") (EVar "line")) (EVar "None")))
(DFunDef false "toldLine" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "gradedTestHumanFailureCounts" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gradedTestHumanFailureCounts" ((PList)) (ETuple (ELit (LInt 0)) (ELit (LInt 0))))
(DFunDef false "gradedTestHumanFailureCounts" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "failed") (PVar "errors")) (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red"))) (ETuple (EVar "failed") (EVar "errors")) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EMatch (EVar "raw") (arm (PCon "Pass" PWild PWild) () (EIf (EApp (EVar "gradedTestPassed") (EVar "row")) (ETuple (EVar "failed") (EVar "errors")) (ETuple (EBinOp "+" (EVar "failed") (ELit (LInt 1))) (EVar "errors")))) (arm (PCon "Fail" PWild PWild PWild) () (ETuple (EBinOp "+" (EVar "failed") (ELit (LInt 1))) (EVar "errors"))) (arm (PCon "Errored" PWild) () (ETuple (EVar "failed") (EBinOp "+" (EVar "errors") (ELit (LInt 1))))))))))))
(DTypeSig false "gradedTestSummarySuffix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "gradedTestSummarySuffix" ((PVar "failed") (PVar "errors") (PVar "knownRed")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "failed") (ELit (LInt 0))) (EBinOp "==" (EVar "errors") (ELit (LInt 0)))) (EBinOp "==" (EVar "knownRed") (ELit (LInt 0)))) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " failed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "knownRed")))) (ELit (LString " known-red)"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "gradedTestPinDetailText" (TyFun (TyCon "GradedTest") (TyCon "String")))
(DFunDef false "gradedTestPinDetailText" ((PVar "row")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "gradedTestPinDetail") (EVar "row"))))
(DTypeSig false "testRowsForPins" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "testRowsForPins" ((PList)) (EListLit))
(DFunDef false "testRowsForPins" ((PCons (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "result")) (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EVar "engineName") (EVar "engine")) (EVar "name") (EVar "line") (EVar "result")) (EApp (EVar "testRowsForPins") (EVar "rest"))))
(DTypeSig false "rootTestsOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))))
(DFunDef false "rootTestsOf" ((PVar "filterOpt") (PVar "target") (PVar "modsM")) (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EApp (EVar "attachRawLines") (EApp (EVar "testLineTests") (EFieldAccess (EVar "target") "source"))) (EApp (EVar "collectTests") (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EFieldAccess (EVar "target") "decls"))))))
(DTypeSig false "nativeRawTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))
(DFunDef false "nativeRawTests" ((PVar "tsrc")) (EApp (EVar "collectTests") (EApp (EVar "targetRaw") (EVar "tsrc"))))
(DTypeSig false "testLineTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))
(DFunDef false "testLineTests" ((PVar "tsrc")) (EApp (EVar "collectTests") (EApp (EVar "targetDesugared") (EVar "tsrc"))))
(DTypeSig false "filterTestsByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))
(DFunDef false "filterTestsByName" ((PCon "None") (PVar "tests")) (EVar "tests"))
(DFunDef false "filterTestsByName" ((PCon "Some" (PVar "sub")) (PVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EApp (EVar "substringMatch") (EVar "sub")) (EApp (EVar "fst3") (EVar "t"))))) (EVar "tests")))
(DTypeSig false "fst3" (TyFun (TyTuple (TyVar "a") (TyVar "b") (TyVar "c")) (TyVar "a")))
(DFunDef false "fst3" ((PTuple (PVar "a") PWild PWild)) (EVar "a"))
(DTypeSig false "attachRawLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))
(DFunDef false "attachRawLines" (PWild (PList)) (EListLit))
(DFunDef false "attachRawLines" ((PList) (PCons (PTuple (PVar "name") PWild (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (ELit (LInt 0)) (EVar "body")) (EApp (EApp (EVar "attachRawLines") (EListLit)) (EVar "rest"))))
(DFunDef false "attachRawLines" ((PCons (PTuple PWild (PVar "l") PWild) (PVar "rawRest")) (PCons (PTuple (PVar "name") PWild (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (EVar "l") (EVar "body")) (EApp (EApp (EVar "attachRawLines") (EVar "rawRest")) (EVar "rest"))))
(DTypeSig false "uncapableExternsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "uncapableExternsMsg" ((PVar "target") (PVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": `test \"…\"` declarations reach "))) (EApp (EVar "$core.display") (EApp (EVar "externWord") (EVar "names")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinCommas") (EVar "names")))) (ELit (LString ", which `medaka test` does not provide under the interpreter, so no test was run; run them natively with `medaka test --native "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`"))))
(DTypeSig false "externWord" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "externWord" ((PList PWild)) (ELit (LString "the extern")))
(DFunDef false "externWord" (PWild) (ELit (LString "the externs")))
(DTypeSig false "joinCommas" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinCommas" ((PList)) (ELit (LString "")))
(DFunDef false "joinCommas" ((PList (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "joinCommas" ((PCons (PVar "n") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, "))) (EApp (EVar "joinCommas") (EVar "rest"))))
(DTypeSig false "printTestRunning" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printTestRunning" ((PVar "target") (PVar "line") (PVar "name")) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  running ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DData Public "Report" () ((variant "EveryRow" (ConPos)) (variant "OmitPlainPasses" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Report")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EveryRow") (PCon "EveryRow")) () (EVar "True")) (arm (PTuple (PCon "OmitPlainPasses") (PCon "OmitPlainPasses")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Report")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EveryRow") () (ELit (LString "EveryRow"))) (arm (PCon "OmitPlainPasses") () (ELit (LString "OmitPlainPasses")))))))
(DTypeSig false "quietDoctestRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))))))
(DFunDef false "quietDoctestRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietDoctestRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "isPassResult") (EApp (EVar "snd") (EVar "row")))))) (EVar "rows")))
(DTypeSig false "isPassResult" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isPassResult" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "isPassResult" (PWild) (EVar "False"))
(DTypeSig false "gradedTestPlainPass" (TyFun (TyCon "GradedTest") (TyCon "Bool")))
(DFunDef false "gradedTestPlainPass" ((PVar "row")) (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EApp (EVar "isNone") (EApp (EVar "gradedTestPinDetail") (EVar "row")))))
(DTypeSig false "gradedPropPlainPass" (TyFun (TyCon "GradedProp") (TyCon "Bool")))
(DFunDef false "gradedPropPlainPass" ((PVar "row")) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EApp (EVar "isNone") (EApp (EVar "gradedPropPinDetail") (EVar "row")))))
(DTypeSig false "quietTestRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "GradedTest")))))
(DFunDef false "quietTestRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietTestRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedTestPlainPass") (EVar "row"))))) (EVar "rows")))
(DTypeSig false "quietPropRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedProp")))))
(DFunDef false "quietPropRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietPropRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedPropPlainPass") (EVar "row"))))) (EVar "rows")))
(DTypeSig false "indentVerdictMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indentVerdictMsg" ((PVar "msg")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "       ")) (EVar "$sec$s")))) (EApp (EVar "splitNl") (EVar "msg")))))
(DTypeSig false "printTestVerdict" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "ExResult") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "printTestVerdict" ((PVar "target") (PVar "told") (PVar "line") (PVar "name") (PVar "result")) (EBlock (DoLet false false (PVar "loc") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))) (DoExpr (EMatch (EVar "result") (arm (PCon "Pass" PWild PWild) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ok   ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Fail" (PVar "msg") PWild PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EVar "msg")))))) (arm (PCon "Errored" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EApp (EApp (EApp (EVar "erroredText") (EVar "target")) (EVar "told")) (EVar "msg")))))))))))
(DTypeSig false "erroredText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "erroredText" ((PVar "target") (PVar "told") (PVar "msg")) (EMatch (EApp (EApp (EVar "toldLine") (EVar "told")) (EVar "msg")) (arm (PCon "Some" (PVar "first")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the same error as ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "first")))) (ELit (LString ", above")))) (arm (PCon "None") () (EVar "msg"))))
(DTypeSig true "runTestGradedReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))
(DFunDef false "runTestGradedReport" ((PVar "options") (PVar "inputs") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EFieldAccess (EVar "target") "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EVar "loadTargetPins") (EVar "target")))) (ELam ((PVar "pins")) (EApp (EApp (EApp (EApp (EVar "reportPinned") (EVar "options")) (EVar "inputs")) (EVar "target")) (EVar "pins")))))))
(DTypeSig false "reportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))
(DFunDef false "reportPinned" ((PVar "options") (PVar "inputs") (PVar "target") (PVar "pins")) (EBlock (DoLet false false (PVar "prelude") (EApp (EVar "testPrelude") (EVar "inputs"))) (DoLet false false (PVar "rule") (EApp (EApp (EVar "gateRuleFor") (EFieldAccess (EVar "options") "engines")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EApp (EVar "reportMulti") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "rule")) (EVar "pins")) (EApp (EApp (EVar "map") (ELam ((PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportSingle") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "rule")) (EVar "held")) (EVar "pins")))) (EApp (EApp (EApp (EVar "singleFileGate") (EVar "prelude")) (EVar "target")) (EVar "rule")))))))
(DData Public "GradedReport" () ((variant "GradedReport" (ConNamed (field "doctests" (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))) (field "props" (TyApp (TyCon "List") (TyCon "GradedProp"))) (field "tests" (TyApp (TyCon "List") (TyCon "GradedTest"))) (field "typecheckSkipped" (TyCon "Bool"))))) ())
(DTypeSig true "gradedRows" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "GradedReport")))
(DFunDef false "gradedRows" ((PVar "outcome")) (EApp (EApp (EVar "resultOr") (ERecordCreate "GradedReport" ((fa "doctests" (EListLit)) (fa "props" (EListLit)) (fa "tests" (EListLit)) (fa "typecheckSkipped" (EVar "False"))))) (EVar "outcome")))
(DTypeSig false "propNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propNamesOf" ((PList)) (EListLit))
(DFunDef false "propNamesOf" ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "propNamesOf") (EVar "rest"))))
(DFunDef false "propNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "propNamesOf") (EVar "rest")))
(DTypeSig false "testNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testNamesOf" ((PList)) (EListLit))
(DFunDef false "testNamesOf" ((PCons (PCon "DTest" PWild (PVar "name") PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "testNamesOf") (EVar "rest"))))
(DFunDef false "testNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "testNamesOf") (EVar "rest")))
(DTypeSig false "reportMulti" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))))
(DFunDef false "reportMulti" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "rule") (PVar "pins")) (EBlock (DoLet false false (PVar "allExamples") (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source"))) (DoLet false false (PVar "batch") (EApp (EApp (EVar "doctestBatch") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EVar "allExamples")))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "rule" (EVar "rule")) (fa "treeUse" (EApp (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "allExamples"))) (fa "batch" (EVar "batch")) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (EVar "False")))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "prepared") (PVar "judged"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "options")) (EVar "target")) (EApp (EVar "DtPair") (EVar "trees"))) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged"))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "tests" (EVar "tests")) (fa "typecheckSkipped" (EBinOp "==" (EVar "rule") (EVar "JudgeNames"))))))))) (EVar "gated")))))
(DTypeSig false "reportSingle" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "GradedReport")))))))))
(DFunDef false "reportSingle" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "rule") (PVar "held") (PVar "pins")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PTuple (PVar "batch") (PVar "examplesProgram")) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "prelude")) (EVar "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EVar "singleDoctestPhase") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "options")) (EVar "target")) (EApp (EApp (EApp (EVar "DtSingle") (EVar "prelude")) (EVar "target")) (EVar "examplesProgram"))) (EVar "merged")) (EVar "batch"))))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged")))) (ETuple (EListLit) (EListLit)))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "tests" (EVar "tests")) (fa "typecheckSkipped" (EBinOp "==" (EVar "rule") (EVar "JudgeNames"))))))))
(DTypeSig false "doctestReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))))))))))
(DFunDef false "doctestReport" ((PVar "options") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (ELetGroup ((lgb "resultOf" (clause ((PVar "engine")) (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))) (arm PWild () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "trees")) (EVar "merged")) (EVar "batch")))))))) (EApp (EApp (EVar "map") (EVar "resultOf")) (EFieldAccess (EVar "options") "engines"))))
(DTypeSig false "propsReportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "propsReportPinned" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "program")) () (EApp (EApp (EApp (EVar "nativePropRowsOr") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "rows") "merged")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "program")) (EFieldAccess (EVar "rows") "worker")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "compiledPropRows" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "NativePropLeaf") (TyFun (TyCon "ProgramTrees") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "compiledPropRows" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "leaf") (PVar "trees")) (EBlock (DoLet false false (PVar "requests") (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine"))) (DoLet false false (PVar "structural") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "leaf") (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EApp (EVar "planModules") (EVar "trees"))) (EVar "requests")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EVar "trees")) (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "EngInterp"))) (arm (PCon "Err" PWild) () (EApp (EVar "structural") (ELit LUnit))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planned"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "planned"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EVar "structural") (ELit LUnit))) (arm PWild () (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EApp (EVar "helperElabDiags") (EFieldAccess (EVar "trees") "written"))) (EFieldAccess (EVar "trees") "written")) (EVar "plans")) (EApp (EApp (EApp (EApp (EVar "bridgedPropRows") (EVar "engine")) (EVar "leaf")) (EVar "target")) (EVar "requests"))))))))))))
(DTypeSig false "propsReportEngines" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "ProgramTrees") (TyFun (TyCon "EvalWorkerRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "propsReportEngines" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "worker")) (ELetGroup ((lgb "rowsOf" (clause ((PVar "engine")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerPropRows") (EVar "worker"))) (arm (PCon "Some" (PVar "backend")) () (EBlock (DoLet false false (PVar "leaf") (EApp (EVar "runNativePlannedPropRequests") (EVar "backend"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledPropRows") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "leaf")) (EVar "trees"))))))))) (EApp (EApp (EVar "flatMap") (EVar "rowsOf")) (EFieldAccess (EVar "options") "engines"))))
(DTypeSig false "propWorkerCli" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "propWorkerCli" ((PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" PWild) () (EApp (EVar "executablePath") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (ELit (LString "medaka"))))))
(DTypeSig false "workerPropRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "workerPropRows" ((PCon "EvalWorkerRows" (PVar "props") PWild)) (EVar "props"))
(DTypeSig false "workerTestRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "workerTestRows" ((PCon "EvalWorkerRows" PWild (PVar "tests"))) (EVar "tests"))
(DTypeSig false "appendWorkerRows" (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "EvalWorkerRows") (TyCon "EvalWorkerRows"))))
(DFunDef false "appendWorkerRows" ((PCon "EvalWorkerRows" (PVar "props") (PVar "tests")) (PCon "EvalWorkerRows" (PVar "moreProps") (PVar "moreTests"))) (EApp (EApp (EVar "EvalWorkerRows") (EBinOp "++" (EVar "props") (EVar "moreProps"))) (EBinOp "++" (EVar "tests") (EVar "moreTests"))))
(DData Public "PhaseScope" () ((variant "PropsAndTests" (ConPos)) (variant "PropsOnly" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PhaseScope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PropsAndTests") (PCon "PropsAndTests")) () (EVar "True")) (arm (PTuple (PCon "PropsOnly") (PCon "PropsOnly")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "TestOptions" () ((variant "TestOptions" (ConNamed (field "engines" (TyApp (TyCon "List") (TyCon "Engine"))) (field "cases" (TyCon "Int")) (field "filter" (TyApp (TyCon "Option") (TyCon "String"))) (field "phases" (TyCon "PhaseScope"))))) ())
(DTypeSig false "evalWorkerFor" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))
(DFunDef false "evalWorkerFor" (PWild PWild PWild PWild (PCon "Err" PWild)) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)))
(DFunDef false "evalWorkerFor" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins") (PCon "Ok" (PVar "trees"))) (EIf (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EFieldAccess (EVar "options") "engines"))) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "EngInterp"))) (DoLet false false (PVar "tests") (EMatch (EFieldAccess (EVar "options") "phases") (arm (PCon "PropsAndTests") () (EApp (EApp (EApp (EVar "rootTestsOf") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EFieldAccess (EVar "trees") "modules"))) (arm (PCon "PropsOnly") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "superviseEvalWorker") (EApp (EVar "propWorkerCli") (EVar "stdlibDir"))) (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "options") "filter")) (EApp (EApp (EVar "evalWorkerRequests") (EVar "props")) (EVar "tests"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "evalWorkerRequests" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")))))
(DFunDef false "evalWorkerRequests" ((PVar "props") (PVar "tests")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "EvalPropRequest")) (EVar "props")) (EApp (EApp (EVar "map") (ELam ((PVar "indexedTest")) (EMatch (EVar "indexedTest") (arm (PTuple (PVar "index") (PTuple (PVar "name") (PVar "line") PWild)) () (EApp (EApp (EApp (EVar "EvalTestRequest") (EVar "index")) (EVar "name")) (EVar "line")))))) (EApp (EVar "indexed") (EVar "tests")))))
(DTypeSig false "superviseEvalWorker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))
(DFunDef false "superviseEvalWorker" ((PVar "medaka") (PVar "root") (PVar "target") (PVar "filterOpt") (PVar "requests0")) (ELetGroup ((lgb "run" (clause ((PList)) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit))) (clause ((PVar "requests")) (EBlock (DoLet false false (PVar "argv") (EBinOp "++" (EListLit (ELit (LString "test")) (ELit (LString "--eval-worker"))) (EApp (EApp (EApp (EVar "workerPositionals") (EVar "target")) (EVar "filterOpt")) (EVar "requests")))) (DoExpr (EMatch (EApp (EVar "runUnderSeed") (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))) (EVar "medaka")) (EVar "argv"))) (arm (PCon "Err" (PVar "message")) () (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "could not start interpreter property worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "could not start interpreter test worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "stdout") (PVar "workerErr"))) () (EBlock (DoLet false false (PVar "stderr") (EApp (EVar "forwardStageLines") (EVar "workerErr"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EVar "ePutStr") (EVar "stderr")) (ELit LUnit))) (DoLet false false (PVar "propDetail") (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "interpreter property worker batch aborted"))) (EVar "code")) (EVar "stderr"))) (DoLet false false (PVar "testDetail") (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "interpreter test worker aborted"))) (EVar "code")) (EVar "stderr"))) (DoExpr (EMatch (EApp (EVar "takeEvalPropBootstrap") (EVar "stdout")) (arm (PCon "Err" (PVar "message")) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EVar "workerProtocolRows") (EVar "requests")) (EVar "message")) (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")))) (arm (PCon "Ok" (PTuple (PVar "nonce") (PVar "transcript"))) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "decoded") (EApp (EApp (EApp (EVar "decodeEvalPropRows") (EVar "nonce")) (EVar "requests")) (EVar "transcript"))) (DoExpr (EMatch (EVar "decoded") (arm (PCon "Ok" (PVar "rows")) () (EVar "rows")) (arm (PCon "Err" (PVar "message")) () (EApp (EApp (EVar "workerProtocolRows") (EVar "requests")) (EVar "message")))))) (EBlock (DoLet false false (PTuple (PVar "decided") (PVar "later")) (EApp (EApp (EApp (EApp (EVar "attributeEvalAbort") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EApp (EApp (EApp (EVar "decodeEvalPropPrefix") (EVar "nonce")) (EVar "requests")) (EVar "transcript")))) (DoExpr (EApp (EApp (EVar "appendWorkerRows") (EVar "decided")) (EApp (EVar "run") (EVar "later"))))))))))))))))) (EApp (EVar "run") (EVar "requests0"))))
(DTypeSig false "attributeEvalAbort" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvalWorkerRows")) (TyTuple (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))))
(DFunDef false "attributeEvalAbort" ((PVar "requests") (PVar "propDetail") (PVar "testDetail") (PCon "None")) (ETuple (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EListLit)))
(DFunDef false "attributeEvalAbort" ((PVar "requests") (PVar "propDetail") (PVar "testDetail") (PCon "Some" (PAs "finished" (PCon "EvalWorkerRows" (PVar "props") (PVar "tests"))))) (EMatch (EApp (EApp (EVar "drop") (EBinOp "+" (EApp (EVar "length") (EVar "props")) (EApp (EVar "length") (EVar "tests")))) (EVar "requests")) (arm (PList) () (ETuple (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EListLit))) (arm (PCons (PVar "culprit") (PVar "later")) () (ETuple (EApp (EApp (EVar "appendWorkerRows") (EVar "finished")) (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EListLit (EVar "culprit"))) (EVar "propDetail")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "testDetail"))) (ELit (LString "; the abort happened while this test was running"))))) (EVar "later")))))
(DTypeSig false "workerAbortDetail" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "workerAbortDetail" ((PVar "summary") (PVar "code") (PVar "stderr")) (EBlock (DoLet false false (PVar "quoted") (EApp (EVar "abortLine") (EApp (EVar "splitNl") (EVar "stderr")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "summary"))) (ELit (LString " (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")"))) (EIf (EBinOp "==" (EVar "quoted") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " — ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString ""))))))))
(DTypeSig false "workerPositionals" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "workerPositionals" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBinOp "::" (EVar "target") (EBinOp "::" (EApp (EVar "render") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "map") (EVar "JString")) (EVar "filterOpt")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EApp (EVar "length") (EApp (EVar "workerPropRequests") (EVar "requests")))))) (EApp (EVar "workerRequestPositionals") (EVar "requests"))))))
(DTypeSig false "workerRequestPositionals" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "workerRequestPositionals" ((PList)) (EListLit))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalPropRequest" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "rest"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "seed")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "cases")))) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "index")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "line")))) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))))
(DTypeSig false "workerPropRequests" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "PropRequest"))))
(DFunDef false "workerPropRequests" () (EApp (EVar "filterMap") (ELam ((PVar "request")) (EMatch (EVar "request") (arm (PCon "EvalPropRequest" (PVar "propRequest")) () (EApp (EVar "Some") (EVar "propRequest"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "isTestRequest" (TyFun (TyCon "EvalWorkerRequest") (TyCon "Bool")))
(DFunDef false "isTestRequest" ((PCon "EvalTestRequest" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isTestRequest" (PWild) (EVar "False"))
(DTypeSig false "erroredTestRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))
(DFunDef false "erroredTestRows" ((PVar "requests") (PVar "message")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "request")) (EMatch (EVar "request") (arm (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "line") (EApp (EVar "Errored") (EVar "message"))))) (arm PWild () (EVar "None"))))) (EVar "requests")))
(DTypeSig false "workerRuntimeRows" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "PropResult")))))
(DFunDef false "workerRuntimeRows" ((PList) PWild) (EListLit))
(DFunDef false "workerRuntimeRows" ((PCons (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PVar "rest")) (PVar "message")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropRuntimeError"))) (EVar "message")) (EVar "seed")) (EVar "cases")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "rest")) (EVar "message"))))
(DTypeSig false "workerRuntimeRequestRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "EvalWorkerRows")))))
(DFunDef false "workerRuntimeRequestRows" ((PVar "requests") (PVar "propDetail") (PVar "testDetail")) (EApp (EApp (EVar "EvalWorkerRows") (EApp (EApp (EVar "workerRuntimeRows") (EApp (EVar "workerPropRequests") (EVar "requests"))) (EVar "propDetail"))) (EApp (EApp (EVar "erroredTestRows") (EVar "requests")) (EVar "testDetail"))))
(DTypeSig false "workerProtocolRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyCon "EvalWorkerRows"))))
(DFunDef false "workerProtocolRows" ((PVar "requests") (PVar "message")) (EApp (EApp (EVar "EvalWorkerRows") (EApp (EApp (EVar "map") (EApp (EApp (EVar "helperProtocolResult") (ELit (LString "eval"))) (EVar "message"))) (EApp (EVar "workerPropRequests") (EVar "requests")))) (EApp (EApp (EVar "erroredTestRows") (EVar "requests")) (EVar "message"))))
(DTypeSig true "runEvalWorker" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runEvalWorker" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "nonce") (EApp (EVar "startEvalPropWorker") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read the prelude: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EVar "readSource") (EVar "target")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read worker target: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" PWild) () (EApp (EVar "evalWorkerDie") (ELit (LString "could not parse worker target")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "parsedTarget") (EVar "stdlibDir")) (EVar "target")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalWorkerSource") (EVar "parsed")) (EVar "nonce")) (EVar "filterOpt")) (EVar "requests")) (EVar "inputs")))))))))))))
(DTypeSig false "evalWorkerDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "evalWorkerDie" ((PVar "message")) (ELet false PWild (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EApp (EVar "stageExit") (ELit (LInt 1)))))
(DTypeSig false "runEvalWorkerSource" (TyFun (TyCon "TestTarget") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalWorkerSource" ((PVar "target") (PVar "nonce") (PVar "filterOpt") (PVar "requests") (PVar "inputs")) (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "False")) (EVar "inputs"))) (DoLet false false (PVar "prelude") (EApp (EVar "testPrelude") (EVar "inputs"))) (DoLet false false (PVar "rule") (EApp (EApp (EVar "gateRuleFor") (EListLit (EVar "EngInterp"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EBlock (DoLet false false (PVar "prepared") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "rule" (EVar "rule")) (fa "treeUse" (EVar "TreesAsWritten")) (fa "batch" (ERecordCreate "DoctestBatch" ((fa "examples" (EListLit)) (fa "bindings" (EListLit))))) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (EVar "False")))))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Err" (PVar "err")) () (EApp (EVar "evalWorkerDie") (EApp (EApp (EApp (EVar "gateRefusal") (EVar "rule")) (EVar "target")) (EVar "err")))) (arm (PCon "Ok" (PTuple (PVar "work") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "work") (ELit LUnit))) (EVar "None")) (EVar "target")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))))))) (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "diags")) (EApp (EApp (EVar "prepareSingle") (EVar "prelude")) (EVar "target"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "Ok") (EVar "trees"))) (EApp (EVar "Some") (EVar "diags"))) (EVar "target")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce"))))))))
(DTypeSig false "emitWorkerRuntimeRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitWorkerRuntimeRows" ((PVar "nonce") (PVar "requests") (PVar "detail")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "requests")) (EVar "detail"))))
(DTypeSig false "emitPlanErrorRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitPlanErrorRows" ((PVar "nonce") (PVar "err") (PVar "requests")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EVar "preparedResults") (EApp (EApp (EVar "map") (EApp (EApp (EVar "preparedPlanError") (ELit (LString "eval"))) (EVar "err"))) (EVar "requests")))))
(DTypeSig false "runEvalRequestRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "runEvalRequestRows" ((PVar "nonce") (PVar "pair") (PVar "held") (PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "props") (EApp (EVar "workerPropRequests") (EVar "requests"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "props")) (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPropRows") (EVar "nonce")) (EVar "pair")) (EVar "held")) (EVar "target")) (EVar "props")) (ELit LUnit))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EApp (EApp (EApp (EApp (EVar "runEvalTestRows") (EVar "nonce")) (EVar "pair")) (EVar "target")) (EVar "filterOpt")) (EVar "requests")) (ELit LUnit)))))
(DTypeSig false "runEvalPropRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "Err" (PVar "message")) PWild PWild (PVar "requests")) (EApp (EApp (EApp (EVar "emitWorkerRuntimeRows") (EVar "nonce")) (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker could not prepare properties: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "Ok" (PVar "trees")) (PVar "held") (PVar "target") (PVar "requests")) (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EVar "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "rows"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "rows"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EListLit)) (EVar "rows")) (EVar "target")) (EVar "trees"))) (arm PWild () (EBlock (DoLet false false (PVar "baseline") (EMatch (EVar "held") (arm (PCon "Some" (PVar "diags")) () (EVar "diags")) (arm (PCon "None") () (EApp (EVar "helperElabDiags") (EFieldAccess (EVar "trees") "written"))))) (DoExpr (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EVar "baseline")) (EFieldAccess (EVar "trees") "written")) (EVar "plans")) (EApp (EApp (EApp (EVar "runValidatedEvalRequests") (EVar "nonce")) (EVar "target")) (EVar "requests"))))))))))))
(DTypeSig false "runValidatedEvalRequests" (TyFun (TyCon "String") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "HelperValidation") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runValidatedEvalRequests" ((PVar "nonce") (PVar "target") (PVar "requests") (PVar "validation")) (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EFieldAccess (EVar "validation") "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planned"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "rejectUnbridged") (EVar "planEnv")) (ELit (LString "eval"))) (EVar "validation")) (EVar "planned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EFieldAccess (EVar "validation") "helpers")) (EVar "rows")) (EVar "target")) (EFieldAccess (EVar "validation") "trees")))))))
(DTypeSig false "runEvalPreparedRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "TestTarget") (TyFun (TyCon "ProgramTrees") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "runEvalPreparedRows" ((PVar "nonce") (PVar "env") (PVar "helpers") (PVar "rows") (PVar "target") (PVar "trees")) (EApp (EApp (EVar "withRootEvalEnv") (EVar "trees")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EApp (EVar "emitEvalPropPrepared") (EVar "nonce"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "streamPreparedPropRequests") (EVar "env")) (EVar "helpers")) (EVar "rows")) (EApp (EVar "propLineTests") (EFieldAccess (EVar "target") "source"))) (EVar "evalEnv")) (EApp (EVar "programDecls") (EVar "trees"))) (EApp (EVar "emitEvalPropRow") (EVar "nonce"))))))))
(DTypeSig false "withRootEvalEnv" (TyFun (TyCon "ProgramTrees") (TyFun (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))
(DFunDef false "withRootEvalEnv" ((PVar "trees") (PVar "consume")) (EApp (EVar "consume") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEvalEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "programDecls" (TyFun (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "programDecls" ((PVar "trees")) (EBinOp "++" (EFieldAccess (EVar "trees") "core") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "runEvalTestRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "Err" (PVar "message")) PWild PWild (PVar "requests")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker could not prepare tests: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "requests")))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "Ok" (PVar "trees")) (PVar "target") (PVar "filterOpt") (PVar "requests")) (EApp (EApp (EVar "withRootEvalEnv") (EVar "trees")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EVar "seedTestDraws") (ELit LUnit))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EVar "rootTestsOf") (EVar "filterOpt")) (EVar "target")) (EFieldAccess (EVar "trees") "modules"))) (DoLet false false (PVar "refused") (EApp (EApp (EApp (EVar "uncapableExternsEnv") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "trees") "written") "runtime") (EApp (EVar "programDecls") (EVar "trees")))) (EVar "evalEnv")) (EVar "tests"))) (DoExpr (EMatch (EVar "refused") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "runRequestedTests") (EVar "nonce")) (EVar "evalEnv")) (EVar "tests")) (EVar "requests"))) (arm (PVar "names") () (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EApp (EApp (EVar "uncapableExternsMsg") (EFieldAccess (EVar "target") "path")) (EVar "names"))) (EVar "requests")))))))))
(DTypeSig false "markerOut" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyCon "Bool")))
(DFunDef false "markerOut" ((PVar "requests")) (EApp (EVar "isNonEmptyL") (EApp (EVar "workerPropRequests") (EVar "requests"))))
(DTypeSig false "seedTestDraws" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedTestDraws" (PWild) (EMatch (EApp (EApp (EVar "flatMap") (EVar "Int.parse")) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED")))) (arm (PCon "Some" (PVar "seed")) () (EApp (EVar "seedRunRng") (EVar "seed"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "runRequestedTests" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runRequestedTests" ((PVar "nonce") (PVar "env") (PVar "tests") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalPropRequest" PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "drop") (EVar "index")) (EVar "tests")) (arm (PCons (PTuple (PVar "selectedName") (PVar "selectedLine") (PVar "body")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "selectedName") (EVar "name")) (EBinOp "==" (EVar "selectedLine") (EVar "line"))))) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EApp (EVar "runOneTestEnv") (EVar "env")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EApp (EApp (EVar "withPrinted") (EApp (EVar "readOutput") (ELit LUnit))) (ELit (LString ""))) (EVar "result")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker selected different tests than its parent: no test ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "name")))) (ELit (LString " at index "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "index")))) (ELit (LString ", line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "emitTestRequestErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitTestRequestErrors" ((PVar "nonce") (PVar "message") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalPropRequest" PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "preparedPlans" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "GenPlan"))))
(DFunDef false "preparedPlans" ((PVar "rows")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rows")) (EListLit)))
(DTypeSig false "preparedPlansGo" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "preparedPlansGo" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "preparedPlansGo" ((PCons (PCon "PreparedRun" PWild PWild (PVar "plans")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EApp (EApp (EVar "prependPlans") (EVar "plans")) (EVar "acc"))))
(DFunDef false "preparedPlansGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "prependPlans" (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "prependPlans" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependPlans" ((PCons (PVar "plan") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "prependPlans") (EVar "rest")) (EBinOp "::" (EVar "plan") (EVar "acc"))))
(DTypeSig false "validateHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyCon "WrittenProgram") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "HelperValidation"))))))
(DFunDef false "validateHelperPlans" ((PVar "planEnv") (PVar "baseline") (PVar "written") (PVar "plans0")) (ELetGroup ((lgb "known" (clause () (EApp (EVar "helperDiagIndex") (EVar "baseline")))) (lgb "withoutHelpers" (clause ((PVar "rejected") (PVar "fault")) (ERecordCreate "HelperValidation" ((fa "trees" (EApp (EVar "fst") (EApp (EApp (EVar "helperElaboration") (EVar "written")) (EListLit)))) (fa "helpers" (EListLit)) (fa "rejected" (EVar "rejected")) (fa "fault" (EVar "fault")))))) (lgb "go" (clause ((PVar "plans") (PVar "rejected")) (EBlock (DoLet false false (PCon "PropHelpers" (PVar "helpers") (PVar "decls")) (EApp (EApp (EVar "propHelpersForPlans") (EVar "planEnv")) (EVar "plans"))) (DoExpr (EMatch (EVar "helpers") (arm (PList) () (EApp (EApp (EVar "withoutHelpers") (EVar "rejected")) (EVar "None"))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "diags")) (EApp (EApp (EVar "helperElaboration") (EVar "written")) (EVar "decls"))) (DoLet false false (PVar "delta") (EApp (EApp (EVar "helperDiagDelta") (EVar "known")) (EVar "diags"))) (DoLet false false (PVar "helperFiles") (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "helpers")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "bad") (PVar "unexpected")) (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "helperFiles")) (EVar "delta")) (EVar "omEmpty")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EApp (EVar "omKeys") (EVar "bad"))) (EIf (EVar "unexpected") (EApp (EApp (EVar "withoutHelpers") (EVar "rejected")) (EApp (EVar "Some") (ELit (LString "property helper elaboration produced an unattributed diagnostic")))) (ERecordCreate "HelperValidation" ((fa "trees" (EVar "trees")) (fa "helpers" (EVar "helpers")) (fa "rejected" (EVar "rejected")) (fa "fault" (EVar "None"))))) (EBlock (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeHelperFailures") (EVar "rejected")) (EVar "bad"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "filterHelperPlans") (EVar "planEnv")) (EVar "merged")) (EVar "plans"))) (EVar "merged")))))))))))))) (EApp (EApp (EVar "go") (EVar "plans0")) (EVar "omEmpty"))))
(DTypeSig false "helperElaboration" (TyFun (TyCon "WrittenProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "helperElaboration" ((PVar "program") (PVar "decls")) (EBlock (DoLet false false (PVar "written") (ERecordUpdate (EVar "program") ((fa "modules" (EApp (EApp (EVar "injectIntoLast") (EVar "decls")) (EFieldAccess (EVar "program") "modules")))))) (DoLet false false (PTuple (PTuple (PVar "core") (PVar "modules")) (PVar "facts") (PVar "diags")) (EApp (EVar "elaborateModulesMangled") (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "written") "runtime")) (EFieldAccess (EVar "written") "core"))) (EFieldAccess (EVar "written") "modules")))) (DoExpr (ETuple (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")))) (EVar "diags")))))
(DTypeSig false "helperElabDiags" (TyFun (TyCon "WrittenProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))
(DFunDef false "helperElabDiags" ((PVar "program")) (EBlock (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EFieldAccess (EVar "program") "core"))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "program") "runtime")) (EFieldAccess (EVar "program") "core"))) (EFieldAccess (EVar "program") "modules")))) (DoExpr (EBinOp "++" (EFieldAccess (EVar "elab") "erResidual") (EApp (EApp (EVar "perModuleErrors") (EFieldAccess (EVar "elab") "erPerModule")) (EListLit))))))
(DTypeSig false "perModuleErrors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "perModuleErrors" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "perModuleErrors" ((PCons (PTuple (PVar "mid") (PTuple (PVar "errors") PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "perModuleErrors") (EVar "rest")) (EApp (EApp (EApp (EVar "prependTcRows") (EVar "mid")) (EVar "errors")) (EVar "acc"))))
(DTypeSig false "prependTcRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "prependTcRows" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependTcRows" ((PVar "mid") (PCons (PVar "diag") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "prependTcRows") (EVar "mid")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "mid") (EVar "diag")) (EVar "acc"))))
(DTypeSig false "helperDiagIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "helperDiagIndex" ((PList)) (EVar "omEmpty"))
(DFunDef false "helperDiagIndex" ((PCons (PVar "diag") (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "tcDiagGoalKey") (EVar "diag"))) (ELit LUnit)) (EApp (EVar "helperDiagIndex") (EVar "rest"))))
(DTypeSig false "helperDiagDelta" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "helperDiagDelta" (PWild (PList)) (EListLit))
(DFunDef false "helperDiagDelta" ((PVar "baseline") (PCons (PVar "diag") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "tcDiagGoalKey") (EVar "diag"))) (EVar "baseline")) (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "diag") (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "helperFileIndex" (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "helperFileIndex" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "helperFileIndex" ((PCons (PCon "PropHelper" (PVar "word") PWild PWild) (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EBinOp "++" (EBinOp "++" (ELit (LString "<property-helper:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ">")))) (EVar "word")) (EVar "acc"))))
(DTypeSig false "helperDiagFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "Bool")))))))
(DFunDef false "helperDiagFailures" (PWild (PList) (PVar "bad") (PVar "unexpected")) (ETuple (EVar "bad") (EVar "unexpected")))
(DFunDef false "helperDiagFailures" ((PVar "files") (PCons (PTuple PWild (PCon "TcDiag" PWild PWild (PVar "loc") (PVar "message") PWild PWild)) (PVar "rest")) (PVar "bad") (PVar "unexpected")) (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" (PVar "file") PWild PWild PWild PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "file")) (EVar "files")) (arm (PCon "Some" (PVar "word")) () (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "files")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EVar "message")) (EVar "bad"))) (EVar "unexpected"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "files")) (EVar "rest")) (EVar "bad")) (EVar "True"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "files")) (EVar "rest")) (EVar "bad")) (EVar "True")))))
(DTypeSig false "mergeHelperFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "mergeHelperFailures" ((PVar "prior") (PVar "next")) (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EApp (EVar "omKeys") (EVar "next"))) (EVar "prior")) (EVar "next")))
(DTypeSig false "mergeHelperFailureKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "mergeHelperFailureKeys" ((PList) (PVar "acc") PWild) (EVar "acc"))
(DFunDef false "mergeHelperFailureKeys" ((PCons (PVar "word") (PVar "rest")) (PVar "acc") (PVar "next")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "next")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EVar "rest")) (EVar "acc")) (EVar "next"))) (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EVar "message")) (EVar "acc"))) (EVar "next")))))
(DTypeSig false "filterHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan"))))))
(DFunDef false "filterHelperPlans" ((PVar "env") (PVar "rejected")) (EApp (EVar "filterList") (EApp (EApp (EVar "planHasNoRejectedCarrier") (EVar "env")) (EVar "rejected"))))
(DTypeSig false "planHasNoRejectedCarrier" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "GenPlan") (TyCon "Bool")))))
(DFunDef false "planHasNoRejectedCarrier" ((PVar "env") (PVar "rejected") (PVar "plan")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "customRejected") (EVar "rejected"))) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EListLit (EVar "plan"))))))
(DTypeSig false "plansHaveNoRejectedCarrier" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "Bool")))))
(DFunDef false "plansHaveNoRejectedCarrier" ((PVar "env") (PVar "rejected") (PVar "plans")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "customRejected") (EVar "rejected"))) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans")))))
(DTypeSig false "customRejected" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "CustomPlan") (TyCon "Bool"))))
(DFunDef false "customRejected" ((PVar "rejected") (PCon "CustomPlan" PWild PWild (PVar "word"))) (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "rejected")))
(DTypeSig false "bridgedPropRows" (TyFun (TyCon "Engine") (TyFun (TyCon "NativePropLeaf") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "HelperValidation") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "bridgedPropRows" ((PVar "engine") (PVar "leaf") (PVar "target") (PVar "requests") (PVar "validation")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EFieldAccess (EVar "validation") "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "preparedResults") (EApp (EApp (EVar "map") (EApp (EApp (EVar "preparedPlanError") (EVar "label")) (EVar "err"))) (EVar "requests")))) (arm (PCon "Ok" (PTuple (PVar "env") (PVar "planned"))) () (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedNativeRows") (EVar "label")) (EVar "leaf")) (EApp (EApp (EApp (EApp (EVar "rejectUnbridged") (EVar "env")) (EVar "label")) (EVar "validation")) (EVar "planned"))) (EVar "target")) (EApp (EVar "planModules") (EFieldAccess (EVar "validation") "trees"))))))))
(DTypeSig false "rejectUnbridged" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "HelperValidation") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectUnbridged" ((PVar "env") (PVar "label") (PVar "validation") (PVar "rows")) (EMatch (EFieldAccess (EVar "validation") "fault") (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EApp (EVar "rejectPreparedProtocolCustom") (EVar "env")) (EVar "label")) (EVar "message")) (EVar "rows"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "rejectPreparedHelpers") (EVar "env")) (EVar "label")) (EFieldAccess (EVar "validation") "rejected")) (EVar "rows")))))
(DTypeSig false "runPreparedNativeRows" (TyFun (TyCon "String") (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "runPreparedNativeRows" ((PVar "engine") (PVar "leaf") (PVar "rows") (PVar "target") (PVar "modules")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rows")) (EApp (EApp (EApp (EApp (EVar "leaf") (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EVar "modules")) (EApp (EVar "preparedRequests") (EVar "rows")))))
(DTypeSig false "preparedRequests" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PropRequest"))))
(DFunDef false "preparedRequests" ((PList)) (EListLit))
(DFunDef false "preparedRequests" ((PCons (PCon "PreparedRun" (PVar "request") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "request") (EApp (EVar "preparedRequests") (EVar "rest"))))
(DFunDef false "preparedRequests" ((PCons PWild (PVar "rest"))) (EApp (EVar "preparedRequests") (EVar "rest")))
(DTypeSig false "preparedResults" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "preparedResults" ((PList)) (EListLit))
(DFunDef false "preparedResults" ((PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest"))) (EBinOp "::" (EVar "result") (EApp (EVar "preparedResults") (EVar "rest"))))
(DFunDef false "preparedResults" ((PCons PWild (PVar "rest"))) (EApp (EVar "preparedResults") (EVar "rest")))
(DTypeSig false "mergeNativePreparedRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyCon "PropResult"))))))
(DFunDef false "mergeNativePreparedRows" (PWild (PList) (PList)) (EListLit))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PList) (PCons PWild PWild)) (EListLit (EApp (EVar "unexpectedNativeProtocolResult") (EVar "engine"))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest")) (PVar "native")) (EBinOp "::" (EApp (EApp (EVar "propResultForEngine") (EVar "engine")) (EVar "result")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EVar "native"))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedRun" (PVar "request") PWild PWild) (PVar "rest")) (PList)) (EBinOp "::" (EApp (EApp (EVar "nativeProtocolResult") (EVar "engine")) (EVar "request")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EListLit))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedRun" PWild PWild PWild) (PVar "rest")) (PCons (PVar "native") (PVar "nativeRest"))) (EBinOp "::" (EVar "native") (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EVar "nativeRest"))))
(DTypeSig false "preparedPlanError" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyCon "PropRequest") (TyCon "PreparedPropRequest")))))
(DFunDef false "preparedPlanError" ((PVar "engine") (PVar "err") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases"))))
(DTypeSig false "rejectPreparedHelpers" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectPreparedHelpers" ((PVar "env") (PVar "engine") (PVar "rejected") (PVar "requests")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "row" (PCon "PreparedResult" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PAs "row" (PCon "PreparedRun" (PVar "request") PWild (PVar "plans"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "plansHaveNoRejectedCarrier") (EVar "env")) (EVar "rejected")) (EVar "plans")) (EBinOp "::" (EVar "row") (EVar "next")) (EBinOp "::" (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EVar "helperCapabilityResult") (EVar "env")) (EVar "engine")) (EVar "request")) (EVar "rejected")) (EVar "plans"))) (EVar "next")))))))) (EApp (EVar "go") (EVar "requests"))))
(DTypeSig false "rejectPreparedProtocolCustom" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectPreparedProtocolCustom" ((PVar "env") (PVar "engine") (PVar "message") (PVar "requests")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "row" (PCon "PreparedResult" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PAs "row" (PCon "PreparedRun" (PVar "request") PWild (PVar "plans"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans")) (arm (PList) () (EBinOp "::" (EVar "row") (EVar "next"))) (arm PWild () (EBinOp "::" (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EVar "helperProtocolResult") (EVar "engine")) (EVar "message")) (EVar "request"))) (EVar "next"))))))))) (EApp (EVar "go") (EVar "requests"))))
(DTypeSig false "helperProtocolResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyCon "PropResult")))))
(DFunDef false "helperProtocolResult" ((PVar "engine") (PVar "message") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EVar "message")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "helperCapabilityResult" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "PropResult")))))))
(DFunDef false "helperCapabilityResult" ((PVar "env") (PVar "engine") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PVar "rejected") (PVar "plans")) (EMatch (EApp (EApp (EVar "firstRejectedCarrier") (EVar "rejected")) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans"))) (arm (PCon "Some" (PCon "CustomPlan" PWild (PVar "carrier") (PVar "word"))) () (EBlock (DoLet false false (PVar "detail") (EApp (EApp (EVar "optionOr") (ELit (LString "typed helper could not be elaborated"))) (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "rejected")))) (DoLet false false (PVar "err") (EApp (EApp (EApp (EApp (EApp (EVar "PlanError") (EVar "name")) (ELit (LString "$property-helper"))) (EVar "carrier")) (EVar "PEUnusableArbitrary")) (EVar "detail"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (ELit (LString "property helper rejection lost its carrier"))) (EVar "seed")) (EVar "cases")))))
(DTypeSig false "firstRejectedCarrier" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CustomPlan")) (TyApp (TyCon "Option") (TyCon "CustomPlan")))))
(DFunDef false "firstRejectedCarrier" (PWild (PList)) (EVar "None"))
(DFunDef false "firstRejectedCarrier" ((PVar "rejected") (PCons (PAs "custom" (PCon "CustomPlan" PWild PWild (PVar "word"))) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "rejected")) (EApp (EVar "Some") (EVar "custom")) (EIf (EVar "otherwise") (EApp (EApp (EVar "firstRejectedCarrier") (EVar "rejected")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nativeProtocolResult" (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyCon "PropResult"))))
(DFunDef false "nativeProtocolResult" ((PVar "engine") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner returned no selected result")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "unexpectedNativeProtocolResult" (TyFun (TyCon "String") (TyCon "PropResult")))
(DFunDef false "unexpectedNativeProtocolResult" ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner>")))) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner returned an unexpected selected result")))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "propResultForEngine" (TyFun (TyCon "String") (TyFun (TyCon "PropResult") (TyCon "PropResult"))))
(DFunDef false "propResultForEngine" ((PVar "engine") (PCon "PropResult" PWild (PVar "name") (PVar "status") (PVar "kind") (PVar "detail") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "status")) (EVar "kind")) (EVar "detail")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "planModules" (TyFun (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyCon "PlanModule"))))
(DFunDef false "planModules" ((PVar "trees")) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (ELit (LString "core"))) (EFieldAccess (EFieldAccess (EVar "trees") "written") "core")) (EFieldAccess (EVar "trees") "core")) (EApp (EApp (EVar "planModulesGo") (EFieldAccess (EFieldAccess (EVar "trees") "written") "modules")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "planModulesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "PlanModule")))))
(DFunDef false "planModulesGo" ((PList) (PList)) (EListLit))
(DFunDef false "planModulesGo" ((PCons (PTuple (PVar "_rawId") (PVar "rawDecls")) (PVar "rawRest")) (PCons (PTuple (PVar "runtimeId") (PVar "runtimeDecls")) (PVar "runtimeRest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (EVar "runtimeId")) (EVar "rawDecls")) (EVar "runtimeDecls")) (EApp (EApp (EVar "planModulesGo") (EVar "rawRest")) (EVar "runtimeRest"))))
(DFunDef false "planModulesGo" (PWild PWild) (EListLit))
(DTypeSig false "rootPlanModuleId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rootPlanModuleId" ((PList) (PVar "fallback")) (EVar "fallback"))
(DFunDef false "rootPlanModuleId" ((PList (PTuple (PVar "moduleId") PWild)) PWild) (EVar "moduleId"))
(DFunDef false "rootPlanModuleId" ((PCons PWild (PVar "rest")) (PVar "fallback")) (EApp (EApp (EVar "rootPlanModuleId") (EVar "rest")) (EVar "fallback")))
(DTypeSig false "propRequestsFor" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyApp (TyCon "List") (TyCon "PropRequest")))))))
(DFunDef false "propRequestsFor" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EVar "pins")) (EApp (EVar "engineName") (EVar "engine"))) (EApp (EVar "propSeedValue") (ELit LUnit))) (EFieldAccess (EVar "options") "cases")) (EApp (EApp (EVar "filterPropsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "filterProps") (EFieldAccess (EVar "target") "decls")))))
(DTypeSig false "propRequestsForGo" (TyFun (TyCon "TargetPins") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "PropRequest"))))))))
(DFunDef false "propRequestsForGo" ((PVar "pins") (PVar "engine") (PVar "seed") (PVar "cases") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "request") (EMatch (EApp (EApp (EApp (EApp (EVar "targetPin") (EVar "pins")) (EVar "PropPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EApp (EApp (EVar "pinSeedOr") (EVar "seed")) (EVar "pin"))) (EApp (EApp (EVar "pinCasesOr") (EVar "cases")) (EVar "pin")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))))) (DoExpr (EBinOp "::" (EVar "request") (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "pinSeedOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinSeedOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinSeed")))
(DTypeSig false "pinCasesOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinCasesOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinCases")))
(DTypeSig false "testDeclsReportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "testDeclsReportPinned" ((PVar "options") (PVar "target") (PVar "pins") (PVar "rows")) (ELetGroup ((lgb "rowsOf" (clause ((PVar "engine")) (EApp (EApp (EVar "map") (EApp (EVar "tagWithEngine") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportOn") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "rows")))))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "flatMap") (EVar "rowsOf")) (EFieldAccess (EVar "options") "engines")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tagWithEngine" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")) (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "tagWithEngine" ((PVar "e") (PTuple (PVar "name") (PVar "line") (PVar "result"))) (ETuple (EVar "e") (EVar "name") (EVar "line") (EVar "result")))
(DTypeSig false "testDeclsReportOn" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))))))
(DFunDef false "testDeclsReportOn" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "rows")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerTestRows") (EFieldAccess (EVar "rows") "worker"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledTestsReport") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "backend")) (EFieldAccess (EVar "rows") "merged")))))
(DTypeSig false "compiledTestsReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))
(DFunDef false "compiledTestsReport" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "backend") (PVar "merged")) (EBlock (DoLet false false (PVar "tests") (EApp (EApp (EVar "filterTestsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild PWild (PVar "ordinary") (PVar "pinned"))) () (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "pins")) (EVar "tests")) (EVar "ordinary")) (EVar "pinned"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "ordinary") (PVar "pinned")) (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "pins")) (EVar "tests"))) (DoLet false false (PVar "ordinaryResults") (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EVar "ordinary"))) (DoLet false false (PVar "pinnedResults") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EListLit (EVar "t"))))) (EVar "pinned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "pins")) (EVar "tests")) (EVar "ordinaryResults")) (EVar "pinnedResults")))))))))
(DTypeSig false "notExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "notExpectedNativeError" ((PVar "engine") (PVar "pins") (PTuple (PVar "name") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "pins")) (EVar "name"))))
(DTypeSig false "isExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isExpectedNativeError" ((PVar "engine") (PVar "pins") (PVar "name")) (EMatch (EApp (EApp (EApp (EApp (EVar "targetPin") (EVar "pins")) (EVar "TestPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EMatch (EFieldAccess (EVar "pin") "pinExpected") (arm (PCon "Some" (PCon "ExpectError" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "nativeTestArms" (TyFun (TyCon "Engine") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))
(DFunDef false "nativeTestArms" ((PVar "engine") (PVar "pins") (PVar "tests")) (ETuple (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "notExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "pins"))) (EVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "isExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "pins")) (EApp (EVar "fst3") (EVar "t"))))) (EVar "tests"))))
(DTypeSig false "nativeTestsWithPinnedErrors" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "ExResult")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "nativeTestsWithPinnedErrors" ((PVar "engine") (PVar "pins") (PVar "xs0") (PVar "ordinary0") (PVar "pinned0")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild) (EListLit)) (clause ((PCons (PTuple (PVar "name") (PVar "line") PWild) (PVar "rest")) (PVar "ordinary") (PVar "pinned")) (EIf (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "pins")) (EVar "name")) (EMatch (EVar "pinned") (arm (PCons (PList (PVar "result")) (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PCons PWild (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EListLit))))) (EMatch (EVar "ordinary") (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EListLit)) (EVar "pinned")))) (arm (PCons (PVar "result") (PVar "ordinaryRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinaryRest")) (EVar "pinned"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "ordinary0")) (EVar "pinned0"))))
(DTypeSig false "noSelectedResult" (TyFun (TyCon "String") (TyCon "ExResult")))
(DFunDef false "noSelectedResult" ((PVar "engine")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " test runner returned no selected result")))))
(DTypeSig true "testHelpText" (TyCon "String"))
(DFunDef false "testHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka test — Run doctests + property tests\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka test [--native | --engines eval,native,wasm,vm] [--json | --quiet]\n")) (ELit (LString "              [--filter <substring>] [--seed <n>] [--cases <n>]\n")) (ELit (LString "              [--policy <file>] [file.mdk | dir]\n")) (ELit (LString "\n")) (ELit (LString "  --native            run doctests, properties and `test \"…\"` decls through a\n")) (ELit (LString "                      compiled native binary (the default; shorthand\n")) (ELit (LString "                      for --engines native)\n")) (ELit (LString "  --engines e1,e2,...  run the listed engine set (known: eval, native,\n")) (ELit (LString "                      wasm, vm); all selected engines must pass. `eval`\n")) (ELit (LString "                      walks the tree and `vm` executes bytecode. `wasm` builds for\n")) (ELit (LString "                      wasmgc/node and runs it under node; property tests\n")) (ELit (LString "                      follow this selection\n")) (ELit (LString "  --json               emit a {\"file\":...,\"engine\":...,\"doctests\":...,\n")) (ELit (LString "                      \"properties\":...,\"tests\":...,\"summary\":...} JSON\n")) (ELit (LString "                      object instead of human text (single file.mdk target\n")) (ELit (LString "                      only; agrees with the human report's pass/fail counts\n")) (ELit (LString "                      on all three phases)\n")) (ELit (LString "  --quiet              print only what is not a plain pass: a passing doctest,\n")) (ELit (LString "                      property or `test \"…\"` prints no line, and neither does\n")) (ELit (LString "                      the `running doctests in <file>` header or a test's\n")) (ELit (LString "                      `running` line. A failure keeps its verdict line, its\n")) (ELit (LString "                      detail and its seed; summary\n")) (ELit (LString "                      lines, refusals and the exit code do not change, on\n")) (ELit (LString "                      every engine. Cannot be combined with --json\n")) (ELit (LString "  --filter <substring> restrict to doctests/`test \"…\"`/`prop \"…\"` whose\n")) (ELit (LString "                      name (or, for a doctest, input expression) contains\n")) (ELit (LString "                      <substring>\n")) (ELit (LString "  --seed <n>           seed the property-test RNG (printed on every prop\n")) (ELit (LString "                      failure so the counterexample is replayable); never\n")) (ELit (LString "                      affects a program under test's own random draws\n")) (ELit (LString "  --cases <n>           run each property with <n> generated cases\n")) (ELit (LString "                      instead of the default 100\n")) (ELit (LString "  --policy <file>      hold the run to the policy in <file>, the file\n")) (ELit (LString "                      `medaka run --policy` reads. Needs `--engines vm`: only\n")) (ELit (LString "                      the VM starts a program under a policy. Without one, a\n")) (ELit (LString "                      test that starts a subprocess is refused on the VM;\n")) (ELit (LString "                      under a policy that grants `Exec` it runs. The report\n")) (ELit (LString "                      is written to standard output and each test is marked\n")) (ELit (LString "                      on standard error, so `Stdout` and `Stderr` are granted\n")) (ELit (LString "                      besides what the file grants\n")) (ELit (LString "\n")) (ELit (LString "  --eval-worker         internal evaluator worker, invoked by the test runner\n")) (ELit (LString "\n")) (ELit (LString "Random draws in the program under test use one seed per run: MEDAKA_SEED\n")) (ELit (LString "when set, else OS entropy. A run whose tests failed prints `seed: N (rerun with\n")) (ELit (LString "MEDAKA_SEED=N)` after the summary; a failing --json run adds a top-level\n")) (ELit (LString "`seed` member instead and keeps stderr empty. An abort under the eval\n")) (ELit (LString "engine (a runtime error, a stack overflow, running out of memory) ends the\n")) (ELit (LString "run with no summary: a single-file run prints the seed line on stderr after\n")) (ELit (LString "the error, a directory or project run prints it once on stdout, and under\n")) (ELit (LString "--json the run --json error envelope goes to stderr with a top-level `seed`\n")) (ELit (LString "(nothing on stdout).\n")) (ELit (LString "\n")) (ELit (LString "--native and --engines are mutually exclusive. With neither, the default\n")) (ELit (LString "is the native backend alone.\n")) (ELit (LString "\n")) (ELit (LString "--engines wasm needs MEDAKA_WASM_EMITTER set to a wasm emitter (build one\n")) (ELit (LString "with `sh test/wasm/build_wasm_oracle.sh`), wasm-tools and node on PATH, and\n")) (ELit (LString "<root>/test/wasm/run.js, where <root> is MEDAKA_ROOT, else the directory of\n")) (ELit (LString "the medaka binary. A missing piece is reported once per file, before\n")) (ELit (LString "anything is built, and that file fails.\n")) (ELit (LString "\n")) (ELit (LString "With no target, tests the project containing the current directory: the\n")) (ELit (LString "nearest directory at or above it with a medaka.toml, walked like a dir\n")) (ELit (LString "target. Outside any project, pass a file.mdk or dir target.\n")))))
(DTypeSig true "testArgSpec" (TyCon "ArgSpec"))
(DFunDef false "testArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "test"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--native")))) (ELit (LString "shorthand for --engines native"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "print failures and summaries only"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--engines")))) (ELit (LString "eval,native,wasm,vm"))) (ELit (LString "engines to run each example under"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--filter")))) (ELit (LString "SUBSTRING"))) (ELit (LString "run only matching examples"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--seed")))) (ELit (LString "N"))) (ELit (LString "seed the property RNG"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--cases")))) (ELit (LString "N"))) (ELit (LString "property cases per test"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "policy the vm engine's run is held to"))) (EApp (EVar "internal") (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--eval-worker")))) (ELit (LString "INTERNAL: run the isolated interpreter worker"))))))))
(DTypeSig true "parseTestIntFlag" (TyFun (TyCon "String") (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "parseTestIntFlag" ((PVar "nm") (PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (EVar "nm")) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "s")) () (EMatch (EApp (EVar "Int.parse") (EVar "s")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "n")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "nm"))) (ELit (LString " requires an integer value, got `"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "`")))))))))
(DTypeSig true "parseTestCasesFlag" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseTestCasesFlag" ((PVar "a")) (EMatch (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--cases"))) (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--cases requires a positive integer, got ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "n")))))))
(DTypeSig true "parseTestEngines" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseTestEngines" ((PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flagValue") (ELit (LString "--engines"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--native"))) (EVar "a"))) (arm (PTuple (PCon "Some" PWild) (PCon "True")) () (EApp (EVar "Err") (ELit (LString "--native and --engines are mutually exclusive; --native is shorthand for --engines native")))) (arm (PTuple (PCon "Some" (PVar "spec")) (PCon "False")) () (EApp (EVar "parseEngineList") (EVar "spec"))) (arm (PTuple (PCon "None") (PCon "True")) () (EApp (EVar "Ok") (EListLit (EVar "EngNative")))) (arm (PTuple (PCon "None") (PCon "False")) () (EApp (EVar "Ok") (EListLit (EVar "EngNative"))))))
(DTypeSig true "adoptTestPolicy" (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "adoptTestPolicy" ((PVar "a") (PVar "engines")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--policy"))) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "path")) () (EIf (EApp (EVar "not") (EApp (EVar "onlyVm") (EVar "engines"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--policy holds a run on the vm engine only, and this run's engines are ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "engineName")) (EVar "engines"))))) (ELit (LString "; pass `--engines vm` with it")))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the policy ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readPolicy") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testPolicyRef")) (EApp (EVar "Some") (EVar "path")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit))))))))))))
(DTypeSig false "onlyVm" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "onlyVm" ((PList (PCon "EngVm"))) (EVar "True"))
(DFunDef false "onlyVm" (PWild) (EVar "False"))
(DTypeSig true "parseTestQuiet" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Report"))))
(DFunDef false "parseTestQuiet" ((PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flag") (ELit (LString "--quiet"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (arm (PTuple (PCon "True") (PCon "True")) () (EApp (EVar "Err") (ELit (LString "--quiet and --json do not combine; --json already prints no per-test lines")))) (arm (PTuple (PCon "True") (PCon "False")) () (EApp (EVar "Ok") (EVar "OmitPlainPasses"))) (arm (PTuple (PCon "False") PWild) () (EApp (EVar "Ok") (EVar "EveryRow")))))
(DTypeSig false "parseEngineList" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseEngineList" ((PVar "spec")) (EBlock (DoLet false false (PVar "names") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "spec")) (EApp (EVar "map") (EVar "trimAscii"))) (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "")))))) (EVar "unique"))) (DoExpr (EMatch (EVar "names") (arm (PList) () (EApp (EVar "Err") (ELit (LString "--engines requires at least one of: eval, native, wasm, vm")))) (arm PWild () (EApp (EVar "parseEngineNames") (EVar "names")))))))
(DTypeSig false "parseEngineNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseEngineNames" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "parseEngineNames" ((PCons (PVar "n") (PVar "rest"))) (EMatch (EApp (EVar "engineOfName") (EVar "n")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown engine `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` (known: eval, native, wasm, vm)"))))) (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "e") (EVar "$sec$s")))) (EApp (EVar "parseEngineNames") (EVar "rest"))))))
(DTypeSig false "engineOfName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Engine"))))
(DFunDef false "engineOfName" ((PLit (LString "eval"))) (EApp (EVar "Some") (EVar "EngInterp")))
(DFunDef false "engineOfName" ((PLit (LString "native"))) (EApp (EVar "Some") (EVar "EngNative")))
(DFunDef false "engineOfName" ((PLit (LString "wasm"))) (EApp (EVar "Some") (EVar "EngWasm")))
(DFunDef false "engineOfName" ((PLit (LString "vm"))) (EApp (EVar "Some") (EVar "EngVm")))
(DFunDef false "engineOfName" (PWild) (EVar "None"))
(DTypeSig true "initTestSeed" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "initTestSeed" (PWild) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED"))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "Int.parse") (EVar "text")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EApp (EVar "adoptTestSeed") (EVar "n")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_SEED must be a decimal integer, got ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString ""))))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "adoptTestSeed") (EApp (EVar "entropySeed") (EApp (EVar "osEntropyBytes") (ELit (LInt 8)))))))))
(DTypeSig false "entropySeed" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "entropySeed" ((PVar "bytes")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EVar "b")))) (ELit (LInt 0))) (EApp (EApp (EVar "take") (ELit (LInt 7))) (EApp (EVar "toList") (EVar "bytes")))))
(DTypeSig false "adoptTestSeed" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "adoptTestSeed" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testSeedRef")) (EApp (EVar "Some") (EVar "n")))) (DoExpr (EApp (EVar "seedRunRng") (EVar "n")))))
(DTypeSig false "testSeedLine" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "testSeedLine" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " (rerun with MEDAKA_SEED="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ")"))))
(DTypeSig false "armAbortReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Unit")))
(DFunDef false "armAbortReport" ((PVar "engines")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) ((GBool (EApp (EVar "hasInterpEngine") (EVar "engines")))) (EIf (EUnOp "!" (EVar "runJsonMode")) (EApp (EApp (EVar "setAbortReport") (ELit (LString ""))) (EApp (EVar "abortEnvelopeTemplate") (ELit LUnit))) (EApp (EApp (EVar "setAbortReport") (EApp (EVar "testSeedLine") (EVar "n"))) (ELit (LString ""))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "abortEnvelopeTemplate" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "abortEnvelopeTemplate" (PWild) (EBlock (DoLet false false (PVar "diag") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EPanic")) (ELit (LString "\u{02}"))) (EVar "None"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "cjAllToJsonWith") (EApp (EVar "abortEnvelopeFields") (ELit LUnit))) (EListLit (ETuple (EUnOp "!" (EVar "currentEvalFile")) (ELit (LString "")) (EListLit (EVar "diag"))))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"code\":\"E-PANIC\""))) (ELit (LString "\"code\":\"\u{01}\"")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"message\":\"\\u0002\""))) (ELit (LString "\"message\":\"\u{02}\"")))))))
(DTypeSig true "printTestSeedLine" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printTestSeedLine" (PWild) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "putStrLn") (EApp (EVar "testSeedLine") (EVar "n")))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "seedHintUnless" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "seedHintUnless" ((PVar "ok")) (EIf (EVar "ok") (EVar "True") (EBlock (DoExpr (EApp (EVar "printTestSeedLine") (ELit LUnit))) (DoExpr (EVar "False")))))
(DTypeSig false "dropSeedLine" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "dropSeedLine" ((PVar "out")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EApp (EVar "testSeedLine") (EVar "n")) (ELit (LString "\n")))) (ELit (LString ""))) (EVar "out"))) (DoExpr (ETuple (EVar "shown") (EBinOp "/=" (EVar "shown") (EVar "out")))))) (arm (PCon "None") () (ETuple (EVar "out") (EVar "False")))))
(DTypeSig true "runTestOne" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestOne" ((PVar "options") (PVar "report") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTest") (EVar "options")) (EVar "report")) (EVar "rtPath")) (EVar "corePath")) (EVar "target")) (EVar "roots"))) (DoExpr (EIf (EApp (EVar "not") (EVar "ok")) (EApp (EVar "stageExit") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EVar "putStrLn") (EApp (EVar "walkAckLine") (EVar "target"))) (ELit LUnit))))))
(DTypeSig false "cliAllDoctestRunsOk" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Bool")))
(DFunDef false "cliAllDoctestRunsOk" ((PList)) (EVar "True"))
(DFunDef false "cliAllDoctestRunsOk" ((PCons (PTuple PWild (PVar "run")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "run")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "run")) (ELit (LInt 0)))) (EApp (EVar "cliAllDoctestRunsOk") (EVar "rest"))))
(DTypeSig false "cliMergedDoctestRun" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "RunResult")))
(DFunDef false "cliMergedDoctestRun" ((PVar "runs")) (ELetGroup ((lgb "addRun" (clause ((PCon "RunResult" (PVar "t") (PVar "p") (PVar "f") (PVar "e") (PVar "d")) (PTuple PWild (PCon "RunResult" (PVar "t2") (PVar "p2") (PVar "f2") (PVar "e2") (PVar "d2")))) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (EBinOp "+" (EVar "t") (EVar "t2"))) (EBinOp "+" (EVar "p") (EVar "p2"))) (EBinOp "+" (EVar "f") (EVar "f2"))) (EBinOp "+" (EVar "e") (EVar "e2"))) (EBinOp "++" (EVar "d") (EVar "d2")))))) (EApp (EApp (EApp (EVar "fold") (EVar "addRun")) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))) (EVar "runs"))))
(DTypeSig false "cliExampleJson" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json"))))
(DFunDef false "cliExampleJson" ((PVar "engine") (PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EApp (EVar "exampleLine") (EVar "ex")))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex")))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "engineName") (EVar "engine"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "cliDoctestsJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Json")))
(DFunDef false "cliDoctestsJson" ((PVar "runs")) (EBlock (DoLet false false (PVar "run") (EApp (EVar "cliMergedDoctestRun") (EVar "runs"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EVar "flatMap") (EVar "cliEngineExamplesJson")) (EVar "runs")))))))))
(DTypeSig false "cliEngineExamplesJson" (TyFun (TyTuple (TyCon "Engine") (TyCon "RunResult")) (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "cliEngineExamplesJson" ((PTuple (PVar "engine") (PVar "run"))) (EApp (EApp (EVar "map") (EApp (EVar "cliExampleJson") (EVar "engine"))) (EApp (EVar "runDetails") (EVar "run"))))
(DTypeSig false "cliTypeErrorField" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypeErrorField" ((PCon "Err" (PVar "err"))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EVar "renderTestReportError") (EVar "err"))))))
(DFunDef false "cliTypeErrorField" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig false "cliTypecheckSkippedField" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypecheckSkippedField" ((PCon "False")) (EListLit))
(DFunDef false "cliTypecheckSkippedField" ((PCon "True")) (EListLit (ETuple (ELit (LString "typecheckSkipped")) (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "cliDoctestRunEngineNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "Engine"))))
(DFunDef false "cliDoctestRunEngineNames" ((PList)) (EListLit))
(DFunDef false "cliDoctestRunEngineNames" ((PCons (PTuple (PVar "e") PWild) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "cliDoctestRunEngineNames") (EVar "rest"))))
(DTypeSig false "cliPrimaryEngineName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "cliPrimaryEngineName" ((PList)) (ELit (LString "unknown")))
(DFunDef false "cliPrimaryEngineName" ((PCons (PVar "e") PWild)) (EApp (EVar "engineName") (EVar "e")))
(DTypeSig true "cliGradedTestReportOk" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Bool")))
(DFunDef false "cliGradedTestReportOk" ((PCon "Err" PWild)) (EVar "False"))
(DFunDef false "cliGradedTestReportOk" ((PCon "Ok" (PVar "graded"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "cliAllDoctestRunsOk") (EFieldAccess (EVar "graded") "doctests")) (EApp (EVar "allGradedPropsPass") (EFieldAccess (EVar "graded") "props"))) (EApp (EVar "allGradedTestsPass") (EFieldAccess (EVar "graded") "tests"))))
(DTypeSig false "allGradedPropsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Bool")))
(DFunDef false "allGradedPropsPass" ((PList)) (EVar "True"))
(DFunDef false "allGradedPropsPass" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EApp (EVar "allGradedPropsPass") (EVar "rest"))))
(DTypeSig false "allGradedTestsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool")))
(DFunDef false "allGradedTestsPass" ((PList)) (EVar "True"))
(DFunDef false "allGradedTestsPass" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EApp (EVar "allGradedTestsPass") (EVar "rest"))))
(DTypeSig false "cliGradedPropJson" (TyFun (TyCon "GradedProp") (TyCon "Json")))
(DFunDef false "cliGradedPropJson" ((PVar "row")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "raw")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "raw")))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "raw")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "raw")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "raw")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "raw"))))) (EApp (EVar "cliIssueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "cliPinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
(DTypeSig false "cliGradedTestJson" (TyFun (TyCon "GradedTest") (TyCon "Json")))
(DFunDef false "cliGradedTestJson" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EVar "engine"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedTestStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedTestRawStatus") (EVar "row"))))) (EApp (EVar "cliRawTestOperands") (EVar "raw"))) (EApp (EVar "cliIssueField") (EApp (EVar "gradedTestIssue") (EVar "row")))) (EApp (EVar "cliPinField") (EApp (EVar "gradedTestPinDetail") (EVar "row"))))))))
(DTypeSig false "cliRawTestOperands" (TyFun (TyCon "ExResult") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliRawTestOperands" ((PCon "Pass" (PVar "expected") (PVar "actual"))) (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))))
(DFunDef false "cliRawTestOperands" ((PCon "Fail" (PVar "detail") (PVar "expected") (PVar "actual"))) (EBinOp "++" (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail")))))))
(DFunDef false "cliRawTestOperands" ((PCon "Errored" (PVar "detail"))) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "cliIssueField" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliIssueField" ((PCon "None")) (EListLit))
(DFunDef false "cliIssueField" ((PCon "Some" (PVar "issue"))) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "issue")))))
(DTypeSig false "cliPinField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliPinField" ((PCon "None")) (EListLit))
(DFunDef false "cliPinField" ((PCon "Some" (PVar "detail"))) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "cliCountPassedGradedProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "cliCountPassedGradedProps" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountPassedGradedProps" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "+" (EIf (EBinOp "&&" (EApp (EVar "propResultPassed") (EApp (EVar "gradedPropRaw") (EVar "row"))) (EApp (EVar "gradedPropPassed") (EVar "row"))) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "cliCountPassedGradedProps") (EVar "rest"))))
(DTypeSig false "cliCountFailedGradedProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "cliCountFailedGradedProps" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountFailedGradedProps" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "+" (EIf (EApp (EVar "gradedPropPassed") (EVar "row")) (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "cliCountFailedGradedProps") (EVar "rest"))))
(DTypeSig false "cliCountPassedGradedTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "cliCountPassedGradedTests" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountPassedGradedTests" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EBinOp "+" (EIf (EBinOp "&&" (EApp (EVar "rawTestPassed") (EVar "raw")) (EApp (EVar "gradedTestPassed") (EVar "row"))) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "cliCountPassedGradedTests") (EVar "rest"))))))
(DTypeSig false "rawTestPassed" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "rawTestPassed" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "rawTestPassed" (PWild) (EVar "False"))
(DTypeSig false "cliCountFailedGradedTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "cliCountFailedGradedTests" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountFailedGradedTests" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "+" (EIf (EApp (EVar "gradedTestPassed") (EVar "row")) (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "cliCountFailedGradedTests") (EVar "rest"))))
(DTypeSig true "cliGradedTestReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Json")))))
(DFunDef false "cliGradedTestReportJson" ((PVar "path") (PVar "engines") (PVar "outcome")) (EBlock (DoLet false false (PRec "GradedReport" ((rf "doctests" None) (rf "props" None) (rf "tests" None) (rf "typecheckSkipped" None)) false) (EApp (EVar "gradedRows") (EVar "outcome"))) (DoLet false false (PVar "runEngines") (EIf (EApp (EVar "isOk") (EVar "outcome")) (EApp (EVar "cliDoctestRunEngineNames") (EVar "doctests")) (EVar "engines"))) (DoLet false false (PVar "known") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests")))) (DoLet false false (PVar "merged") (EApp (EVar "cliMergedDoctestRun") (EVar "doctests"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "runEngines"))))) (EApp (EVar "cliTypeErrorField") (EVar "outcome"))) (EApp (EVar "cliTypecheckSkippedField") (EVar "typecheckSkipped"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "cliDoctestsJson") (EVar "doctests"))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "cliGradedPropJson")) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "cliGradedTestJson")) (EVar "tests")))) (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "merged")) (EApp (EVar "cliCountPassedGradedProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EVar "merged")) (EApp (EVar "runErrors") (EVar "merged"))) (EApp (EVar "cliCountFailedGradedProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EVar "known"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "cliGradedTestReportOk") (EVar "outcome")))))))))))))
(DTypeSig true "cliSeedOnFailure" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json")))))
(DFunDef false "cliSeedOnFailure" ((PVar "outcome") (PVar "report")) (EMatch (ETuple (EVar "outcome") (EVar "report") (EUnOp "!" (EVar "testSeedRef"))) (arm (PTuple (PCon "Ok" PWild) (PCon "JObject" (PVar "pairs")) (PCon "Some" (PVar "n"))) ((GBool (EApp (EVar "not") (EApp (EVar "cliGradedTestReportOk") (EVar "outcome"))))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EVar "toList") (EVar "pairs")) (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))))) (arm PWild () (EVar "report"))))
(DTypeSig true "checkTestMdkRoster" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "checkTestMdkRoster" ((PVar "root") (PVar "targets") (PVar "files")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EListLit (ELit (LString "ls-files")) (ELit (LString "--full-name")) (ELit (LString "--"))) (EVar "targets"))) (arm (PCon "Err" PWild) () (EVar "True")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "tracked") (EApp (EApp (EVar "filterList") (EApp (EVar "endsWith") (EVar "testFileSuffix"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "out"))))) (DoLet false false (PVar "relFiles") (EApp (EApp (EVar "map") (EApp (EVar "stripRootPrefix") (EVar "root"))) (EVar "files"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "t")) (EVar "relFiles"))))) (EVar "tracked"))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EVar "True")) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: git-tracked but not discovered: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "missing")))) (ELit (LString ""))))) (DoExpr (EVar "False")))))))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EVar "True"))))
(DTypeSig false "stripRootPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "stripRootPrefix" ((PVar "root") (PVar "p")) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "p")) (EVar "p")))))
(DTypeSig false "testChildArgs" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "testChildArgs" ((PVar "options") (PVar "report") (PVar "seedOpt") (PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "test")) (EVar "f") (ELit (LString "--engines")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "engineName")) (EFieldAccess (EVar "options") "engines"))) (ELit (LString "--cases")) (EApp (EVar "intToString") (EFieldAccess (EVar "options") "cases"))) (EMatch (EVar "report") (arm (PCon "EveryRow") () (EListLit)) (arm (PCon "OmitPlainPasses") () (EListLit (ELit (LString "--quiet")))))) (EMatch (EFieldAccess (EVar "options") "filter") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--filter")) (EVar "s"))) (arm (PCon "None") () (EListLit)))) (EMatch (EVar "seedOpt") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--seed")) (EApp (EVar "intToString") (EVar "s")))) (arm (PCon "None") () (EListLit)))) (EApp (EVar "policyFlagArgs") (ELit LUnit))))
(DTypeSig true "testFilesGo" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "WalkOutcome"))))))))
(DFunDef false "testFilesGo" ((PVar "options") (PVar "report") (PVar "stdlibDir") (PVar "seedOpt") (PVar "files")) (EBlock (DoLet false false (PVar "medaka") (EApp (EVar "executablePath") (ELit LUnit))) (DoLet false false (PVar "childArgvs") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "testChildArgs") (EVar "options")) (EVar "report")) (EVar "seedOpt"))) (EVar "files"))) (DoLet false false (PVar "jobs") (EApp (EVar "testJobs") (ELit LUnit))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-group"))) (ELit (LString "build"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openGroupWalk") (EVar "medaka")) (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "options") "filter")) (EVar "stdlibDir")) (EVar "jobs")) (EVar "files"))))) (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "childJobsPrefix") (EApp (EApp (EVar "min") (EVar "jobs")) (EApp (EVar "length") (EVar "files")))) (EVar "jobs")) (EApp (EApp (EVar "childGcMarkersPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_MARKERS"))) (ELit (LString "")))) (EVar "jobs"))) (EApp (EVar "groupWalkEnv") (EVar "groups")))) (DoLet false false (PVar "argvs") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "f") (PVar "argv")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "seedAssignments") (ELit LUnit)) (EVar "prefix")) (EApp (EVar "childAckPrefix") (EVar "f"))) (EListLit (EVar "medaka"))) (EVar "argv")))) (EVar "files")) (EVar "childArgvs"))) (DoLet false false (PVar "walk") (EIf (EBinOp "<=" (EVar "jobs") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (ELit (LString "env"))) (EVar "files")) (EVar "argvs")) (EVar "nothingWalked")) (EApp (EApp (EApp (EVar "testFilesReport") (EVar "files")) (EApp (EApp (EApp (EVar "runCommandBatch") (ELit (LString "env"))) (EVar "jobs")) (EVar "argvs"))) (EVar "nothingWalked")))) (DoExpr (EApp (EVar "closeGroupWalk") (EVar "groups"))) (DoExpr (ERecordUpdate (EVar "walk") ((fa "walkFailed" (EBinOp "||" (EFieldAccess (EVar "walk") "walkFailed") (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "not") (EFieldAccess (EVar "walk") "walkNotMissed"))))))))))
(DTypeSig false "childJobsPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childJobsPrefix" ((PVar "outer") (PVar "budget")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_TEST_JOBS=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EBinOp "/" (EVar "budget") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "outer"))))))) (ELit (LString "")))))
(DTypeSig false "childGcMarkersPrefix" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childGcMarkersPrefix" ((PVar "caller") (PVar "budget")) (EIf (EBinOp "||" (EBinOp "/=" (EVar "caller") (ELit (LString ""))) (EBinOp "<=" (EVar "budget") (ELit (LInt 1)))) (EListLit) (EListLit (ELit (LString "GC_MARKERS=1")))))
(DTypeSig false "walkAckEnv" (TyCon "String"))
(DFunDef false "walkAckEnv" () (ELit (LString "MEDAKA_TEST_WALK_ACK")))
(DTypeSig true "walkAckLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "walkAckLine" ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ran to the end"))))
(DTypeSig true "childAckPrefix" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "childAckPrefix" ((PVar "file")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "walkAckEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))))
(DTypeSig false "dropAckLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropAckLine" ((PVar "file") (PVar "out")) (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EApp (EVar "walkAckLine") (EVar "file")) (ELit (LString "\n")))) (ELit (LString ""))) (EVar "out")))
(DData Public "WalkOutcome" () ((variant "WalkOutcome" (ConNamed (field "walkFailed" (TyCon "Bool")) (field "walkSeed" (TyCon "Bool")) (field "walkNotMissed" (TyCon "Bool"))))) ())
(DTypeSig false "nothingWalked" (TyCon "WalkOutcome"))
(DFunDef false "nothingWalked" () (ERecordCreate "WalkOutcome" ((fa "walkFailed" (EVar "False")) (fa "walkSeed" (EVar "False")) (fa "walkNotMissed" (EVar "False")))))
(DTypeSig false "walkJoin" (TyFun (TyCon "WalkOutcome") (TyFun (TyCon "WalkOutcome") (TyCon "WalkOutcome"))))
(DFunDef false "walkJoin" ((PCon "WalkOutcome" (PVar "f") (PVar "s") (PVar "n")) (PCon "WalkOutcome" (PVar "f2") (PVar "s2") (PVar "n2"))) (EApp (EApp (EApp (EVar "WalkOutcome") (EBinOp "||" (EVar "f") (EVar "f2"))) (EBinOp "||" (EVar "s") (EVar "s2"))) (EBinOp "||" (EVar "n") (EVar "n2"))))
(DTypeSig false "testFilesSerial" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome")))))))
(DFunDef false "testFilesSerial" ((PVar "medaka") (PCons (PVar "f") (PVar "rest")) (PCons (PVar "argv") (PVar "argvs")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EApp (EApp (EApp (EVar "testFilesReport") (EListLit (EVar "f"))) (EListLit (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EVar "argv")))) (EVar "nothingWalked"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (EVar "medaka")) (EVar "rest")) (EVar "argvs")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
(DFunDef false "testFilesSerial" (PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "testFilesReport" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome"))))))
(DFunDef false "testFilesReport" ((PCons (PVar "f") (PVar "rest")) (PCons (PVar "r") (PVar "results")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EMatch (EVar "r") (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ": failed to start test runner: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "True")) (EVar "False")) (EVar "True"))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "seenLine")) (EApp (EVar "dropSeedLine") (EApp (EApp (EVar "dropAckLine") (EVar "f")) (EVar "out")))) (DoExpr (EApp (EVar "putStr") (EVar "shown"))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "childDied") (EVar "f")) (EVar "code")) (EVar "out")))) (EBlock (DoExpr (EIf (EApp (EVar "perfEnabled") (ELit LUnit)) (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EApp (EVar "perfRowsOf") (EVar "err"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "False")) (EVar "seenLine")) (EVar "True")))) (EBlock (DoLet false false (PTuple (PVar "shownErr") (PVar "seenNote")) (EApp (EVar "dropSeedLine") (EVar "err"))) (DoExpr (EApp (EVar "ePutStr") (EVar "shownErr"))) (DoLet false false (PVar "missed") (EApp (EApp (EApp (EApp (EVar "childMatchedNothing") (EVar "f")) (EVar "code")) (EVar "out")) (EVar "err"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "missed")) (EApp (EApp (EApp (EVar "childDied") (EVar "f")) (EVar "code")) (EVar "out"))) (EApp (EVar "not") (EApp (EApp (EVar "childGateFailed") (EVar "f")) (EVar "err")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ": test runner died (child exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EApp (EVar "not") (EVar "missed"))) (EBinOp "||" (EVar "seenLine") (EVar "seenNote"))) (EApp (EVar "not") (EVar "missed"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "testFilesReport") (EVar "rest")) (EVar "results")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
(DFunDef false "testFilesReport" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "perfRowsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "perfRowsOf" ((PVar "err")) (EApp (EApp (EVar "filter") (EApp (EVar "startsWith") (ELit (LString "[perf]")))) (EApp (EVar "splitNl") (EVar "err"))))
(DTypeSig false "childMatchedNothing" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "childMatchedNothing" ((PVar "file") (PVar "code") (PVar "out") (PVar "err")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "code") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "reportClosingLine") (EVar "file"))) (EApp (EVar "splitNl") (EVar "out"))))) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "filterMatchedNothingText") (EVar "file"))))) (EApp (EVar "splitNl") (EVar "err")))))
(DTypeSig false "childGateFailed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "childGateFailed" ((PVar "file") (PVar "err")) (EApp (EApp (EVar "anyList") (ELam ((PVar "l")) (EBinOp "||" (EBinOp "==" (EVar "l") (EApp (EVar "typecheckGateHead") (EVar "file"))) (EBinOp "==" (EVar "l") (EApp (EVar "nameGateHead") (EVar "file")))))) (EApp (EVar "splitNl") (EVar "err"))))
(DTypeSig false "childDied" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "childDied" ((PVar "file") (PVar "code") (PVar "out")) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "walkAckLine") (EVar "file"))))) (EApp (EVar "splitNl") (EVar "out")))) (EIf (EVar "otherwise") (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "reportClosingLine") (EVar "file"))) (EApp (EVar "splitNl") (EVar "out"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "reportClosingLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "reportClosingLine" ((PVar "file") (PVar "line")) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "kind")) (EApp (EApp (EVar "summaryLineFor") (EApp (EApp (EVar "summaryLead") (EVar "file")) (EVar "kind"))) (EVar "line")))) (EListLit (EVar "plainKind") (EVar "totalKind") (EVar "propertyKind"))) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "propRowLead")) (EVar "line")) (EApp (EApp (EVar "substringMatch") (EVar "propRowArrow")) (EVar "line")))))
(DTypeSig false "summaryLineFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "summaryLineFor" ((PVar "lead") (PVar "line")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "lead")) (EVar "line"))) (EVar "False") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "lead"))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line"))) (DoExpr (EMatch (EApp (EVar "words") (EVar "rest")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "count") PWild) () (EMatch (EApp (EApp (EVar "map") (EVar "Int.parse")) (EApp (EApp (EVar "split") (EVar "countsSep")) (EVar "count"))) (arm (PList (PCon "Some" (PVar "passed")) (PCon "Some" (PVar "total"))) () (EApp (EApp (EVar "startsWith") (EApp (EApp (EVar "summaryCounts") (EVar "passed")) (EVar "total"))) (EVar "rest"))) (arm PWild () (EVar "False"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false) (mem "Loc" true))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "parsedTarget" false) (mem "parseTargetResult" false) (mem "targetRaw" false) (mem "targetDesugared" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResError" false) (mem "ResolvedProgram" false) (mem "TrustClasses" false) (mem "internalGuardFor" false) (mem "openWalk" false) (mem "ownClasses" false) (mem "resErrorLoc" false) (mem "resolveFile" false) (mem "ResolveWalk" false) (mem "resolveGraph" false) (mem "resolveLastAgain" false) (mem "resolveProgramG2" false) (mem "resolvedCore" false) (mem "resolvedErrorsByFile" false) (mem "resolvedErrorsByModule" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedCachedSourcesNotesE" false) (mem "stdlibOwnership" false) (mem "dropPathTriple" false) (mem "modIdToPath" false) (mem "LoadError" true) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false) (mem "canonicalPathId" false) (mem "readDeps" false) (mem "findProjectRoot" false) (mem "findProjectRootOrSelf" false) (mem "readSource" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "EntryTrust" true) (mem "entryTrust" false) (mem "heldEntryTrust" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "readPreludeSources" false) (mem "defaultMedakaRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "loadPreludeElab" false) (mem "treesLoaded" false) (mem "seedStdlibTreeFiles" false) (mem "shippedModuleParser" false) (mem "withHeldPrelude" false) (mem "FileVerdict" false) (mem "SideFile" true) (mem "PreludeInputs" true) (mem "staleLine" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true) (mem "driveInputsFor" false) (mem "elaborateModules" false) (mem "elaborateModulesChainReport" false) (mem "elaborateModulesWithReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" false) (mem "ElabResult" true) (mem "StepKeys" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "valueMainCandidate" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisionsPair" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false) (mem "factsOfElab" false) (mem "withSibling" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" false) (mem "programIsCore" false) (mem "injectIntoLast" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "EvalEnv" false) (mem "evalOneRootEnvFacts" false) (mem "evalModulesRootEvalEnvFacts" false) (mem "evalModulesRootEnvFacts" false) (mem "currentEvalFile" false) (mem "modulePathMap" false) (mem "readOutput" false) (mem "resetOutput" false) (mem "testCapableExterns" false) (mem "seedRunRng" false) (mem "runJsonMode" false) (mem "lookupBinding" false) (mem "force" false) (mem "applyValue" false) (mem "ppValue" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "withPrinted" false) (mem "withoutPrinted" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "DoctestBatch" true) (mem "doctestBatch" false) (mem "buildSynthDecls" false) (mem "withLineErrors" false) (mem "buildDetailsFrom" false) (mem "doctestFailSuffix" false) (mem "hasUseDecls" false) (mem "printDoctestDetails" false) (mem "runDetails" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "exampleExpected" false) (mem "exampleInput" false) (mem "exampleLabel" false) (mem "exampleLine" false) (mem "synthBinderName" false) (mem "exResultJsonFields" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "runNativeTests" false) (mem "testsHeldByGroup" false))))
(DUse false (UseGroup ("tools" "test_groups") ((mem "closeGroupWalk" false) (mem "groupWalkEnv" false) (mem "openGroupWalk" false))))
(DUse false (UseGroup ("tools" "native_props") ((mem "propLines" false) (mem "runNativePlannedPropRequests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "NativePropLeaf" false) (mem "runMergedNativeArms" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "probeBackendOf" false) (mem "probeBackendReady" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanModule" true) (mem "CustomPlan" true) (mem "GenPlan" false) (mem "PlanEnv" false) (mem "PlanError" true) (mem "PlanErrorReason" true) (mem "customPlansReachable" false) (mem "planErrorText" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false) (mem "preparePlannedPropRequests" false) (mem "streamPreparedPropRequests" false) (mem "PreparedPropRequest" true) (mem "PropHelper" true) (mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" true) (mem "filterProps" false) (mem "filterPropsByName" false) (mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false) (mem "propSeedValue" false))))
(DUse false (UseGroup ("tools" "prop_helpers") ((mem "PropHelpers" true) (mem "propHelpersForPlans" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRequest" true) (mem "EvalWorkerRows" true) (mem "emitEvalPropPrepared" false) (mem "emitEvalPropRow" false) (mem "emitEvalTestRow" false) (mem "emitEvalPropRows" false) (mem "emitEvalPropEnd" false) (mem "decodeEvalPropRows" false) (mem "decodeEvalPropPrefix" false) (mem "propFailureKindJson" false) (mem "startEvalPropWorker" false) (mem "takeEvalPropBootstrap" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "abortLine" false) (mem "testSeedRef" false) (mem "testPolicyRef" false) (mem "policyFlagArgs" false) (mem "seedAssignments" false) (mem "runUnderSeed" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "readPolicy" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" true) (mem "PinKind" true) (mem "TestExpectedFailure" true) (mem "TestPin" false) (mem "buildPinIndex" false) (mem "targetPin" false) (mem "validatePinNames" false))))
(DUse false (UseGroup ("tools" "test_pins_io") ((mem "loadPinContext" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradeProps" false) (mem "gradeTests" false) (mem "gradedPropPassed" false) (mem "gradedTestPassed" false) (mem "gradedPropRaw" false) (mem "gradedTestRaw" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "gradedTestStatus" false) (mem "gradedTestRawStatus" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "collectTests" false) (mem "runOneTestEnv" false) (mem "hasTests" false) (mem "uncapableExternsEnv" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "frontEnd" false) (mem "resDiagText" false) (mem "FrontInput" true) (mem "FrontDriveIn" true) (mem "FrontOutput" true) (mem "FrontPolicy" true) (mem "FrontProgram" true) (mem "FrontNaming" true) (mem "ChainSteps" true) (mem "siblingPairsOf" false) (mem "chainKeyOf" false) (mem "graphIdOf" false) (mem "savedTreeKeys" false) (mem "GraphId" true) (mem "desugaredModPairs" false) (mem "mkDiag" false) (mem "Severity" true) (mem "DiagId" true) (mem "loadErrorDiag" false) (mem "ppDiagOrBare" false) (mem "ppDiagCliSrc" false) (mem "ppDiagCliLines" false) (mem "srcLinesArr" false) (mem "parseErrDiag" false) (mem "Diag" true) (mem "diagIsError" false) (mem "diagIdKind" false) (mem "diagOfResError" false) (mem "hintResErrors" false) (mem "hintResErrorPairs" false) (mem "stdlibExportsReader" false) (mem "guardedFrontWalk" false) (mem "cjAllToJsonWith" false) (mem "abortEnvelopeFields" false))))
(DUse true (UseGroup ("support" "util") ((mem "rootsOrDefault" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "listLen" false) (mem "testFileSuffix" false) (mem "joinNl" false) (mem "isNonEmptyL" false) (mem "filterList" false) (mem "endsWith" false) (mem "splitOnChar" false) (mem "contains" false) (mem "joinWith" false) (mem "splitNl" false) (mem "startsWith" false) (mem "reverseL" false) (mem "anyList" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false) (mem "stageExit" false) (mem "failWith" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "internal" false) (mem "flag" false) (mem "flagValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false))))
(DUse false (UseGroup ("string") ((mem "replaceAll" false) (mem "trimAscii" false) (mem "split" false) (mem "words" false) (mem "indexOf" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "drop" false) (mem "unique" false) (mem "indexed" false) (mem "zipWith" false) (mem "somes" false))))
(DUse false (UseGroup ("test_process") ((mem "testJobs" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "tcDiagGoalKey" false))))
(DTypeSig false "substringMatch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "substringMatch" ((PVar "needle") (PVar "haystack")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "haystack"))))
(DTypeSig true "runTest" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "runTest" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "coreP") (PVar "target") (PVar "roots")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "besideRuntime") (EVar "runtimeP")) (EVar "coreP"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `core.mdk` must be the one beside `runtime.mdk`, got `")) (EApp (EVar "$core.display") (EVar "coreP"))) (ELit (LString "`"))))) (DoExpr (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "renderTestReportError") (EVar "failure")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runTestUnderProfile") (EVar "options")) (EVar "report")) (EVar "runtimeP")) (EVar "target")) (EVar "roots")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prepareTarget" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Unit")))))))
(DFunDef false "prepareTarget" ((PVar "engines") (PVar "stdlibDir") (PVar "target")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le")))) (arm (PCon "None") () (EMatch (EApp (EVar "enginesReady") (EVar "engines")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EVar "engineNotReady") (EVar "target")) (EVar "m"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "target")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))
(DTypeSig false "enginesReady" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "enginesReady" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "enginesReady" ((PCons (PVar "engine") (PVar "rest"))) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendReady") (EVar "backend"))) (ELam (PWild) (EApp (EVar "enginesReady") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "enginesReady") (EVar "rest")))))
(DTypeSig false "engineNotReady" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "engineNotReady" ((PVar "target") (PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: medaka test ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))
(DTypeSig false "besideRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "besideRuntime" ((PVar "runtimeP") (PVar "coreP")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "coreP")) (ELit (LString "core.mdk"))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "coreP"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "runtimeP"))))))
(DTypeSig false "runTestUnderProfile" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "runTestUnderProfile" ((PVar "options") (PVar "report") (PVar "runtimeP") (PVar "path") (PVar "roots")) (EMatch (EApp (EVar "readPreludeSources") (EApp (EVar "dirOf") (EVar "runtimeP"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EVar "readSource") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "source")) (EVar "path")) (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "e"))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "target") (ERecordCreate "TestTarget" ((fa "path" (EVar "path")) (fa "source" (EVar "source")) (fa "decls" (EApp (EVar "targetDesugared") (EVar "source"))) (fa "roots" (EVar "roots"))))) (DoLet false false (PVar "rule") (EApp (EApp (EVar "gateRuleFor") (EFieldAccess (EVar "options") "engines")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "exemptNotice") (EVar "rule")) (EVar "target"))) (DoExpr (EMatch (EApp (EVar "loadTargetPins") (EVar "target")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "pins")) () (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "True")) (EVar "inputs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveAll") (EVar "options")) (EVar "report")) (EApp (EVar "testPrelude") (EVar "inputs"))) (EVar "target")) (EVar "rule")) (EVar "pins")))))))))))))))
(DTypeSig false "holdTestPrelude" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "holdTestPrelude" ((PVar "report") (PVar "inputs")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "inputs"))) (DoLet false false (PVar "first") (EApp (EVar "not") (EApp (EVar "treesLoaded") (ELit LUnit)))) (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeElab") (EVar "inputs"))) (DoExpr (EIf (EBinOp "&&" (EVar "report") (EVar "first")) (EBlock (DoExpr (EApp (EVar "reportTestTrees") (EVar "verdict"))) (DoExpr (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "inputs")))))) (ELit LUnit)))))
(DTypeSig false "reportTestTrees" (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestTrees" ((PVar "verdict")) (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EVar "verdict"))))
(DTypeSig false "reportTestLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestLine" () (EApp (EApp (EVar "reportStaleLine") (EVar "failWith")) (EVar "None")))
(DTypeSig false "testDriveInputs" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DriveInputs"))))
(DFunDef false "testDriveInputs" ((PVar "sibling") (PVar "coreDecls")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "withHeldPrelude") (EVar "coreDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)))) (DoExpr (ERecordUpdate (EVar "held") ((fa "diSibling" (EVar "sibling")))))))
(DTypeSig false "loadTargetPins" (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "TargetPins")))))
(DFunDef false "loadTargetPins" ((PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadPinContext") (EFieldAccess (EVar "target") "path"))) (ELam ((PVar "context")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "validatePinNames") (EFieldAccess (EVar "context") "contextPins")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "propNamesOf") (EFieldAccess (EVar "target") "decls"))) (EApp (EVar "testNamesOf") (EFieldAccess (EVar "target") "decls")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "buildPinIndex") (EFieldAccess (EVar "context") "contextPins"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (ERecordCreate "TargetPins" ((fa "file" (EFieldAccess (EVar "context") "contextFile")) (fa "index" (EMethodRef "index"))))))))))))
(DTypeSig false "typecheckExempt" (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "typecheckExempt" ((PVar "target")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source"))) (EVar "False") (EIf (EApp (EVar "isNewVehiclePath") (EFieldAccess (EVar "target") "path")) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (EApp (EVar "hasTests") (EFieldAccess (EVar "target") "decls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "GateRule" () ((variant "JudgeTypes" (ConPos)) (variant "JudgeTypesForBuild" (ConPos)) (variant "JudgeNames" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GateRule")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "JudgeTypes") (PCon "JudgeTypes")) () (EVar "True")) (arm (PTuple (PCon "JudgeTypesForBuild") (PCon "JudgeTypesForBuild")) () (EVar "True")) (arm (PTuple (PCon "JudgeNames") (PCon "JudgeNames")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "gateRuleFor" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "GateRule")))))
(DFunDef false "gateRuleFor" ((PVar "engines") (PVar "target")) (EIf (EApp (EVar "not") (EApp (EVar "typecheckExempt") (EVar "target"))) (EVar "JudgeTypes") (EIf (EApp (EVar "typecheckFirst") (EVar "engines")) (EVar "JudgeTypesForBuild") (EIf (EVar "otherwise") (EVar "JudgeNames") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isNewVehiclePath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isNewVehiclePath" ((PVar "target")) (EIf (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "hasVehicleSegment") (EVar "canon")) (EApp (EVar "underProjectTestDir") (EVar "canon"))) (EApp (EVar "underMedakaRepoTestDir") (EVar "canon"))))) (EVar "False")))
(DTypeSig false "hasVehicleSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasVehicleSegment" ((PVar "path")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterList") (ELam ((PVar "seg")) (EBinOp "||" (EBinOp "==" (EVar "seg") (ELit (LString "compiler"))) (EBinOp "==" (EVar "seg") (ELit (LString "stdlib")))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "path")))))
(DTypeSig false "underProjectTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underProjectTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "d"))) (EVar "False")))))
(DTypeSig false "underMedakaRepoTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underMedakaRepoTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "d"))) (ELit (LString "compiler/medaka.toml"))))))))
(DTypeSig false "exemptNotice" (TyFun (TyCon "GateRule") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "exemptNotice" ((PCon "JudgeNames") (PVar "target")) (EApp (EVar "ePutStrLn") (EApp (EVar "typecheckSkipNotice") (EVar "target"))))
(DFunDef false "exemptNotice" (PWild PWild) (ELit LUnit))
(DTypeSig false "typecheckFirst" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "typecheckFirst" ((PVar "engines")) (EApp (EVar "isSome") (EApp (EVar "compiledBuildName") (EVar "engines"))))
(DData Public "TestReportError" () ((variant "TestSetupError" (ConPos (TyCon "String"))) (variant "TestDiagnosticError" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) ())
(DTypeSig false "renderTestReportError" (TyFun (TyCon "TestReportError") (TyCon "String")))
(DFunDef false "renderTestReportError" ((PCon "TestSetupError" (PVar "text"))) (EVar "text"))
(DFunDef false "renderTestReportError" ((PCon "TestDiagnosticError" (PVar "triples"))) (EApp (EVar "joinNl") (EApp (EApp (EDictApp "flatMap") (EVar "renderFileErrors")) (EVar "triples"))))
(DTypeSig false "targetTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "targetTrust" ((PVar "target") (PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "heldEntryTrust") (EVar "target")) (EVar "stdlibDir"))) (arm (PCon "None") () (EApp (EApp (EVar "entryTrust") (EVar "target")) (EVar "stdlibDir")))))
(DTypeSig false "graphTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "graphTrust" ((PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "mods")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods")))))
(DTypeSig false "singleFileGate" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ProgramTrees"))))))))
(DFunDef false "singleFileGate" ((PVar "prelude") (PVar "target") (PCon "JudgeNames")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "guard") (EApp (EApp (EVar "internalGuardFor") (EFieldAccess (EVar "trust") "etTrusted")) (EFieldAccess (EVar "trust") "etClass"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "resolveProgramG2") (EDictApp "guard")) (EFieldAccess (EVar "prelude") "runtimeDecls")) (EFieldAccess (EVar "prelude") "coreDecls")) (EApp (EVar "targetDesugared") (EFieldAccess (EVar "target") "source"))) (arm (PList) () (EApp (EVar "Ok") (EVar "None"))) (arm (PVar "errs") () (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EFieldAccess (EVar "target") "path") (EFieldAccess (EVar "target") "source") (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EVar "errs"))))))))))))
(DFunDef false "singleFileGate" ((PVar "prelude") (PVar "target") PWild) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "rootId") (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "singlePairDrive") (EVar "prelude")) (ERecordUpdate (EVar "target") ((fa "decls" (EApp (EApp (EVar "frontUserDecls") (EVar "d")) (EFieldAccess (EVar "target") "decls")))))) (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EFieldAccess (EVar "prelude") "coreDecls"))) (fa "fiAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "fiTrusted" (EListLit)) (fa "fiClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass"))) (fa "fiRuntimeSrc" (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnCoreSrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontNamedFile") (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EVar "rootId")) (fa "fnStampedUnder" (ELit (LString "")))))) (ETuple (ELit (LString "")) (ELit (LString "")) (EApp (EVar "targetRaw") (EFieldAccess (EVar "target") "source"))))))))))) (DoLet false false (PVar "diags") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))) (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EFieldAccess (EVar "target") "path") (EFieldAccess (EVar "target") "source") (EVar "diags"))))) (EApp (EVar "Ok") (EFieldAccess (EVar "front") "foDriven"))))))
(DTypeSig false "livePreludeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "livePreludeOf" ((PVar "coreDecls") (PVar "userDecls")) (EIf (EApp (EVar "programIsCore") (EVar "userDecls")) (EListLit) (EVar "coreDecls")))
(DTypeSig false "resolveSingle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram"))))))
(DFunDef false "resolveSingle" ((PVar "runtimeDecls") (PVar "livePrelude") (PVar "rootId") (PVar "decls")) (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "livePrelude"))) (EVar "rootId")) (EVar "decls")))
(DTypeSig false "singleRootScope" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "singleRootScope" ((PVar "coreDecls") (PVar "target")) (EBlock (DoLet false false (PVar "rootId") (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "path"))))) (DoExpr (ETuple (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EFieldAccess (EVar "target") "decls")) (EVar "rootId")))))
(DTypeSig false "frontUserDecls" (TyFun (TyCon "FrontDriveIn") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "frontUserDecls" ((PVar "d") (PVar "fallback")) (EMatch (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved")) (arm (PCons (PTuple PWild (PVar "decls")) PWild) () (EVar "decls")) (arm (PList) () (EVar "fallback"))))
(DTypeSig false "singlePairDrive" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ProgramTrees") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "singlePairDrive" ((PVar "prelude") (PVar "target") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EVar "singleRootScope") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "rawM") (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "decls")))) (DoLet false false (PVar "driven") (EIf (EApp (EVar "programIsCore") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EVar "rootId")) (EFieldAccess (EVar "target") "decls")) (EVar "resolved"))) (DoLet false false (PTuple (PTuple (PVar "core") (PVar "modules")) (PVar "facts") PWild (PVar "report") (PVar "outputs")) (EApp (EApp (EVar "elaborateModulesMangledReport") (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawM"))) (EVar "driven"))) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EVar "livePrelude")) (fa "modules" (EVar "rawM"))))) (DoExpr (ETuple (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")))) (EVar "report") (EVar "outputs")))))
(DTypeSig false "singleDoctestPhase" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "singleDoctestPhase" ((PVar "phase")) (EBlock (DoLet false false (PVar "paths") (EUnOp "!" (EVar "modulePathMap"))) (DoLet false false (PVar "result") (EApp (EVar "phase") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "paths"))) (DoExpr (EVar "result"))))
(DTypeSig false "gatedDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ElabResult")))))))))))
(DFunDef false "gatedDrive" ((PVar "request") (PVar "walk") (PVar "sources") (PVar "mods") (PVar "written") (PVar "drive")) (EBlock (DoLet false false (PRec "TestTarget" ((rf "path" None) (rf "roots" None)) true) (EFieldAccess (EVar "request") "target")) (DoLet false false (PVar "inputs") (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs")) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EFieldAccess (EVar "inputs") "pnStdlibDir"))) (ELam ((PVar "d")) (EApp (EVar "drive") (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)) ((fa "diSibling" (EFieldAccess (EVar "walk") "rwSibling"))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EFieldAccess (EVar "walk") "rwTrusted")) (fa "fiClasses" (EFieldAccess (EVar "walk") "rwClasses")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "inputs") "pnCoreSrc")) (fa "fiPolicy" (EApp (EApp (EApp (EVar "DriveUnblockedOf") (EApp (EApp (EVar "chainKeyOf") (EVar "path")) (EVar "roots"))) (EVar "NoSteps")) (EVar "written"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (EApp (EApp (EVar "unlessRefused") (EFieldAccess (EVar "front") "foDriven")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EFieldAccess (EVar "front") "foDiags"))))))
(DTypeSig false "loadFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "TestReportError"))))))
(DFunDef false "loadFailure" ((PVar "stdlibDir") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readSource") (EVar "target")))) (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "file") (EVar "src") (EListLit (EVar "d"))))))))
(DTypeSig false "diagnosticGate" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "Option") (TyCon "TestReportError")))))
(DFunDef false "diagnosticGate" ((PVar "sources") (PVar "results")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))) (EVar "ds")))) (EVar "results"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples")))) (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EVar "triples"))) (EVar "None")))))
(DTypeSig false "renderFileErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path")))) (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig false "typecheckGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typecheckGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "typecheckGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig false "typecheckGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typecheckGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "type error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires it to `medaka check` first:"))))
(DTypeSig false "nameGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "nameGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig false "nameGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nameGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires its names to resolve, as `medaka check` reports:"))))
(DTypeSig false "gateRefusal" (TyFun (TyCon "GateRule") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TestReportError") (TyCon "String")))))
(DFunDef false "gateRefusal" ((PVar "rule") (PVar "target") (PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "renderTestReportError") (EVar "err"))) (DoLet false false (PVar "namesOnly") (EMatch (EVar "rule") (arm (PCon "JudgeTypes") () (EVar "False")) (arm (PCon "JudgeTypesForBuild") () (EApp (EVar "namesAlone") (EVar "err"))) (arm (PCon "JudgeNames") () (EVar "True")))) (DoExpr (EIf (EVar "namesOnly") (EApp (EApp (EVar "nameGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text")) (EApp (EApp (EVar "typecheckGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text"))))))
(DTypeSig false "namesAlone" (TyFun (TyCon "TestReportError") (TyCon "Bool")))
(DFunDef false "namesAlone" ((PCon "TestSetupError" PWild)) (EVar "False"))
(DFunDef false "namesAlone" ((PCon "TestDiagnosticError" (PVar "triples"))) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples"))) (arm (PList) () (EVar "False")) (arm (PVar "errors") () (EApp (EApp (EDictApp "all") (EVar "isNameDiag")) (EVar "errors")))))
(DTypeSig false "isNameDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameDiag" ((PCon "Diag" PWild (PVar "ident") PWild PWild PWild PWild)) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "ident")) (ELit (LString "resolve"))))
(DTypeSig false "exemptResolveGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError"))))))))
(DFunDef false "exemptResolveGate" ((PVar "stdlibDir") (PVar "sources") (PVar "mods") (PVar "written")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EVar "errs"))))) (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "written"))))))
(DTypeSig false "examplesResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "String") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram")))))))))
(DFunDef false "examplesResolved" ((PVar "walk") (PVar "written") (PVar "stdlibDir") (PVar "batch")) (EApp (EApp (EApp (EVar "examplesJudged") (EVar "stdlibDir")) (EVar "batch")) (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written"))))
(DTypeSig false "injectedResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "injectedResolved" (PWild (PVar "written") (PList)) (EVar "written"))
(DFunDef false "injectedResolved" ((PVar "walk") (PVar "written") (PVar "synthDecls")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedModules") (EVar "written"))) (arm (PCons (PTuple PWild (PVar "entryDecls")) PWild) () (EApp (EApp (EApp (EVar "resolveLastAgain") (EVar "walk")) (EVar "written")) (EBinOp "++" (EVar "entryDecls") (EVar "synthDecls")))) (arm (PList) () (EVar "written"))))
(DTypeSig false "singleExamplesResolved" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))
(DFunDef false "singleExamplesResolved" ((PVar "prelude") (PVar "target") (PVar "examples")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "batch") (EApp (EApp (EVar "doctestBatch") (EFieldAccess (EVar "target") "decls")) (EVar "examples"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "walk") (ERecordUpdate (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) ((fa "rwAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "rwClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass")))))) (DoExpr (EApp (EApp (EApp (EVar "examplesJudged") (EVar "stdlibDir")) (EVar "batch")) (ELam ((PVar "synthDecls")) (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EVar "synthDecls"))))))))
(DTypeSig false "examplesJudged" (TyFun (TyCon "String") (TyFun (TyCon "DoctestBatch") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "ResolvedProgram"))) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))
(DFunDef false "examplesJudged" ((PVar "stdlibDir") (PVar "batch") (PVar "resolve")) (EMatch (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")) (arm (PList) () (ETuple (EVar "batch") (EVar "None"))) (arm (PVar "synthDecls") () (EBlock (DoLet false false (PVar "resolved") (EApp (EVar "resolve") (EVar "synthDecls"))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EVar "entryResErrors") (EVar "resolved")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EVar "withLineErrors") (EApp (EApp (EVar "resErrorLines") (EFieldAccess (EVar "batch") "examples")) (EVar "errors"))) (EFieldAccess (EVar "batch") "examples")) (EFieldAccess (EVar "batch") "bindings"))) (DoLet false false (PVar "whole") (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "isOk")) (EVar "judged")) (EApp (EApp (EMethodRef "map") (EVar "isOk")) (EFieldAccess (EVar "batch") "bindings")))) (DoExpr (ETuple (ERecordUpdate (EVar "batch") ((fa "bindings" (EVar "judged")))) (EIf (EVar "whole") (EApp (EVar "Some") (EVar "resolved")) (EVar "None"))))))))
(DTypeSig false "entryResErrors" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "entryResErrors" ((PVar "resolved")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedErrorsByModule") (EVar "resolved"))) (arm (PCons (PTuple PWild (PVar "errs")) PWild) () (EVar "errs")) (arm (PList) () (EListLit))))
(DTypeSig false "resErrorLines" (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "resErrorLines" ((PVar "examples") (PVar "errs")) (EBlock (DoLet false false (PVar "located") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EListLit (ETuple (EVar "line") (EApp (EVar "resErrorText") (EVar "e"))))) (arm (PCon "None") () (EListLit))))) (EVar "errs"))) (DoLet false false (PVar "unlocated") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "ex")) (ETuple (EApp (EVar "exampleLine") (EVar "ex")) (EApp (EVar "resErrorText") (EVar "e"))))) (EVar "examples")))))) (EVar "errs"))) (DoExpr (EApp (EVar "firstMessagePerLine") (EBinOp "++" (EVar "located") (EVar "unlocated"))))))
(DTypeSig false "resErrorText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorText" ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error: ")) (EApp (EVar "$core.display") (EApp (EVar "resDiagText") (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "typecheckSkipNotice" (TyFun (TyCon "TestTarget") (TyCon "String")))
(DFunDef false "typecheckSkipNotice" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: typechecking was skipped for ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "target") "path"))) (ELit (LString ": it declares "))) (EApp (EVar "$core.display") (EApp (EVar "skipReasonDecls") (EFieldAccess (EVar "target") "decls")))) (ELit (LString " and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "target") "path"))) (ELit (LString "`"))))
(DTypeSig false "compiledBuildName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyApp (TyCon "Option") (TyCon "Engine"))))
(DFunDef false "compiledBuildName" ((PVar "engines")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "NativeProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngNative")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "WasmProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngWasm")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "VmProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngVm")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "skipReasonDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "skipReasonDecls" ((PVar "userDecls")) (EIf (EBinOp "&&" (EApp (EVar "hasTests") (EVar "userDecls")) (EApp (EVar "hasProps") (EVar "userDecls"))) (ELit (LString "`test \"…\"` and `prop \"…\"` decls")) (EIf (EApp (EVar "hasTests") (EVar "userDecls")) (ELit (LString "`test \"…\"` decls")) (EIf (EVar "otherwise") (ELit (LString "`prop \"…\"` decls")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "filterMatchedNothing" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "filterMatchedNothing" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "filterMatchedNothing" ((PCon "Some" (PVar "sub")) (PVar "target")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterExamplesByName") (EApp (EVar "Some") (EMethodRef "sub"))) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterPropsByName") (EApp (EVar "Some") (EMethodRef "sub"))) (EApp (EVar "filterProps") (EFieldAccess (EVar "target") "decls"))))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterTestsByName") (EApp (EVar "Some") (EMethodRef "sub"))) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source")))))))
(DData Private "WrittenProgram" () ((variant "WrittenProgram" (ConNamed (field "runtime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DData Private "ProgramTrees" () ((variant "ProgramTrees" (ConNamed (field "written" (TyCon "WrittenProgram")) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "facts" (TyCon "ProgramFacts"))))) ())
(DData Private "HelperValidation" () ((variant "HelperValidation" (ConNamed (field "trees" (TyCon "ProgramTrees")) (field "helpers" (TyApp (TyCon "List") (TyCon "PropHelper"))) (field "rejected" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fault" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Private "DoctestTrees" () ((variant "DtPair" (ConPos (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (variant "DtSingle" (ConPos (TyCon "TestPrelude") (TyCon "TestTarget") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))) ())
(DTypeAlias false "Prepared" () (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))
(DData Private "TestPrelude" () ((variant "TestPrelude" (ConNamed (field "inputs" (TyCon "PreludeInputs")) (field "runtimeDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "coreDecls" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig false "testPrelude" (TyFun (TyCon "PreludeInputs") (TyCon "TestPrelude")))
(DFunDef false "testPrelude" ((PVar "inputs")) (EBlock (DoLet false false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (DoLet false false (PVar "coreDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (DoExpr (ERecordCreate "TestPrelude" ((fa "inputs" (EVar "inputs")) (fa "runtimeDecls" (EVar "runtimeDecls")) (fa "coreDecls" (EVar "coreDecls")))))))
(DData Private "TreeUse" () ((variant "TreesUnread" (ConPos)) (variant "TreesAsWritten" (ConPos)) (variant "TreesWithExamples" (ConPos))) ())
(DImpl true "Eq" ((TyCon "TreeUse")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TreesUnread") (PCon "TreesUnread")) () (EVar "True")) (arm (PTuple (PCon "TreesAsWritten") (PCon "TreesAsWritten")) () (EVar "True")) (arm (PTuple (PCon "TreesWithExamples") (PCon "TreesWithExamples")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "treeUseOf" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyCon "TreeUse")))))
(DFunDef false "treeUseOf" ((PVar "engines") (PVar "target") (PVar "examples")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "TreesUnread") (EIf (EBinOp "&&" (EApp (EVar "hasInterpEngine") (EVar "engines")) (EApp (EVar "isNonEmptyL") (EVar "examples"))) (EVar "TreesWithExamples") (EIf (EVar "otherwise") (EVar "TreesAsWritten") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "StdlibTrees" () ((variant "FromShippedFiles" (ConPos)) (variant "FromSource" (ConPos))) ())
(DData Private "MultiRequest" () ((variant "MultiRequest" (ConNamed (field "prelude" (TyCon "TestPrelude")) (field "target" (TyCon "TestTarget")) (field "rule" (TyCon "GateRule")) (field "treeUse" (TyCon "TreeUse")) (field "batch" (TyCon "DoctestBatch")) (field "stdlibTrees" (TyCon "StdlibTrees")) (field "held" (TyCon "Bool"))))) ())
(DTypeSig false "shippedTrees" (TyFun (TyCon "MultiRequest") (TyApp (TyCon "Option") (TyCon "PreludeInputs"))))
(DFunDef false "shippedTrees" ((PVar "request")) (EMatch (EFieldAccess (EVar "request") "stdlibTrees") (arm (PCon "FromShippedFiles") () (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs"))) (arm (PCon "FromSource") () (EVar "None"))))
(DTypeSig false "heldByGroup" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "heldByGroup" ((PVar "options") (PVar "target")) (EMatch (ETuple (EFieldAccess (EVar "options") "engines") (EFieldAccess (EVar "options") "filter")) (arm (PTuple (PList (PVar "engine")) (PCon "None")) () (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EBinOp "&&" (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EApp (EApp (EApp (EApp (EVar "testsHeldByGroup") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))) (arm (PCon "None") () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "prepareMulti" (TyFun (TyCon "MultiRequest") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyTuple (TyCon "Prepared") (TyCon "DoctestBatch"))))))
(DFunDef false "prepareMulti" ((PVar "request")) (EBlock (DoLet false false (PRec "TestTarget" ((rf "path" None) (rf "roots" None)) true) (EFieldAccess (EVar "request") "target")) (DoLet false false (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "stdlibDir")) (rf "pnRuntimeSrc" None) (rf "pnCoreSrc" None)) true) (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs")) (DoLet false false (PTuple (PVar "loaded") (PVar "sources")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-load"))) (EVar "path")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesNotesE") (EApp (EApp (EVar "shippedModuleParser") (ELam ((PVar "msg")) (EApp (EVar "reportTestLine") (EApp (EVar "Some") (EVar "msg"))))) (EApp (EVar "shippedTrees") (EVar "request")))) (EApp (EVar "Ref") (EVar "omEmpty"))) (ELam (PWild) (EVar "None"))) (EVar "path")) (EVar "roots"))))) (DoExpr (EMatch (EVar "loaded") (arm (PCon "Err" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "path")) (EVar "le")))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods")))) (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "graphTrust") (EVar "path")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "False")) (EVar "trusted")) (EVar "classes")) (EVar "sibling")) (EVar "pnRuntimeSrc")) (EVar "pnCoreSrc"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PTuple (PVar "batch") (PVar "injectedProgram")) (EApp (EApp (EApp (EApp (EVar "examplesResolved") (EVar "walk")) (EVar "written")) (EVar "stdlibDir")) (EFieldAccess (EVar "request") "batch"))) (DoLet false false (PVar "prepared") (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "request") "rule") (EVar "JudgeNames")) (EFieldAccess (EVar "request") "held")) (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesUnread"))) (EApp (EApp (EVar "unlessRefused") (EApp (EVar "preparedPair") (EVar "unreadTrees"))) (EApp (EApp (EApp (EApp (EVar "exemptResolveGate") (EVar "stdlibDir")) (EVar "sources")) (EVar "mods")) (EVar "written"))) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (EIf (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesWithExamples")) (ELit (LString "check")) (ELit (LString "elaborate")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateFor") (EVar "request")) (EVar "walk")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings"))) (EVar "injectedProgram")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "work")) (ETuple (EVar "work") (EVar "batch")))) (EVar "prepared")))))))))
(DTypeSig false "unlessRefused" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")))))
(DFunDef false "unlessRefused" (PWild (PCon "Some" (PVar "err"))) (EApp (EVar "Err") (EVar "err")))
(DFunDef false "unlessRefused" ((PVar "value") (PCon "None")) (EApp (EVar "Ok") (EVar "value")))
(DTypeSig false "elaborateFor" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Prepared")))))))))))
(DFunDef false "elaborateFor" ((PVar "request") (PVar "walk") (PVar "sources") (PVar "mods") (PVar "written") (PVar "synthDecls") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "prelude") (EFieldAccess (EVar "request") "prelude")) (DoLet false false (PVar "rawModules") (EApp (EVar "desugaredModPairs") (EVar "mods"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesWithExamples")) (EBlock (DoLet false false (PVar "drive") (EApp (EApp (EApp (EVar "recordingTestDrive") (EVar "request")) (EVar "walk")) (EVar "mods"))) (DoLet false false (PVar "verbatim") (EApp (EVar "drive") (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawModules")))) (DoLet false false (PVar "injected") (ELam (PWild) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "injected"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "forceInjected") (EVar "prelude")) (EVar "walk")) (EVar "drive")) (EVar "mods")) (EVar "synthDecls")) (EVar "written")) (EVar "injectedProgram")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "injected"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "request")) (EVar "walk")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "verbatim"))))) (EBlock (DoLet false false (PVar "drive") (EApp (EApp (EApp (EVar "oneShotElab") (EVar "request")) (EVar "walk")) (EVar "mods"))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "walk")) (EVar "rawModules"))) (DoExpr (EMatch (EFieldAccess (EVar "request") "rule") (arm (PCon "JudgeNames") () (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "exemptResolveGate") (EVar "stdlibDir")) (EVar "sources")) (EVar "mods")) (EVar "written")) (arm (PCon "Some" (PVar "err")) () (EApp (EVar "Err") (EVar "err"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "elaborated") PWild PWild) (EApp (EVar "drive") (EVar "written"))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "preparedPair") (EApp (EVar "Ok") (EApp (EVar "trees") (EVar "elaborated")))))))))))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PVar "elaborated")) (EApp (EVar "preparedPair") (EApp (EApp (EApp (EVar "option") (EVar "unelaboratedTrees")) (ELam ((PVar "e")) (EApp (EVar "Ok") (EApp (EVar "trees") (EVar "e"))))) (EVar "elaborated"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "request")) (EVar "walk")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "drive")))))))))))
(DTypeSig false "oneShotElab" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "oneShotElab" ((PVar "request") (PVar "walk") (PVar "mods") (PVar "resolved")) (EBlock (DoLet false false (PVar "coreDecls") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "decls") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PVar "valueMain") (EApp (EApp (EVar "valueMainCandidate") (EVar "coreDecls")) (EVar "decls"))) (DoLet false false (PVar "inputs") (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "walk") "rwSibling")) (EVar "coreDecls"))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "mods")) (EVar "resolved"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "savedTreeKeys") (EApp (EVar "omKeys") (EVar "seeded"))) (EVar "mods")) (EVar "resolved")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "inputs")) (EVar "valueMain")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved")))))))
(DTypeSig false "seedTestTrees" (TyFun (TyCon "MultiRequest") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "seedTestTrees" ((PVar "request") (PVar "mods") (PVar "resolved")) (EMatch (EApp (EVar "shippedTrees") (EVar "request")) (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "inputs")) () (EBlock (DoLet false false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EFieldAccess (EFieldAccess (EVar "request") "target") "path")) (EFieldAccess (EFieldAccess (EVar "request") "target") "roots")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "seedStdlibTreeFiles") (EVar "failWith")) (EVar "inputs")) (EVar "owned")) (EVar "mods")) (EApp (EVar "resolvedModules") (EVar "resolved"))))))))
(DTypeSig false "treesOfElab" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ElabResult") (TyCon "ProgramTrees"))))))
(DFunDef false "treesOfElab" ((PVar "prelude") (PVar "walk") (PVar "rawModules") (PVar "elaborated")) (EBlock (DoLet false false (PVar "sibling") (EFieldAccess (EVar "walk") "rwSibling")) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EFieldAccess (EVar "prelude") "coreDecls")) (fa "modules" (EVar "rawModules"))))) (DoLet false false (PTuple (PVar "core") (PVar "modules")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EVar "sibling")) (ETuple (EFieldAccess (EVar "elaborated") "erCore") (EFieldAccess (EVar "elaborated") "erModules")))) (DoLet false false (PVar "facts") (EApp (EApp (EVar "withSibling") (EVar "sibling")) (EApp (EVar "factsOfElab") (EVar "elaborated")))) (DoExpr (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")))))))
(DTypeSig false "unelaboratedTrees" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))
(DFunDef false "unelaboratedTrees" () (EApp (EVar "Err") (ELit (LString "medaka test: internal error: a graph resolve rejected has no elaborated trees"))))
(DTypeAlias false "TestTreeDrive" () (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DTypeSig false "recordingTestDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "TestTreeDrive")))))
(DFunDef false "recordingTestDrive" ((PVar "request") (PVar "walk") (PVar "mods")) (EBlock (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EFieldAccess (EVar "request") "target") "path")) (EFieldAccess (EFieldAccess (EVar "request") "target") "roots"))) (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PVar "keys") (EMatch (EFieldAccess (EVar "held") "value") (arm (PCon "Some" (PVar "before")) () (EVar "before")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "mods")) (EVar "resolved"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "RecordingWithTrees") (EFieldAccess (EApp (EVar "graphIdOf") (EVar "mods")) "giSteps")) (EVar "seeded"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "held")) (EApp (EVar "Some") (EVar "first")))) (DoExpr (EVar "first")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "walk") "rwSibling")) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EVar "valueMain")) (EVar "chainKey")) (EVar "keys")) (EVar "resolved"))))))))
(DTypeSig false "preparedPair" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyCon "Prepared")))
(DFunDef false "preparedPair" ((PVar "pair")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EVar "omEmpty"))) (DoExpr (EVar "pair")))))
(DTypeSig false "injectedExampleDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "injectedExampleDiags" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "exampleDiagLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "exampleDiagLines" ((PVar "perMod")) (EMatch (EApp (EVar "reverseL") (EVar "perMod")) (arm (PCons (PTuple PWild (PTuple (PVar "errs") PWild)) PWild) () (EApp (EVar "firstMessagePerLine") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "TcDiag" PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (PVar "msg") PWild PWild) () (EListLit (ETuple (EVar "line") (EVar "msg")))) (arm PWild () (EListLit))))) (EVar "errs")))) (arm (PList) () (EVar "omEmpty"))))
(DTypeSig false "firstMessagePerLine" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "firstMessagePerLine" ((PVar "lineMsgs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "line") (PVar "msg"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "line"))) (EVar "msg")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "lineMsgs")))
(DTypeSig false "forceInjected" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "TestTreeDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))))))))
(DFunDef false "forceInjected" ((PVar "prelude") (PVar "walk") (PVar "drive") (PVar "mods") (PVar "synthDecls") (PVar "written") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "injected") (EApp (EApp (EVar "injectIntoLast") (EVar "synthDecls")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PVar "resolved") (EMatch (EVar "injectedProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written")) (EVar "synthDecls"))))) (DoLet false false (PTuple (PVar "elab") PWild PWild) (EApp (EApp (EVar "drive") (EVar "False")) (EVar "resolved"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EApp (EVar "exampleDiagLines") (EFieldAccess (EVar "elab") "erPerModule")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "walk")) (EVar "injected")) (EVar "elab"))))))
(DTypeSig false "phaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyFun (TyCon "Prepared") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))))
(DFunDef false "phaseTrees" ((PVar "engines") (PVar "target") (PVar "prepared")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "unreadTrees") (EApp (EVar "prepared") (ELit LUnit))))
(DTypeSig false "treesUnread" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "treesUnread" ((PVar "engines") (PVar "userDecls")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EVar "engines"))) (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls")))))
(DTypeSig false "hasInterpEngine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "hasInterpEngine" ((PList)) (EVar "False"))
(DFunDef false "hasInterpEngine" ((PCons (PCon "EngInterp") PWild)) (EVar "True"))
(DFunDef false "hasInterpEngine" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasInterpEngine") (EVar "rest")))
(DTypeSig false "unreadTrees" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))
(DFunDef false "unreadTrees" () (EApp (EVar "Err") (ELit (LString "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"))))
(DTypeSig false "prepareSingle" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyTuple (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))))
(DFunDef false "prepareSingle" ((PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EVar "singleRootScope") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EVar "livePrelude")) (fa "modules" (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "decls"))))))) (DoExpr (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EVar "helperElaboration") (EVar "written")) (EListLit)))))))
(DTypeSig false "perfRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))))
(DFunDef false "perfRow" ((PVar "label") (PVar "ops") (PVar "work")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EApp (EVar "perfEnabled") (ELit LUnit))) (EVar "label")) (EBinOp "-" (EApp (EVar "now") (ELit LUnit)) (EVar "t0"))) (EVar "ops"))) (DoExpr (EVar "result"))))
(DTypeSig false "planProps" (TyFun (TyCon "TestTarget") (TyFun (TyCon "ProgramTrees") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyTuple (TyCon "PlanEnv") (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))))
(DFunDef false "planProps" ((PVar "target") (PVar "trees") (PVar "requests")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EFieldAccess (EFieldAccess (EVar "trees") "written") "modules")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "modules") (EApp (EVar "planModules") (EVar "trees"))) (DoLet false false (PVar "props") (EApp (EApp (EVar "elaboratedRootProps") (EFieldAccess (EVar "trees") "modules")) (EFieldAccess (EVar "target") "decls"))) (DoExpr (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "prop-plan"))) (EVar "root")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "preparePlannedPropRequests") (EVar "root")) (EVar "modules")) (EVar "requests")) (EVar "props")))))))
(DTypeSig false "driveAll" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "driveAll" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "rule") (PVar "pins")) (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveMulti") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "rule")) (EVar "pins")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "singleFileGate") (EVar "prelude")) (EVar "target")) (EVar "rule")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "gateRefusal") (EVar "rule")) (EVar "target")) (EVar "err")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "held")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveSingle") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "held")) (EVar "pins")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "driveMulti" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "driveMulti" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "rule") (PVar "pins")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "allExamples") (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source"))) (DoLet false false (PVar "batch") (EApp (EApp (EVar "doctestBatch") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EVar "allExamples")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "heldByGroup") (EVar "options")) (EVar "target"))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "rule" (EVar "rule")) (fa "treeUse" (EApp (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "allExamples"))) (fa "batch" (EVar "batch")) (fa "stdlibTrees" (EVar "FromShippedFiles")) (fa "held" (EVar "held")))))) (DoExpr (EMatch (EVar "gated") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "gateRefusal") (EVar "rule")) (EVar "target")) (EVar "err")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "judged"))) () (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EVar "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "options")) (EVar "report")) (EVar "target")) (EApp (EVar "DtPair") (EVar "trees"))) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeReport") (EVar "options")) (EVar "target")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))))
(DTypeSig false "driveSingle" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "driveSingle" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "held") (PVar "pins")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoExpr (EIf (EApp (EApp (EVar "filterMatchedNothing") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EFieldAccess (EVar "target") "path"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PTuple (PVar "batch") (PVar "examplesProgram")) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "prelude")) (EVar "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctests")) (EApp (EVar "singleDoctestPhase") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "options")) (EVar "report")) (EVar "target")) (EApp (EApp (EApp (EVar "DtSingle") (EVar "prelude")) (EVar "target")) (EVar "examplesProgram"))) (EVar "merged")) (EVar "batch"))))) (DoLet false false (PTuple (PVar "laterOk") (PVar "later")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLaterPhases") (EVar "options")) (EVar "report")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged")))) (ETuple (EVar "True") (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closeReport") (EVar "options")) (EVar "target")) (EBinOp "&&" (EVar "doctestsOk") (EVar "laterOk"))) (EBinOp "::" (EVar "doctests") (EVar "later")))))))))
(DTypeSig false "runLaterPhases" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Tally"))))))))))))
(DFunDef false "runLaterPhases" ((PVar "options") (PVar "report") (PVar "prelude") (PVar "target") (PVar "pins") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (ERecordCreate "EngineRows" ((fa "merged" (EVar "merged")) (fa "worker" (EVar "worker"))))) (DoLet false false (PTuple (PVar "propsOk") (PVar "props")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "options")) (EVar "report")) (EVar "target")) (EVar "pins")) (EVar "rows"))) (DoExpr (ETuple (EBinOp "&&" (EVar "propsOk") (EVar "testsOk")) (EListLit (EVar "props") (EVar "tests"))))))
(DTypeSig false "laterPhaseRows" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")))))))))))
(DFunDef false "laterPhaseRows" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins") (PVar "trees") (PVar "merged")) (EBlock (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees"))) (DoLet false false (PVar "rows") (ERecordCreate "EngineRows" ((fa "merged" (EVar "merged")) (fa "worker" (EVar "worker"))))) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows"))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "rows"))) (DoExpr (ETuple (EApp (EApp (EVar "gradeProps") (EVar "pins")) (EVar "props")) (EApp (EApp (EVar "gradeTests") (EVar "pins")) (EApp (EVar "testRowsForPins") (EVar "tests")))))))
(DTypeSig false "closeReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "closeReport" ((PVar "options") (PVar "target") (PVar "ok") (PVar "tallies")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "target") "path")) (EVar "tallies"))) (DoExpr (EApp (EVar "seedHintUnless") (EVar "ok")))))
(DTypeSig false "singlePhaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))))))))
(DFunDef false "singlePhaseTrees" ((PVar "engines") (PVar "prelude") (PVar "target") (PVar "held")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "unreadTrees") (EMatch (EVar "held") (arm (PCon "Some" (PVar "trees")) () (EApp (EVar "Ok") (EVar "trees"))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "fst") (EApp (EApp (EVar "prepareSingle") (EVar "prelude")) (EVar "target"))))))))
(DTypeSig false "mergingEngine" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "Engine")))))))
(DFunDef false "mergingEngine" ((PVar "options") (PVar "target") (PVar "pins") (PVar "batch")) (EMatch (EFieldAccess (EVar "options") "engines") (arm (PList (PVar "engine")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "probeBackendOf") (EVar "engine"))) (EApp (EVar "not") (EApp (EVar "programIsCore") (EFieldAccess (EVar "target") "decls")))) (EBinOp "/=" (EApp (EVar "baseOf") (EFieldAccess (EVar "target") "path")) (ELit (LString "core.mdk")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EVar "exampleExpected") (EVar "e"))))) (EFieldAccess (EVar "batch") "examples")))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EApp (EVar "nativeProbeCount") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "batch")) (ELit (LInt 2)))))) (EApp (EVar "Some") (EVar "engine"))) (arm PWild () (EVar "None"))))
(DTypeSig false "nativeProbeCount" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "DoctestBatch") (TyCon "Int")))))))
(DFunDef false "nativeProbeCount" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "batch")) (EBlock (DoLet false false (PVar "doctests") (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "tests") (EMatch (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (arm (PCon "Some" (PTuple PWild (PVar "pinned"))) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "pinned")))) (arm (PCon "None") () (ELit (LInt 0))))) (DoLet false false (PVar "props") (EIf (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "+" (EBinOp "+" (EVar "doctests") (EVar "tests")) (EVar "props")))))
(DTypeSig false "runsTests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "runsTests" ((PVar "options") (PVar "target")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "options") "phases") (EVar "PropsAndTests")) (EApp (EVar "hasTests") (EFieldAccess (EVar "target") "decls"))))
(DTypeSig false "runsLaterPhases" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyCon "Bool"))))
(DFunDef false "runsLaterPhases" ((PVar "options") (PVar "target")) (EBinOp "||" (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))))
(DTypeSig false "nativeTestArmsOf" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))))
(DFunDef false "nativeTestArmsOf" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine")) (EIf (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "pins")) (EApp (EApp (EVar "filterTestsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))) (EVar "None")))
(DTypeSig false "multiNativeRuns" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))))))
(DFunDef false "multiNativeRuns" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EApp (EApp (EApp (EApp (EVar "mergingEngine") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "batch"))) (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "batch")))
(DTypeSig false "singleNativeRuns" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))) (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))
(DFunDef false "singleNativeRuns" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EBlock (DoLet false false (PVar "merging") (EApp (EApp (EApp (EApp (EVar "mergingEngine") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "batch"))) (DoLet false false (PVar "early") (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "merging")) (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target"))) (EApp (EVar "Some") (EApp (EVar "trees") (ELit LUnit))) (EVar "None"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EVar "merging")) (EVar "options")) (EVar "target")) (EVar "pins")) (EApp (EApp (EVar "optionOr") (EVar "unreadTrees")) (EVar "early"))) (EVar "batch"))) (DoExpr (ETuple (EVar "early") (EVar "merged")))))
(DTypeSig false "nativeRunsFor" (TyFun (TyApp (TyCon "Option") (TyCon "Engine")) (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))
(DFunDef false "nativeRunsFor" ((PVar "merging") (PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "batch")) (EApp (EApp (EVar "$core.andThen") (EVar "merging")) (ELam ((PVar "engine")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendOf") (EVar "engine"))) (ELam ((PVar "backend")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runMergedNativeArms") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EFieldAccess (EVar "target") "decls")) (EIf (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "batch") "examples")) (EApp (EVar "Some") (EVar "batch")) (EVar "None"))) (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "nativePropPhase") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "trees")))))))))
(DTypeSig false "nativePropPhase" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "NativePropLeaf") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "nativePropPhase" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "trees") (PVar "leaf")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "program")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledPropRows") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "leaf")) (EVar "program")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nativePropRowsOr" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))
(DFunDef false "nativePropRowsOr" ((PList (PVar "engine")) (PVar "native") (PVar "run")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild (PVar "rows") PWild PWild)) () (EVar "rows")) (arm (PCon "None") () (EApp (EVar "run") (ELit LUnit)))))
(DFunDef false "nativePropRowsOr" (PWild PWild (PVar "run")) (EApp (EVar "run") (ELit LUnit)))
(DData Private "EngineRows" () ((variant "EngineRows" (ConNamed (field "merged" (TyApp (TyCon "Option") (TyCon "NativeArmResults"))) (field "worker" (TyCon "EvalWorkerRows"))))) ())
(DTypeSig false "armResultsFor" (TyFun (TyCon "Engine") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))
(DFunDef false "armResultsFor" ((PVar "engine") (PCon "Some" (PAs "arms" (PCon "NativeArmResults" (PVar "backend") PWild PWild PWild PWild)))) (EIf (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "engine")) (EApp (EVar "Some") (EVar "backend"))) (EApp (EVar "Some") (EVar "arms")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "armResultsFor" (PWild PWild) (EVar "None"))
(DTypeSig true "filterMatchedNothingText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "filterMatchedNothingText" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": --filter matched no doctests, props, or `test \"…\"` decls"))))
(DTypeSig false "filterMatchedNothingNotice" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "filterMatchedNothingNotice" ((PVar "target")) (EApp (EVar "ePutStrLn") (EApp (EVar "filterMatchedNothingText") (EVar "target"))))
(DTypeSig false "filterExamplesByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyCon "Example")))))
(DFunDef false "filterExamplesByName" ((PCon "None") (PVar "examples")) (EVar "examples"))
(DFunDef false "filterExamplesByName" ((PCon "Some" (PVar "sub")) (PVar "examples")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ex")) (EApp (EApp (EVar "substringMatch") (EMethodRef "sub")) (EApp (EVar "exampleInput") (EVar "ex"))))) (EVar "examples")))
(DTypeSig false "runDoctests" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))
(DFunDef false "runDoctests" ((PVar "options") (PVar "report") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "running doctests in ")) (EFieldAccess (EVar "target") "path")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (ELit (LString "  (no doctests found)")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (ETuple (EVar "True") (EVar "noTally"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "runEngines") (EFieldAccess (EVar "options") "engines")) (EVar "report")) (EFieldAccess (EVar "target") "path")) (ELam ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "trees")) (EVar "merged")) (EVar "batch")))))))))
(DTypeSig false "runEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEngines" ((PList (PVar "engine")) (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine"))))
(DFunDef false "runEngines" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "engines")) (EVar "report")) (EVar "path")) (EVar "run")))
(DTypeSig false "runEnginesTagged" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Engine") (TyEffect ("IO") None (TyCon "RunResult"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))
(DFunDef false "runEnginesTagged" ((PVar "engines") (PVar "report") (PVar "path") (PVar "run")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EVar "True") (EVar "noTally"))) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PTuple (PVar "ok") (PVar "tally")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "path")) (EApp (EVar "run") (EVar "engine")))) (DoLet false false (PTuple (PVar "restOk") (PVar "restTally")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (ETuple (EBinOp "&&" (EVar "ok") (EVar "restOk")) (EApp (EApp (EVar "tallyAdd") (EVar "tally")) (EVar "restTally")))))))) (EApp (EVar "go") (EVar "engines"))))
(DTypeSig false "runChosenOn" (TyFun (TyCon "Engine") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "runChosenOn" ((PVar "engine") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EVar "runChosen") (EVar "trees")) (EVar "batch"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EVar "compiledDoctests") (EVar "engine")) (EVar "backend")) (EVar "target")) (EVar "merged")) (EVar "batch")))))
(DTypeSig false "compiledDoctests" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult"))))))))
(DFunDef false "compiledDoctests" ((PVar "engine") (PVar "backend") (PVar "target") (PVar "merged") (PVar "batch")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild (PVar "result") PWild PWild PWild)) () (EVar "result")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runNativeDoctests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EFieldAccess (EVar "target") "decls")) (EVar "batch")))))
(DTypeSig false "runChosen" (TyFun (TyCon "DoctestTrees") (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyCon "RunResult")))))
(DFunDef false "runChosen" ((PCon "DtPair" (PCon "Err" (PVar "e"))) (PVar "batch")) (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Err") (EVar "e"))) (EVar "batch")))
(DFunDef false "runChosen" ((PCon "DtPair" (PCon "Ok" (PVar "trees"))) (PVar "batch")) (EBlock (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))) (DoExpr (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EFieldAccess (EVar "injectedExampleDiags") "value")) (EVar "batch"))))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "batch")))))
(DFunDef false "runChosen" ((PCon "DtSingle" (PVar "prelude") (PVar "target") (PVar "examplesProgram")) (PVar "batch")) (EBlock (DoLet false false (PVar "allUser") (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")))) (DoLet false false (PVar "isCore") (EApp (EVar "programIsCore") (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EFieldAccess (EVar "target") "decls"))) (DoLet false false (PVar "resolved") (EMatch (EVar "examplesProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EApp (EApp (EVar "singleRootId") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (EVar "allUser"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (ELit (LString "__main__")) (EFieldAccess (EVar "target") "path"))))) (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EVar "livePrelude"))) (EVar "resolved"))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "perModule") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EIf (EVar "isCore") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "coreE") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE"))))) (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreE")) (ETuple (ELit (LString "__main__")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE")))))) (DoExpr (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EApp (EVar "exampleDiagLines") (EVar "perModule"))) (EVar "batch"))))) (DoExpr (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "batch")))))
(DTypeSig false "renderExamples" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "DoctestBatch") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "renderExamples" ((PVar "env") (PVar "diags") (PVar "batch")) (EApp (EApp (EApp (EApp (EApp (EVar "renderExamplesGo") (EVar "env")) (EVar "diags")) (EFieldAccess (EVar "batch") "bindings")) (ELit (LInt 0))) (EFieldAccess (EVar "batch") "examples")))
(DTypeSig false "renderExamplesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "renderExamplesGo" ((PVar "env") (PVar "diags") (PVar "srs0") (PVar "i0") (PVar "exs0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PList) PWild (PCons PWild PWild)) (EListLit)) (clause ((PCons (PVar "sr") (PVar "srRest")) (PVar "i") (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "renderOneExample") (EVar "env")) (EVar "diags")) (EVar "sr")) (EVar "i")) (EVar "ex")) (EApp (EApp (EApp (EVar "go") (EVar "srRest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EApp (EVar "go") (EVar "srs0")) (EVar "i0")) (EVar "exs0"))))
(DTypeSig false "renderOneExample" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "Int") (TyFun (TyCon "Example") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderOneExample" (PWild PWild (PCon "Err" (PVar "synthMsg")) PWild PWild) (EApp (EVar "Err") (EVar "synthMsg")))
(DFunDef false "renderOneExample" ((PVar "env") (PVar "diags") (PCon "Ok" PWild) (PVar "i") (PVar "ex")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EApp (EVar "exampleLine") (EVar "ex")))) (EVar "diags")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLabel") (EVar "ex")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupBinding") (EApp (EVar "synthBinderName") (EVar "i"))) (EVar "env")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "could not evaluate: ")) (EApp (EVar "exampleLabel") (EVar "ex"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EApp (EVar "ppValue") (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))))))))
(DTypeSig true "singleRootId" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "singleRootId" ((PVar "roots") (PVar "target")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "target"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoExpr (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "target")))))
(DTypeSig false "reportDoctests" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "RunResult") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))
(DFunDef false "reportDoctests" ((PVar "report") (PVar "target") (PVar "result")) (EBlock (DoExpr (EApp (EApp (EVar "printDoctestDetails") (EVar "target")) (EApp (EApp (EVar "quietDoctestRows") (EVar "report")) (EApp (EVar "runDetails") (EVar "result"))))) (DoLet false false (PVar "total") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "result")) (EApp (EVar "runFailed") (EVar "result"))) (EApp (EVar "runErrors") (EVar "result")))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "plainKind")) (EApp (EVar "runPassed") (EVar "result"))) (EVar "total"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "doctestFailSuffix") (EVar "result")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (ETuple (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "result")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "result")) (ELit (LInt 0)))) (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "runPassed") (EVar "result"))) (fa "tallyFailed" (EBinOp "+" (EApp (EVar "runFailed") (EVar "result")) (EApp (EVar "runErrors") (EVar "result")))) (fa "tallyErrors" (EApp (EVar "runErrors") (EVar "result"))) (fa "tallyKnownRed" (ELit (LInt 0)))))))))
(DData Private "Tally" () ((variant "Tally" (ConNamed (field "tallyPassed" (TyCon "Int")) (field "tallyFailed" (TyCon "Int")) (field "tallyErrors" (TyCon "Int")) (field "tallyKnownRed" (TyCon "Int"))))) ())
(DTypeSig false "noTally" (TyCon "Tally"))
(DFunDef false "noTally" () (ERecordCreate "Tally" ((fa "tallyPassed" (ELit (LInt 0))) (fa "tallyFailed" (ELit (LInt 0))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (ELit (LInt 0))))))
(DTypeSig false "tallyAdd" (TyFun (TyCon "Tally") (TyFun (TyCon "Tally") (TyCon "Tally"))))
(DFunDef false "tallyAdd" ((PCon "Tally" (PVar "p") (PVar "f") (PVar "e") (PVar "k")) (PCon "Tally" (PVar "p2") (PVar "f2") (PVar "e2") (PVar "k2"))) (ERecordCreate "Tally" ((fa "tallyPassed" (EBinOp "+" (EVar "p") (EVar "p2"))) (fa "tallyFailed" (EBinOp "+" (EVar "f") (EVar "f2"))) (fa "tallyErrors" (EBinOp "+" (EVar "e") (EVar "e2"))) (fa "tallyKnownRed" (EBinOp "+" (EVar "k") (EVar "k2"))))))
(DTypeSig false "tallyRows" (TyFun (TyCon "Tally") (TyCon "Int")))
(DFunDef false "tallyRows" ((PCon "Tally" (PVar "p") (PVar "f") PWild (PVar "k"))) (EBinOp "+" (EBinOp "+" (EVar "p") (EVar "f")) (EVar "k")))
(DTypeSig false "printTotalLine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tally")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printTotalLine" ((PVar "engines") (PVar "target") (PVar "tallies")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EDictApp "count") (ELam ((PVar "t")) (EBinOp ">" (EApp (EVar "tallyRows") (EVar "t")) (ELit (LInt 0))))) (EVar "tallies"))) (DoLet false false (PVar "several") (EBinOp "||" (EBinOp ">=" (EVar "shown") (ELit (LInt 2))) (EBinOp "&&" (EBinOp ">=" (EVar "shown") (ELit (LInt 1))) (EBinOp ">=" (EApp (EVar "listLen") (EVar "engines")) (ELit (LInt 2)))))) (DoExpr (EIf (EVar "several") (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EVar "totalLineText") (EVar "target")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "tallyAdd")) (EVar "noTally")) (EVar "tallies"))))) (ELit LUnit)))))
(DTypeSig false "totalLineText" (TyFun (TyCon "String") (TyFun (TyCon "Tally") (TyCon "String"))))
(DFunDef false "totalLineText" ((PVar "target") (PCon "Tally" (PVar "p") (PVar "f") (PVar "e") (PVar "k"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "totalKind")) (EVar "p")) (EBinOp "+" (EBinOp "+" (EVar "p") (EVar "f")) (EVar "k"))) (EApp (EApp (EApp (EVar "totalLineSuffix") (EBinOp "-" (EVar "f") (EVar "e"))) (EVar "e")) (EVar "k"))))
(DTypeSig false "summaryLineText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "summaryLineText" ((PVar "target") (PVar "kind") (PVar "passed") (PVar "total")) (EBinOp "++" (EApp (EApp (EVar "summaryLead") (EVar "target")) (EVar "kind")) (EApp (EApp (EVar "summaryCounts") (EVar "passed")) (EVar "total"))))
(DTypeSig false "summaryLead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "summaryLead" ((PVar "target") (PVar "kind")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))))
(DTypeSig false "plainKind" (TyCon "String"))
(DFunDef false "plainKind" () (ELit (LString "")))
(DTypeSig false "totalKind" (TyCon "String"))
(DFunDef false "totalKind" () (ELit (LString "total ")))
(DTypeSig false "propertyKind" (TyCon "String"))
(DFunDef false "propertyKind" () (ELit (LString "properties ")))
(DTypeSig false "summaryCounts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "summaryCounts" ((PVar "passed") (PVar "total")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "passed")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "countsSep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " passed"))))
(DTypeSig false "countsSep" (TyCon "String"))
(DFunDef false "countsSep" () (ELit (LString "/")))
(DTypeSig false "propRowPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "propRowPrefix" ((PVar "name") (PVar "engine")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "propRowLead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\" ["))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "propRowArrow"))) (ELit (LString ""))))
(DTypeSig false "propRowLead" (TyCon "String"))
(DFunDef false "propRowLead" () (ELit (LString "Testing \"")))
(DTypeSig false "propRowArrow" (TyCon "String"))
(DFunDef false "propRowArrow" () (ELit (LString "] ... ")))
(DTypeSig false "totalLineSuffix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "totalLineSuffix" ((PLit (LInt 0)) (PLit (LInt 0)) (PLit (LInt 0))) (ELit (LString "")))
(DFunDef false "totalLineSuffix" ((PVar "f") (PVar "e") (PVar "k")) (EBlock (DoLet false false (PVar "parts") (EListLit (EIf (EBinOp "||" (EBinOp ">" (EVar "f") (ELit (LInt 0))) (EBinOp "==" (EVar "e") (ELit (LInt 0)))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "f")))) (ELit (LString " failed")))) (EVar "None")) (EIf (EBinOp ">" (EVar "e") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "e")))) (ELit (LString " errors")))) (EVar "None")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " known-red")))) (EVar "None")))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "somes") (EVar "parts"))))) (ELit (LString ")"))))))
(DTypeSig false "propLineTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "propLineTests" ((PVar "tsrc")) (EApp (EVar "propLines") (EApp (EVar "targetDesugared") (EVar "tsrc"))))
(DTypeSig false "elaborateModulesMangled" (TyFun (TyCon "ResolvedProgram") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "elaborateModulesMangled" ((PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "facts") (PVar "diags") PWild PWild) (EApp (EApp (EVar "elaborateModulesMangledReport") (EVar "False")) (EVar "resolved"))) (DoExpr (ETuple (EVar "trees") (EVar "facts") (EVar "diags")))))
(DTypeSig false "elaborateModulesMangledReport" (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyCon "TcReport") (TyCon "DriveOutputs")))))
(DFunDef false "elaborateModulesMangledReport" ((PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "elab") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (DoExpr (EMatch (EVar "elab") (arm (PRec "ElabResult" ((rf "erCore" (PVar "coreE")) (rf "erModules" (PVar "modulesE")) (rf "erPerModule" (PVar "perModule")) (rf "erResidual" (PVar "residual"))) true) () (ETuple (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EVar "coreE") (EVar "modulesE"))) (EApp (EVar "factsOfElab") (EVar "elab")) (EBinOp "++" (EVar "residual") (EApp (EApp (EVar "perModuleErrors") (EVar "perModule")) (EListLit))) (EVar "report") (EVar "outputs")))))))
(DTypeSig false "runPropsPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))
(DFunDef false "runPropsPinned" ((PVar "options") (PVar "report") (PVar "target") (PVar "pins") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (ETuple (EVar "False") (EVar "noTally"))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeProps") (EVar "pins")) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "rows")))) (DoLet false false (PVar "ok") (EApp (EApp (EVar "printGradedPropRows") (EVar "None")) (EApp (EApp (EVar "quietPropRows") (EVar "report")) (EVar "graded")))) (DoExpr (EApp (EApp (EVar "printPropSummary") (EFieldAccess (EVar "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedProps") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedProps") (EVar "graded"))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountProps") (EVar "graded")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printPropSummary" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printPropSummary" (PWild (PList)) (ELit LUnit))
(DFunDef false "printPropSummary" ((PVar "target") (PVar "rows")) (EBlock (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "propertyKind")) (EApp (EVar "cliCountPassedGradedProps") (EVar "rows"))) (EApp (EVar "listLen") (EVar "rows")))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "gradedTestSummarySuffix") (EApp (EVar "cliCountFailedGradedProps") (EVar "rows"))) (ELit (LInt 0))) (EApp (EVar "knownRedCountProps") (EVar "rows"))))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n"))))))
(DTypeSig false "printGradedPropRows" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "printGradedPropRows" (PWild (PList)) (EVar "True"))
(DFunDef false "printGradedPropRows" ((PVar "told") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoLet false false (PVar "fullDetail") (EApp (EVar "propResultDetail") (EVar "raw"))) (DoLet false false (PVar "ownDetail") (EApp (EVar "withoutPrinted") (EVar "fullDetail"))) (DoLet false false (PVar "shownDetail") (EMatch (EApp (EApp (EVar "toldProp") (EVar "told")) (EVar "ownDetail")) (arm (PCon "Some" (PVar "first")) () (EBinOp "++" (EBinOp "++" (ELit (LString "the same error as \"")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "\", above")))) (arm (PCon "None") () (EVar "ownDetail")))) (DoLet false false (PVar "rawDetail") (EMatch (EApp (EVar "gradedPropPinDetail") (EVar "row")) (arm (PCon "Some" (PVar "pin")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shownDetail"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "pin"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "shownDetail")))) (DoLet false false (PVar "detail") (EIf (EBinOp "&&" (EApp (EVar "propResultPassed") (EVar "raw")) (EBinOp "==" (EVar "rawDetail") (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultCases") (EVar "raw"))))) (ELit (LString " tests passed"))) (EVar "rawDetail"))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "propRowPrefix") (EApp (EVar "propResultName") (EVar "raw"))) (EApp (EVar "propResultEngine") (EVar "raw"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "gradedPropHumanStatus") (EVar "row")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ")"))))) (DoLet false false PWild (EIf (EBinOp "==" (EApp (EVar "gradedPropStatus") (EVar "row")) (ELit (LString "pass"))) (ELit LUnit) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  Seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultSeed") (EVar "raw"))))) (ELit (LString "; Cases: "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "propResultCases") (EVar "raw"))))) (ELit (LString "")))))) (DoLet false false PWild (EMatch (EApp (EApp (EVar "printedPart") (EVar "ownDetail")) (EVar "fullDetail")) (arm (PLit (LString "")) () (ELit LUnit)) (arm (PVar "printed") () (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EVar "splitNl") (EVar "printed")))))))) (DoLet false false (PVar "nextTold") (EIf (EBinOp "&&" (EApp (EVar "isLongDetail") (EVar "ownDetail")) (EApp (EVar "isNone") (EApp (EApp (EVar "toldProp") (EVar "told")) (EVar "ownDetail")))) (EApp (EVar "Some") (ETuple (EVar "ownDetail") (EApp (EVar "propResultName") (EVar "raw")))) (EVar "told"))) (DoLet false false (PVar "restPassed") (EApp (EApp (EVar "printGradedPropRows") (EVar "nextTold")) (EVar "rest"))) (DoExpr (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EVar "restPassed")))))
(DTypeSig false "printedPart" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "printedPart" ((PVar "plain") (PVar "full")) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "full")) (EApp (EVar "stringLength") (EVar "plain"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "plain")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "full"))) (EVar "full")) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "toldProp" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "toldProp" ((PCon "Some" (PTuple (PVar "shown") (PVar "name"))) (PVar "detail")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "shown") (EVar "detail")) (EApp (EVar "isLongDetail") (EVar "detail"))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))
(DFunDef false "toldProp" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "isLongDetail" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLongDetail" ((PVar "detail")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "detail"))))
(DTypeSig false "gradedPropHumanStatus" (TyFun (TyCon "GradedProp") (TyCon "String")))
(DFunDef false "gradedPropHumanStatus" ((PVar "row")) (EIf (EBinOp "==" (EApp (EVar "gradedPropStatus") (EVar "row")) (ELit (LString "known-red"))) (ELit (LString "KNOWN-RED")) (EIf (EApp (EVar "gradedPropPassed") (EVar "row")) (ELit (LString "OK")) (EIf (EVar "otherwise") (ELit (LString "FAILED")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "elaboratedRootProps" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "elaboratedRootProps" ((PVar "modules") (PVar "userDecls")) (EApp (EApp (EVar "optionOr") (EVar "userDecls")) (EApp (EVar "lastModule") (EVar "modules"))))
(DTypeSig false "lastModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "lastModule" ((PList)) (EVar "None"))
(DFunDef false "lastModule" ((PList (PTuple PWild (PVar "decls")))) (EApp (EVar "Some") (EVar "decls")))
(DFunDef false "lastModule" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastModule") (EVar "rest")))
(DTypeSig false "runTestDeclsPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))
(DFunDef false "runTestDeclsPinned" ((PVar "options") (PVar "report") (PVar "target") (PVar "pins") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "gradeTests") (EVar "pins")) (EApp (EVar "testRowsForPins") (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "rows"))))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EVar "printGradedTestRows") (EFieldAccess (EVar "options") "engines")) (EVar "report")) (EFieldAccess (EVar "target") "path")) (EVar "graded"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedTests") (EVar "graded"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedTests") (EVar "graded"))) (fa "tallyErrors" (EApp (EVar "snd") (EApp (EVar "gradedTestHumanFailureCounts") (EVar "graded")))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountTests") (EVar "graded")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "printGradedTestRows" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "printGradedTestRows" ((PList) PWild PWild PWild) (EVar "True"))
(DFunDef false "printGradedTestRows" ((PList (PVar "engine")) (PVar "report") (PVar "target") (PVar "rows")) (EApp (EApp (EApp (EVar "printGradedTestGroup") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "gradedTestsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "rows"))))
(DFunDef false "printGradedTestRows" ((PVar "engines") (PVar "report") (PVar "target") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "printGradedTestEngineGroups") (EVar "engines")) (EVar "report")) (EVar "target")) (EVar "rows")))
(DTypeSig false "printGradedTestEngineGroups" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "printGradedTestEngineGroups" ((PVar "xs0") (PVar "report") (PVar "target") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "True")) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "engine")))) (ELit (LString " --"))))) (DoLet false false (PVar "passed") (EApp (EApp (EApp (EVar "printGradedTestGroup") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "gradedTestsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "rows")))) (DoLet false false (PVar "restPassed") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EBinOp "&&" (EVar "passed") (EVar "restPassed"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "gradedTestsForEngine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "GradedTest")))))
(DFunDef false "gradedTestsForEngine" (PWild (PList)) (EListLit))
(DFunDef false "gradedTestsForEngine" ((PVar "engine") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "gradedTestsForEngine") (EVar "engine")) (EVar "rest"))) (DoLet false false (PTuple (PVar "rowEngine") PWild PWild PWild) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EIf (EBinOp "==" (EVar "rowEngine") (EVar "engine")) (EBinOp "::" (EVar "row") (EVar "next")) (EVar "next")))))
(DTypeSig false "printGradedTestGroup" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestGroup" ((PVar "report") (PVar "target") (PVar "rows")) (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EApp (EVar "printGradedTestLines") (EVar "report")) (EVar "target")) (EApp (EApp (EVar "quietTestRows") (EVar "report")) (EVar "rows")))) (DoLet false false (PVar "passedCount") (EApp (EVar "cliCountPassedGradedTests") (EVar "rows"))) (DoLet false false (PTuple (PVar "failedCount") (PVar "errorCount")) (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rows"))) (DoLet false false (PVar "knownRed") (EApp (EVar "knownRedCountTests") (EVar "rows"))) (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "rows"))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (ELit (LString "\n")) (EApp (EApp (EApp (EApp (EVar "summaryLineText") (EVar "target")) (EVar "plainKind")) (EVar "passedCount")) (EVar "total"))))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "gradedTestSummarySuffix") (EVar "failedCount")) (EVar "errorCount")) (EVar "knownRed")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (EVar "passed"))))
(DTypeSig false "printGradedTestLines" (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "printGradedTestLines" ((PVar "report") (PVar "target") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "told") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "]")))) (DoExpr (EIf (EBinOp "==" (EVar "report") (EVar "EveryRow")) (EApp (EApp (EApp (EVar "printTestRunning") (EVar "target")) (EVar "line")) (EVar "label")) (ELit LUnit))) (DoLet false false PWild (EIf (EBinOp "==" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  known-red ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "gradedTestPinDetailText") (EVar "row")))) (ELit (LString ")")))) (ELet false PWild (EApp (EApp (EApp (EApp (EApp (EVar "printTestVerdict") (EVar "target")) (EVar "told")) (EVar "line")) (EVar "label")) (EVar "raw")) (EMatch (EApp (EVar "gradedTestPinDetail") (EVar "row")) (arm (PCon "Some" (PVar "detail")) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "  pin: ")) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit)))))) (DoLet false false (PVar "restPassed") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "toldAfter") (EVar "told")) (EVar "line")) (EVar "raw"))) (EVar "rest"))) (DoExpr (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EVar "restPassed"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "rows"))))
(DTypeSig false "toldAfter" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "ExResult") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "toldAfter" ((PVar "told") (PVar "line") (PCon "Errored" (PVar "msg"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "toldLine") (EVar "told")) (EVar "msg"))) (EVar "told") (EIf (EVar "otherwise") (EApp (EVar "Some") (ETuple (EVar "msg") (EVar "line"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "toldAfter" ((PVar "told") PWild PWild) (EVar "told"))
(DTypeSig false "toldLine" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "toldLine" ((PCon "Some" (PTuple (PVar "shown") (PVar "line"))) (PVar "msg")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "shown") (EVar "msg")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "msg")))) (EApp (EVar "Some") (EVar "line")) (EVar "None")))
(DFunDef false "toldLine" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "gradedTestHumanFailureCounts" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gradedTestHumanFailureCounts" ((PList)) (ETuple (ELit (LInt 0)) (ELit (LInt 0))))
(DFunDef false "gradedTestHumanFailureCounts" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "failed") (PVar "errors")) (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "gradedTestStatus") (EVar "row")) (ELit (LString "known-red"))) (ETuple (EVar "failed") (EVar "errors")) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EMatch (EVar "raw") (arm (PCon "Pass" PWild PWild) () (EIf (EApp (EVar "gradedTestPassed") (EVar "row")) (ETuple (EVar "failed") (EVar "errors")) (ETuple (EBinOp "+" (EVar "failed") (ELit (LInt 1))) (EVar "errors")))) (arm (PCon "Fail" PWild PWild PWild) () (ETuple (EBinOp "+" (EVar "failed") (ELit (LInt 1))) (EVar "errors"))) (arm (PCon "Errored" PWild) () (ETuple (EVar "failed") (EBinOp "+" (EVar "errors") (ELit (LInt 1))))))))))))
(DTypeSig false "gradedTestSummarySuffix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "gradedTestSummarySuffix" ((PVar "failed") (PVar "errors") (PVar "knownRed")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "failed") (ELit (LInt 0))) (EBinOp "==" (EVar "errors") (ELit (LInt 0)))) (EBinOp "==" (EVar "knownRed") (ELit (LInt 0)))) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " failed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "knownRed")))) (ELit (LString " known-red)"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "gradedTestPinDetailText" (TyFun (TyCon "GradedTest") (TyCon "String")))
(DFunDef false "gradedTestPinDetailText" ((PVar "row")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "gradedTestPinDetail") (EVar "row"))))
(DTypeSig false "testRowsForPins" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "testRowsForPins" ((PList)) (EListLit))
(DFunDef false "testRowsForPins" ((PCons (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "result")) (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EVar "engineName") (EVar "engine")) (EVar "name") (EVar "line") (EVar "result")) (EApp (EVar "testRowsForPins") (EVar "rest"))))
(DTypeSig false "rootTestsOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))))
(DFunDef false "rootTestsOf" ((PVar "filterOpt") (PVar "target") (PVar "modsM")) (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EApp (EVar "attachRawLines") (EApp (EVar "testLineTests") (EFieldAccess (EVar "target") "source"))) (EApp (EVar "collectTests") (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EFieldAccess (EVar "target") "decls"))))))
(DTypeSig false "nativeRawTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))
(DFunDef false "nativeRawTests" ((PVar "tsrc")) (EApp (EVar "collectTests") (EApp (EVar "targetRaw") (EVar "tsrc"))))
(DTypeSig false "testLineTests" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))
(DFunDef false "testLineTests" ((PVar "tsrc")) (EApp (EVar "collectTests") (EApp (EVar "targetDesugared") (EVar "tsrc"))))
(DTypeSig false "filterTestsByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))
(DFunDef false "filterTestsByName" ((PCon "None") (PVar "tests")) (EVar "tests"))
(DFunDef false "filterTestsByName" ((PCon "Some" (PVar "sub")) (PVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EApp (EVar "substringMatch") (EMethodRef "sub")) (EApp (EVar "fst3") (EVar "t"))))) (EVar "tests")))
(DTypeSig false "fst3" (TyFun (TyTuple (TyVar "a") (TyVar "b") (TyVar "c")) (TyVar "a")))
(DFunDef false "fst3" ((PTuple (PVar "a") PWild PWild)) (EVar "a"))
(DTypeSig false "attachRawLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))
(DFunDef false "attachRawLines" (PWild (PList)) (EListLit))
(DFunDef false "attachRawLines" ((PList) (PCons (PTuple (PVar "name") PWild (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (ELit (LInt 0)) (EVar "body")) (EApp (EApp (EVar "attachRawLines") (EListLit)) (EVar "rest"))))
(DFunDef false "attachRawLines" ((PCons (PTuple PWild (PVar "l") PWild) (PVar "rawRest")) (PCons (PTuple (PVar "name") PWild (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (EVar "l") (EVar "body")) (EApp (EApp (EVar "attachRawLines") (EVar "rawRest")) (EVar "rest"))))
(DTypeSig false "uncapableExternsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "uncapableExternsMsg" ((PVar "target") (PVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": `test \"…\"` declarations reach "))) (EApp (EVar "$core.display") (EApp (EVar "externWord") (EVar "names")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinCommas") (EVar "names")))) (ELit (LString ", which `medaka test` does not provide under the interpreter, so no test was run; run them natively with `medaka test --native "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`"))))
(DTypeSig false "externWord" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "externWord" ((PList PWild)) (ELit (LString "the extern")))
(DFunDef false "externWord" (PWild) (ELit (LString "the externs")))
(DTypeSig false "joinCommas" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinCommas" ((PList)) (ELit (LString "")))
(DFunDef false "joinCommas" ((PList (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "joinCommas" ((PCons (PVar "n") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, "))) (EApp (EVar "joinCommas") (EVar "rest"))))
(DTypeSig false "printTestRunning" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "printTestRunning" ((PVar "target") (PVar "line") (PVar "name")) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  running ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DData Public "Report" () ((variant "EveryRow" (ConPos)) (variant "OmitPlainPasses" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Report")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EveryRow") (PCon "EveryRow")) () (EVar "True")) (arm (PTuple (PCon "OmitPlainPasses") (PCon "OmitPlainPasses")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Report")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EveryRow") () (ELit (LString "EveryRow"))) (arm (PCon "OmitPlainPasses") () (ELit (LString "OmitPlainPasses")))))))
(DTypeSig false "quietDoctestRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "Example") (TyCon "ExResult"))))))
(DFunDef false "quietDoctestRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietDoctestRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "isPassResult") (EApp (EVar "snd") (EVar "row")))))) (EVar "rows")))
(DTypeSig false "isPassResult" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "isPassResult" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "isPassResult" (PWild) (EVar "False"))
(DTypeSig false "gradedTestPlainPass" (TyFun (TyCon "GradedTest") (TyCon "Bool")))
(DFunDef false "gradedTestPlainPass" ((PVar "row")) (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EApp (EVar "isNone") (EApp (EVar "gradedTestPinDetail") (EVar "row")))))
(DTypeSig false "gradedPropPlainPass" (TyFun (TyCon "GradedProp") (TyCon "Bool")))
(DFunDef false "gradedPropPlainPass" ((PVar "row")) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EApp (EVar "isNone") (EApp (EVar "gradedPropPinDetail") (EVar "row")))))
(DTypeSig false "quietTestRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyApp (TyCon "List") (TyCon "GradedTest")))))
(DFunDef false "quietTestRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietTestRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedTestPlainPass") (EVar "row"))))) (EVar "rows")))
(DTypeSig false "quietPropRows" (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedProp")))))
(DFunDef false "quietPropRows" ((PCon "EveryRow") (PVar "rows")) (EVar "rows"))
(DFunDef false "quietPropRows" ((PCon "OmitPlainPasses") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EVar "gradedPropPlainPass") (EVar "row"))))) (EVar "rows")))
(DTypeSig false "indentVerdictMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indentVerdictMsg" ((PVar "msg")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "       ")) (EVar "$sec$s")))) (EApp (EVar "splitNl") (EVar "msg")))))
(DTypeSig false "printTestVerdict" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "ExResult") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "printTestVerdict" ((PVar "target") (PVar "told") (PVar "line") (PVar "name") (PVar "result")) (EBlock (DoLet false false (PVar "loc") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))) (DoExpr (EMatch (EVar "result") (arm (PCon "Pass" PWild PWild) () (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ok   ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Fail" (PVar "msg") PWild PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EVar "msg")))))) (arm (PCon "Errored" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "indentVerdictMsg") (EApp (EApp (EApp (EVar "erroredText") (EVar "target")) (EVar "told")) (EVar "msg")))))))))))
(DTypeSig false "erroredText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "erroredText" ((PVar "target") (PVar "told") (PVar "msg")) (EMatch (EApp (EApp (EVar "toldLine") (EVar "told")) (EVar "msg")) (arm (PCon "Some" (PVar "first")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the same error as ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "first")))) (ELit (LString ", above")))) (arm (PCon "None") () (EVar "msg"))))
(DTypeSig true "runTestGradedReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))
(DFunDef false "runTestGradedReport" ((PVar "options") (PVar "inputs") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "prepareTarget") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "inputs") "pnStdlibDir")) (EFieldAccess (EVar "target") "path"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "TestSetupError")) (EApp (EVar "loadTargetPins") (EVar "target")))) (ELam ((PVar "pins")) (EApp (EApp (EApp (EApp (EVar "reportPinned") (EVar "options")) (EVar "inputs")) (EVar "target")) (EVar "pins")))))))
(DTypeSig false "reportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport"))))))))
(DFunDef false "reportPinned" ((PVar "options") (PVar "inputs") (PVar "target") (PVar "pins")) (EBlock (DoLet false false (PVar "prelude") (EApp (EVar "testPrelude") (EVar "inputs"))) (DoLet false false (PVar "rule") (EApp (EApp (EVar "gateRuleFor") (EFieldAccess (EVar "options") "engines")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EApp (EApp (EApp (EVar "reportMulti") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "rule")) (EVar "pins")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportSingle") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "rule")) (EVar "held")) (EVar "pins")))) (EApp (EApp (EApp (EVar "singleFileGate") (EVar "prelude")) (EVar "target")) (EVar "rule")))))))
(DData Public "GradedReport" () ((variant "GradedReport" (ConNamed (field "doctests" (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))) (field "props" (TyApp (TyCon "List") (TyCon "GradedProp"))) (field "tests" (TyApp (TyCon "List") (TyCon "GradedTest"))) (field "typecheckSkipped" (TyCon "Bool"))))) ())
(DTypeSig true "gradedRows" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "GradedReport")))
(DFunDef false "gradedRows" ((PVar "outcome")) (EApp (EApp (EVar "resultOr") (ERecordCreate "GradedReport" ((fa "doctests" (EListLit)) (fa "props" (EListLit)) (fa "tests" (EListLit)) (fa "typecheckSkipped" (EVar "False"))))) (EVar "outcome")))
(DTypeSig false "propNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propNamesOf" ((PList)) (EListLit))
(DFunDef false "propNamesOf" ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "propNamesOf") (EVar "rest"))))
(DFunDef false "propNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "propNamesOf") (EVar "rest")))
(DTypeSig false "testNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testNamesOf" ((PList)) (EListLit))
(DFunDef false "testNamesOf" ((PCons (PCon "DTest" PWild (PVar "name") PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "testNamesOf") (EVar "rest"))))
(DFunDef false "testNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "testNamesOf") (EVar "rest")))
(DTypeSig false "reportMulti" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")))))))))
(DFunDef false "reportMulti" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "rule") (PVar "pins")) (EBlock (DoLet false false (PVar "allExamples") (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source"))) (DoLet false false (PVar "batch") (EApp (EApp (EVar "doctestBatch") (EFieldAccess (EVar "target") "decls")) (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EVar "allExamples")))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "rule" (EVar "rule")) (fa "treeUse" (EApp (EApp (EApp (EVar "treeUseOf") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "allExamples"))) (fa "batch" (EVar "batch")) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (EVar "False")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "prepared") (PVar "judged"))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EVar "phaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "target")) (EVar "prepared"))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "judged"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "options")) (EVar "target")) (EApp (EVar "DtPair") (EVar "trees"))) (EVar "merged")) (EVar "judged"))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged"))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "tests" (EVar "tests")) (fa "typecheckSkipped" (EBinOp "==" (EVar "rule") (EVar "JudgeNames"))))))))) (EVar "gated")))))
(DTypeSig false "reportSingle" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "GateRule") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyFun (TyCon "TargetPins") (TyEffect ("IO") None (TyCon "GradedReport")))))))))
(DFunDef false "reportSingle" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "rule") (PVar "held") (PVar "pins")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "targetExamples") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PTuple (PVar "batch") (PVar "examplesProgram")) (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "prelude")) (EVar "target")) (EVar "examples"))) (DoLet false false (PVar "elaborate") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EFieldAccess (EVar "options") "engines")) (EVar "prelude")) (EVar "target")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "merged")) (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "elaborate")) (EVar "batch"))) (DoExpr (EApp (EVar "armAbortReport") (EFieldAccess (EVar "options") "engines"))) (DoLet false false (PVar "doctests") (EApp (EVar "singleDoctestPhase") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "options")) (EVar "target")) (EApp (EApp (EApp (EVar "DtSingle") (EVar "prelude")) (EVar "target")) (EVar "examplesProgram"))) (EVar "merged")) (EVar "batch"))))) (DoLet false false (PTuple (PVar "props") (PVar "tests")) (EIf (EApp (EApp (EVar "runsLaterPhases") (EVar "options")) (EVar "target")) (EBlock (DoLet false false (PVar "trees") (EMatch (EVar "early") (arm (PCon "Some" (PVar "elaborated")) () (EVar "elaborated")) (arm (PCon "None") () (EApp (EVar "elaborate") (ELit LUnit))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "laterPhaseRows") (EVar "options")) (EVar "prelude")) (EVar "target")) (EVar "pins")) (EVar "trees")) (EVar "merged")))) (ETuple (EListLit) (EListLit)))) (DoExpr (ERecordCreate "GradedReport" ((fa "doctests" (EVar "doctests")) (fa "props" (EVar "props")) (fa "tests" (EVar "tests")) (fa "typecheckSkipped" (EBinOp "==" (EVar "rule") (EVar "JudgeNames"))))))))
(DTypeSig false "doctestReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "DoctestBatch") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))))))))))
(DFunDef false "doctestReport" ((PVar "options") (PVar "target") (PVar "trees") (PVar "merged") (PVar "batch")) (ELetGroup ((lgb "resultOf" (clause ((PVar "engine")) (EMatch (EFieldAccess (EVar "batch") "examples") (arm (PList) () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))) (arm PWild () (ETuple (EVar "engine") (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "engine")) (EVar "target")) (EVar "trees")) (EVar "merged")) (EVar "batch")))))))) (EApp (EApp (EMethodRef "map") (EVar "resultOf")) (EFieldAccess (EVar "options") "engines"))))
(DTypeSig false "propsReportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "propsReportPinned" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "program")) () (EApp (EApp (EApp (EVar "nativePropRowsOr") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "rows") "merged")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "program")) (EFieldAccess (EVar "rows") "worker")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "compiledPropRows" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "NativePropLeaf") (TyFun (TyCon "ProgramTrees") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "compiledPropRows" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "leaf") (PVar "trees")) (EBlock (DoLet false false (PVar "requests") (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine"))) (DoLet false false (PVar "structural") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "leaf") (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EApp (EVar "planModules") (EVar "trees"))) (EVar "requests")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EVar "trees")) (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "EngInterp"))) (arm (PCon "Err" PWild) () (EApp (EVar "structural") (ELit LUnit))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planned"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "planned"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EVar "structural") (ELit LUnit))) (arm PWild () (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EApp (EVar "helperElabDiags") (EFieldAccess (EVar "trees") "written"))) (EFieldAccess (EVar "trees") "written")) (EVar "plans")) (EApp (EApp (EApp (EApp (EVar "bridgedPropRows") (EVar "engine")) (EVar "leaf")) (EVar "target")) (EVar "requests"))))))))))))
(DTypeSig false "propsReportEngines" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "ProgramTrees") (TyFun (TyCon "EvalWorkerRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "propsReportEngines" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "worker")) (ELetGroup ((lgb "rowsOf" (clause ((PVar "engine")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerPropRows") (EVar "worker"))) (arm (PCon "Some" (PVar "backend")) () (EBlock (DoLet false false (PVar "leaf") (EApp (EVar "runNativePlannedPropRequests") (EVar "backend"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledPropRows") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "leaf")) (EVar "trees"))))))))) (EApp (EApp (EDictApp "flatMap") (EVar "rowsOf")) (EFieldAccess (EVar "options") "engines"))))
(DTypeSig false "propWorkerCli" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "propWorkerCli" ((PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" PWild) () (EApp (EVar "executablePath") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (ELit (LString "medaka"))))))
(DTypeSig false "workerPropRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "workerPropRows" ((PCon "EvalWorkerRows" (PVar "props") PWild)) (EVar "props"))
(DTypeSig false "workerTestRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "workerTestRows" ((PCon "EvalWorkerRows" PWild (PVar "tests"))) (EVar "tests"))
(DTypeSig false "appendWorkerRows" (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "EvalWorkerRows") (TyCon "EvalWorkerRows"))))
(DFunDef false "appendWorkerRows" ((PCon "EvalWorkerRows" (PVar "props") (PVar "tests")) (PCon "EvalWorkerRows" (PVar "moreProps") (PVar "moreTests"))) (EApp (EApp (EVar "EvalWorkerRows") (EBinOp "++" (EVar "props") (EVar "moreProps"))) (EBinOp "++" (EVar "tests") (EVar "moreTests"))))
(DData Public "PhaseScope" () ((variant "PropsAndTests" (ConPos)) (variant "PropsOnly" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PhaseScope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PropsAndTests") (PCon "PropsAndTests")) () (EVar "True")) (arm (PTuple (PCon "PropsOnly") (PCon "PropsOnly")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "TestOptions" () ((variant "TestOptions" (ConNamed (field "engines" (TyApp (TyCon "List") (TyCon "Engine"))) (field "cases" (TyCon "Int")) (field "filter" (TyApp (TyCon "Option") (TyCon "String"))) (field "phases" (TyCon "PhaseScope"))))) ())
(DTypeSig false "evalWorkerFor" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))
(DFunDef false "evalWorkerFor" (PWild PWild PWild PWild (PCon "Err" PWild)) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)))
(DFunDef false "evalWorkerFor" ((PVar "options") (PVar "prelude") (PVar "target") (PVar "pins") (PCon "Ok" (PVar "trees"))) (EIf (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EFieldAccess (EVar "options") "engines"))) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "props") (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "EngInterp"))) (DoLet false false (PVar "tests") (EMatch (EFieldAccess (EVar "options") "phases") (arm (PCon "PropsAndTests") () (EApp (EApp (EApp (EVar "rootTestsOf") (EFieldAccess (EVar "options") "filter")) (EVar "target")) (EFieldAccess (EVar "trees") "modules"))) (arm (PCon "PropsOnly") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "superviseEvalWorker") (EApp (EVar "propWorkerCli") (EVar "stdlibDir"))) (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "options") "filter")) (EApp (EApp (EVar "evalWorkerRequests") (EVar "props")) (EVar "tests"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "evalWorkerRequests" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")))))
(DFunDef false "evalWorkerRequests" ((PVar "props") (PVar "tests")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "EvalPropRequest")) (EVar "props")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "indexedTest")) (EMatch (EVar "indexedTest") (arm (PTuple (PVar "index") (PTuple (PVar "name") (PVar "line") PWild)) () (EApp (EApp (EApp (EVar "EvalTestRequest") (EMethodRef "index")) (EVar "name")) (EVar "line")))))) (EApp (EVar "indexed") (EVar "tests")))))
(DTypeSig false "superviseEvalWorker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))
(DFunDef false "superviseEvalWorker" ((PVar "medaka") (PVar "root") (PVar "target") (PVar "filterOpt") (PVar "requests0")) (ELetGroup ((lgb "run" (clause ((PList)) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit))) (clause ((PVar "requests")) (EBlock (DoLet false false (PVar "argv") (EBinOp "++" (EListLit (ELit (LString "test")) (ELit (LString "--eval-worker"))) (EApp (EApp (EApp (EVar "workerPositionals") (EVar "target")) (EVar "filterOpt")) (EVar "requests")))) (DoExpr (EMatch (EApp (EVar "runUnderSeed") (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))) (EVar "medaka")) (EVar "argv"))) (arm (PCon "Err" (PVar "message")) () (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "could not start interpreter property worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "could not start interpreter test worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "stdout") (PVar "workerErr"))) () (EBlock (DoLet false false (PVar "stderr") (EApp (EVar "forwardStageLines") (EVar "workerErr"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EVar "ePutStr") (EVar "stderr")) (ELit LUnit))) (DoLet false false (PVar "propDetail") (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "interpreter property worker batch aborted"))) (EVar "code")) (EVar "stderr"))) (DoLet false false (PVar "testDetail") (EApp (EApp (EApp (EVar "workerAbortDetail") (ELit (LString "interpreter test worker aborted"))) (EVar "code")) (EVar "stderr"))) (DoExpr (EMatch (EApp (EVar "takeEvalPropBootstrap") (EVar "stdout")) (arm (PCon "Err" (PVar "message")) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EVar "workerProtocolRows") (EVar "requests")) (EVar "message")) (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")))) (arm (PCon "Ok" (PTuple (PVar "nonce") (PVar "transcript"))) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "decoded") (EApp (EApp (EApp (EVar "decodeEvalPropRows") (EVar "nonce")) (EVar "requests")) (EVar "transcript"))) (DoExpr (EMatch (EVar "decoded") (arm (PCon "Ok" (PVar "rows")) () (EVar "rows")) (arm (PCon "Err" (PVar "message")) () (EApp (EApp (EVar "workerProtocolRows") (EVar "requests")) (EVar "message")))))) (EBlock (DoLet false false (PTuple (PVar "decided") (PVar "later")) (EApp (EApp (EApp (EApp (EVar "attributeEvalAbort") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EApp (EApp (EApp (EVar "decodeEvalPropPrefix") (EVar "nonce")) (EVar "requests")) (EVar "transcript")))) (DoExpr (EApp (EApp (EVar "appendWorkerRows") (EVar "decided")) (EApp (EVar "run") (EVar "later"))))))))))))))))) (EApp (EVar "run") (EVar "requests0"))))
(DTypeSig false "attributeEvalAbort" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "EvalWorkerRows")) (TyTuple (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "EvalWorkerRequest"))))))))
(DFunDef false "attributeEvalAbort" ((PVar "requests") (PVar "propDetail") (PVar "testDetail") (PCon "None")) (ETuple (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EListLit)))
(DFunDef false "attributeEvalAbort" ((PVar "requests") (PVar "propDetail") (PVar "testDetail") (PCon "Some" (PAs "finished" (PCon "EvalWorkerRows" (PVar "props") (PVar "tests"))))) (EMatch (EApp (EApp (EVar "drop") (EBinOp "+" (EApp (EMethodRef "length") (EVar "props")) (EApp (EMethodRef "length") (EVar "tests")))) (EVar "requests")) (arm (PList) () (ETuple (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EVar "requests")) (EVar "propDetail")) (EVar "testDetail")) (EListLit))) (arm (PCons (PVar "culprit") (PVar "later")) () (ETuple (EApp (EApp (EVar "appendWorkerRows") (EVar "finished")) (EApp (EApp (EApp (EVar "workerRuntimeRequestRows") (EListLit (EVar "culprit"))) (EVar "propDetail")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "testDetail"))) (ELit (LString "; the abort happened while this test was running"))))) (EVar "later")))))
(DTypeSig false "workerAbortDetail" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "workerAbortDetail" ((PVar "summary") (PVar "code") (PVar "stderr")) (EBlock (DoLet false false (PVar "quoted") (EApp (EVar "abortLine") (EApp (EVar "splitNl") (EVar "stderr")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "summary"))) (ELit (LString " (exit "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")"))) (EIf (EBinOp "==" (EVar "quoted") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " — ")) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString ""))))))))
(DTypeSig false "workerPositionals" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "workerPositionals" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBinOp "::" (EVar "target") (EBinOp "::" (EApp (EVar "render") (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "filterOpt")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EApp (EVar "workerPropRequests") (EVar "requests")))))) (EApp (EVar "workerRequestPositionals") (EVar "requests"))))))
(DTypeSig false "workerRequestPositionals" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "workerRequestPositionals" ((PList)) (EListLit))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalPropRequest" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "rest"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "seed")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "cases")))) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))))
(DFunDef false "workerRequestPositionals" ((PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EMethodRef "index")))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (EBinOp "::" (EApp (EVar "render") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "line")))) (EApp (EVar "workerRequestPositionals") (EVar "rest"))))))
(DTypeSig false "workerPropRequests" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyApp (TyCon "List") (TyCon "PropRequest"))))
(DFunDef false "workerPropRequests" () (EApp (EMethodRef "filterMap") (ELam ((PVar "request")) (EMatch (EVar "request") (arm (PCon "EvalPropRequest" (PVar "propRequest")) () (EApp (EVar "Some") (EVar "propRequest"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "isTestRequest" (TyFun (TyCon "EvalWorkerRequest") (TyCon "Bool")))
(DFunDef false "isTestRequest" ((PCon "EvalTestRequest" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isTestRequest" (PWild) (EVar "False"))
(DTypeSig false "erroredTestRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))
(DFunDef false "erroredTestRows" ((PVar "requests") (PVar "message")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "request")) (EMatch (EVar "request") (arm (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "line") (EApp (EVar "Errored") (EVar "message"))))) (arm PWild () (EVar "None"))))) (EVar "requests")))
(DTypeSig false "workerRuntimeRows" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "PropResult")))))
(DFunDef false "workerRuntimeRows" ((PList) PWild) (EListLit))
(DFunDef false "workerRuntimeRows" ((PCons (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PVar "rest")) (PVar "message")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropRuntimeError"))) (EVar "message")) (EVar "seed")) (EVar "cases")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "rest")) (EVar "message"))))
(DTypeSig false "workerRuntimeRequestRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "EvalWorkerRows")))))
(DFunDef false "workerRuntimeRequestRows" ((PVar "requests") (PVar "propDetail") (PVar "testDetail")) (EApp (EApp (EVar "EvalWorkerRows") (EApp (EApp (EVar "workerRuntimeRows") (EApp (EVar "workerPropRequests") (EVar "requests"))) (EVar "propDetail"))) (EApp (EApp (EVar "erroredTestRows") (EVar "requests")) (EVar "testDetail"))))
(DTypeSig false "workerProtocolRows" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "String") (TyCon "EvalWorkerRows"))))
(DFunDef false "workerProtocolRows" ((PVar "requests") (PVar "message")) (EApp (EApp (EVar "EvalWorkerRows") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "helperProtocolResult") (ELit (LString "eval"))) (EVar "message"))) (EApp (EVar "workerPropRequests") (EVar "requests")))) (EApp (EApp (EVar "erroredTestRows") (EVar "requests")) (EVar "message"))))
(DTypeSig true "runEvalWorker" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runEvalWorker" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "nonce") (EApp (EVar "startEvalPropWorker") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read the prelude: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "inputs")) () (EMatch (EApp (EVar "readSource") (EVar "target")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read worker target: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "source")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "source")) (arm (PCon "Err" PWild) () (EApp (EVar "evalWorkerDie") (ELit (LString "could not parse worker target")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "parsedTarget") (EVar "stdlibDir")) (EVar "target")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runEvalWorkerSource") (EVar "parsed")) (EVar "nonce")) (EVar "filterOpt")) (EVar "requests")) (EVar "inputs")))))))))))))
(DTypeSig false "evalWorkerDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "evalWorkerDie" ((PVar "message")) (ELet false PWild (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EApp (EVar "stageExit") (ELit (LInt 1)))))
(DTypeSig false "runEvalWorkerSource" (TyFun (TyCon "TestTarget") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalWorkerSource" ((PVar "target") (PVar "nonce") (PVar "filterOpt") (PVar "requests") (PVar "inputs")) (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "False")) (EVar "inputs"))) (DoLet false false (PVar "prelude") (EApp (EVar "testPrelude") (EVar "inputs"))) (DoLet false false (PVar "rule") (EApp (EApp (EVar "gateRuleFor") (EListLit (EVar "EngInterp"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EFieldAccess (EVar "target") "decls")) (EBlock (DoLet false false (PVar "prepared") (EApp (EVar "prepareMulti") (ERecordCreate "MultiRequest" ((fa "prelude" (EVar "prelude")) (fa "target" (EVar "target")) (fa "rule" (EVar "rule")) (fa "treeUse" (EVar "TreesAsWritten")) (fa "batch" (ERecordCreate "DoctestBatch" ((fa "examples" (EListLit)) (fa "bindings" (EListLit))))) (fa "stdlibTrees" (EVar "FromSource")) (fa "held" (EVar "False")))))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Err" (PVar "err")) () (EApp (EVar "evalWorkerDie") (EApp (EApp (EApp (EVar "gateRefusal") (EVar "rule")) (EVar "target")) (EVar "err")))) (arm (PCon "Ok" (PTuple (PVar "work") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "work") (ELit LUnit))) (EVar "None")) (EVar "target")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))))))) (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "diags")) (EApp (EApp (EVar "prepareSingle") (EVar "prelude")) (EVar "target"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "Ok") (EVar "trees"))) (EApp (EVar "Some") (EVar "diags"))) (EVar "target")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce"))))))))
(DTypeSig false "emitWorkerRuntimeRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitWorkerRuntimeRows" ((PVar "nonce") (PVar "requests") (PVar "detail")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "requests")) (EVar "detail"))))
(DTypeSig false "emitPlanErrorRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitPlanErrorRows" ((PVar "nonce") (PVar "err") (PVar "requests")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EVar "preparedResults") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preparedPlanError") (ELit (LString "eval"))) (EVar "err"))) (EVar "requests")))))
(DTypeSig false "runEvalRequestRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "runEvalRequestRows" ((PVar "nonce") (PVar "pair") (PVar "held") (PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "props") (EApp (EVar "workerPropRequests") (EVar "requests"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "props")) (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPropRows") (EVar "nonce")) (EVar "pair")) (EVar "held")) (EVar "target")) (EVar "props")) (ELit LUnit))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EApp (EApp (EApp (EApp (EVar "runEvalTestRows") (EVar "nonce")) (EVar "pair")) (EVar "target")) (EVar "filterOpt")) (EVar "requests")) (ELit LUnit)))))
(DTypeSig false "runEvalPropRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "Err" (PVar "message")) PWild PWild (PVar "requests")) (EApp (EApp (EApp (EVar "emitWorkerRuntimeRows") (EVar "nonce")) (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker could not prepare properties: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "Ok" (PVar "trees")) (PVar "held") (PVar "target") (PVar "requests")) (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EVar "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "rows"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "rows"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EListLit)) (EVar "rows")) (EVar "target")) (EVar "trees"))) (arm PWild () (EBlock (DoLet false false (PVar "baseline") (EMatch (EVar "held") (arm (PCon "Some" (PVar "diags")) () (EVar "diags")) (arm (PCon "None") () (EApp (EVar "helperElabDiags") (EFieldAccess (EVar "trees") "written"))))) (DoExpr (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EVar "baseline")) (EFieldAccess (EVar "trees") "written")) (EVar "plans")) (EApp (EApp (EApp (EVar "runValidatedEvalRequests") (EVar "nonce")) (EVar "target")) (EVar "requests"))))))))))))
(DTypeSig false "runValidatedEvalRequests" (TyFun (TyCon "String") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "HelperValidation") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runValidatedEvalRequests" ((PVar "nonce") (PVar "target") (PVar "requests") (PVar "validation")) (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EFieldAccess (EVar "validation") "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planned"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "rejectUnbridged") (EVar "planEnv")) (ELit (LString "eval"))) (EVar "validation")) (EVar "planned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EFieldAccess (EVar "validation") "helpers")) (EVar "rows")) (EVar "target")) (EFieldAccess (EVar "validation") "trees")))))))
(DTypeSig false "runEvalPreparedRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "TestTarget") (TyFun (TyCon "ProgramTrees") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "runEvalPreparedRows" ((PVar "nonce") (PVar "env") (PVar "helpers") (PVar "rows") (PVar "target") (PVar "trees")) (EApp (EApp (EVar "withRootEvalEnv") (EVar "trees")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EApp (EVar "emitEvalPropPrepared") (EVar "nonce"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "streamPreparedPropRequests") (EVar "env")) (EVar "helpers")) (EVar "rows")) (EApp (EVar "propLineTests") (EFieldAccess (EVar "target") "source"))) (EVar "evalEnv")) (EApp (EVar "programDecls") (EVar "trees"))) (EApp (EVar "emitEvalPropRow") (EVar "nonce"))))))))
(DTypeSig false "withRootEvalEnv" (TyFun (TyCon "ProgramTrees") (TyFun (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))
(DFunDef false "withRootEvalEnv" ((PVar "trees") (PVar "consume")) (EApp (EVar "consume") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEvalEnvFacts") (EFieldAccess (EVar "trees") "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EFieldAccess (EVar "trees") "core")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "programDecls" (TyFun (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "programDecls" ((PVar "trees")) (EBinOp "++" (EFieldAccess (EVar "trees") "core") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "runEvalTestRows" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "Err" (PVar "message")) PWild PWild (PVar "requests")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker could not prepare tests: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "requests")))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "Ok" (PVar "trees")) (PVar "target") (PVar "filterOpt") (PVar "requests")) (EApp (EApp (EVar "withRootEvalEnv") (EVar "trees")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EVar "seedTestDraws") (ELit LUnit))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EVar "rootTestsOf") (EVar "filterOpt")) (EVar "target")) (EFieldAccess (EVar "trees") "modules"))) (DoLet false false (PVar "refused") (EApp (EApp (EApp (EVar "uncapableExternsEnv") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "trees") "written") "runtime") (EApp (EVar "programDecls") (EVar "trees")))) (EVar "evalEnv")) (EVar "tests"))) (DoExpr (EMatch (EVar "refused") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "runRequestedTests") (EVar "nonce")) (EVar "evalEnv")) (EVar "tests")) (EVar "requests"))) (arm (PVar "names") () (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EApp (EApp (EVar "uncapableExternsMsg") (EFieldAccess (EVar "target") "path")) (EVar "names"))) (EVar "requests")))))))))
(DTypeSig false "markerOut" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyCon "Bool")))
(DFunDef false "markerOut" ((PVar "requests")) (EApp (EVar "isNonEmptyL") (EApp (EVar "workerPropRequests") (EVar "requests"))))
(DTypeSig false "seedTestDraws" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedTestDraws" (PWild) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "Int.parse")) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED")))) (arm (PCon "Some" (PVar "seed")) () (EApp (EVar "seedRunRng") (EVar "seed"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "runRequestedTests" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runRequestedTests" ((PVar "nonce") (PVar "env") (PVar "tests") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalPropRequest" PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "drop") (EMethodRef "index")) (EVar "tests")) (arm (PCons (PTuple (PVar "selectedName") (PVar "selectedLine") (PVar "body")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "selectedName") (EVar "name")) (EBinOp "==" (EVar "selectedLine") (EVar "line"))))) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EApp (EVar "runOneTestEnv") (EVar "env")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EApp (EApp (EVar "withPrinted") (EApp (EVar "readOutput") (ELit LUnit))) (ELit (LString ""))) (EVar "result")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker selected different tests than its parent: no test ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "name")))) (ELit (LString " at index "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EMethodRef "index")))) (ELit (LString ", line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "emitTestRequestErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitTestRequestErrors" ((PVar "nonce") (PVar "message") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalPropRequest" PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "preparedPlans" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "GenPlan"))))
(DFunDef false "preparedPlans" ((PVar "rows")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rows")) (EListLit)))
(DTypeSig false "preparedPlansGo" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "preparedPlansGo" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "preparedPlansGo" ((PCons (PCon "PreparedRun" PWild PWild (PVar "plans")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EApp (EApp (EVar "prependPlans") (EVar "plans")) (EVar "acc"))))
(DFunDef false "preparedPlansGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "prependPlans" (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "prependPlans" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependPlans" ((PCons (PVar "plan") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "prependPlans") (EVar "rest")) (EBinOp "::" (EVar "plan") (EVar "acc"))))
(DTypeSig false "validateHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyCon "WrittenProgram") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "HelperValidation"))))))
(DFunDef false "validateHelperPlans" ((PVar "planEnv") (PVar "baseline") (PVar "written") (PVar "plans0")) (ELetGroup ((lgb "known" (clause () (EApp (EVar "helperDiagIndex") (EVar "baseline")))) (lgb "withoutHelpers" (clause ((PVar "rejected") (PVar "fault")) (ERecordCreate "HelperValidation" ((fa "trees" (EApp (EVar "fst") (EApp (EApp (EVar "helperElaboration") (EVar "written")) (EListLit)))) (fa "helpers" (EListLit)) (fa "rejected" (EVar "rejected")) (fa "fault" (EVar "fault")))))) (lgb "go" (clause ((PVar "plans") (PVar "rejected")) (EBlock (DoLet false false (PCon "PropHelpers" (PVar "helpers") (PVar "decls")) (EApp (EApp (EVar "propHelpersForPlans") (EVar "planEnv")) (EVar "plans"))) (DoExpr (EMatch (EVar "helpers") (arm (PList) () (EApp (EApp (EVar "withoutHelpers") (EVar "rejected")) (EVar "None"))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "diags")) (EApp (EApp (EVar "helperElaboration") (EVar "written")) (EVar "decls"))) (DoLet false false (PVar "delta") (EApp (EApp (EVar "helperDiagDelta") (EVar "known")) (EVar "diags"))) (DoLet false false (PVar "helperFiles") (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "helpers")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "bad") (PVar "unexpected")) (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "helperFiles")) (EVar "delta")) (EVar "omEmpty")) (EVar "False"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "omKeys") (EVar "bad"))) (EIf (EVar "unexpected") (EApp (EApp (EVar "withoutHelpers") (EVar "rejected")) (EApp (EVar "Some") (ELit (LString "property helper elaboration produced an unattributed diagnostic")))) (ERecordCreate "HelperValidation" ((fa "trees" (EVar "trees")) (fa "helpers" (EVar "helpers")) (fa "rejected" (EVar "rejected")) (fa "fault" (EVar "None"))))) (EBlock (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeHelperFailures") (EVar "rejected")) (EVar "bad"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "filterHelperPlans") (EVar "planEnv")) (EVar "merged")) (EVar "plans"))) (EVar "merged")))))))))))))) (EApp (EApp (EVar "go") (EVar "plans0")) (EVar "omEmpty"))))
(DTypeSig false "helperElaboration" (TyFun (TyCon "WrittenProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "helperElaboration" ((PVar "program") (PVar "decls")) (EBlock (DoLet false false (PVar "written") (ERecordUpdate (EVar "program") ((fa "modules" (EApp (EApp (EVar "injectIntoLast") (EVar "decls")) (EFieldAccess (EVar "program") "modules")))))) (DoLet false false (PTuple (PTuple (PVar "core") (PVar "modules")) (PVar "facts") (PVar "diags")) (EApp (EVar "elaborateModulesMangled") (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "written") "runtime")) (EFieldAccess (EVar "written") "core"))) (EFieldAccess (EVar "written") "modules")))) (DoExpr (ETuple (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")))) (EVar "diags")))))
(DTypeSig false "helperElabDiags" (TyFun (TyCon "WrittenProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))
(DFunDef false "helperElabDiags" ((PVar "program")) (EBlock (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EFieldAccess (EVar "program") "core"))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "program") "runtime")) (EFieldAccess (EVar "program") "core"))) (EFieldAccess (EVar "program") "modules")))) (DoExpr (EBinOp "++" (EFieldAccess (EVar "elab") "erResidual") (EApp (EApp (EVar "perModuleErrors") (EFieldAccess (EVar "elab") "erPerModule")) (EListLit))))))
(DTypeSig false "perModuleErrors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "perModuleErrors" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "perModuleErrors" ((PCons (PTuple (PVar "mid") (PTuple (PVar "errors") PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "perModuleErrors") (EVar "rest")) (EApp (EApp (EApp (EVar "prependTcRows") (EVar "mid")) (EVar "errors")) (EVar "acc"))))
(DTypeSig false "prependTcRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "prependTcRows" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependTcRows" ((PVar "mid") (PCons (PVar "diag") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "prependTcRows") (EVar "mid")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "mid") (EVar "diag")) (EVar "acc"))))
(DTypeSig false "helperDiagIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "helperDiagIndex" ((PList)) (EVar "omEmpty"))
(DFunDef false "helperDiagIndex" ((PCons (PVar "diag") (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "tcDiagGoalKey") (EVar "diag"))) (ELit LUnit)) (EApp (EVar "helperDiagIndex") (EVar "rest"))))
(DTypeSig false "helperDiagDelta" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "helperDiagDelta" (PWild (PList)) (EListLit))
(DFunDef false "helperDiagDelta" ((PVar "baseline") (PCons (PVar "diag") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "tcDiagGoalKey") (EVar "diag"))) (EVar "baseline")) (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "diag") (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "helperFileIndex" (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "helperFileIndex" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "helperFileIndex" ((PCons (PCon "PropHelper" (PVar "word") PWild PWild) (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EBinOp "++" (EBinOp "++" (ELit (LString "<property-helper:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ">")))) (EVar "word")) (EVar "acc"))))
(DTypeSig false "helperDiagFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "Bool")))))))
(DFunDef false "helperDiagFailures" (PWild (PList) (PVar "bad") (PVar "unexpected")) (ETuple (EVar "bad") (EVar "unexpected")))
(DFunDef false "helperDiagFailures" ((PVar "files") (PCons (PTuple PWild (PCon "TcDiag" PWild PWild (PVar "loc") (PVar "message") PWild PWild)) (PVar "rest")) (PVar "bad") (PVar "unexpected")) (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" (PVar "file") PWild PWild PWild PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "file")) (EVar "files")) (arm (PCon "Some" (PVar "word")) () (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "files")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EVar "message")) (EVar "bad"))) (EVar "unexpected"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "files")) (EVar "rest")) (EVar "bad")) (EVar "True"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "files")) (EVar "rest")) (EVar "bad")) (EVar "True")))))
(DTypeSig false "mergeHelperFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "mergeHelperFailures" ((PVar "prior") (PVar "next")) (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EApp (EVar "omKeys") (EVar "next"))) (EVar "prior")) (EVar "next")))
(DTypeSig false "mergeHelperFailureKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "mergeHelperFailureKeys" ((PList) (PVar "acc") PWild) (EVar "acc"))
(DFunDef false "mergeHelperFailureKeys" ((PCons (PVar "word") (PVar "rest")) (PVar "acc") (PVar "next")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "next")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EVar "rest")) (EVar "acc")) (EVar "next"))) (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EVar "message")) (EVar "acc"))) (EVar "next")))))
(DTypeSig false "filterHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan"))))))
(DFunDef false "filterHelperPlans" ((PVar "env") (PVar "rejected")) (EApp (EVar "filterList") (EApp (EApp (EVar "planHasNoRejectedCarrier") (EVar "env")) (EVar "rejected"))))
(DTypeSig false "planHasNoRejectedCarrier" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "GenPlan") (TyCon "Bool")))))
(DFunDef false "planHasNoRejectedCarrier" ((PVar "env") (PVar "rejected") (PVar "plan")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "customRejected") (EVar "rejected"))) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EListLit (EVar "plan"))))))
(DTypeSig false "plansHaveNoRejectedCarrier" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "Bool")))))
(DFunDef false "plansHaveNoRejectedCarrier" ((PVar "env") (PVar "rejected") (PVar "plans")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "customRejected") (EVar "rejected"))) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans")))))
(DTypeSig false "customRejected" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "CustomPlan") (TyCon "Bool"))))
(DFunDef false "customRejected" ((PVar "rejected") (PCon "CustomPlan" PWild PWild (PVar "word"))) (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "rejected")))
(DTypeSig false "bridgedPropRows" (TyFun (TyCon "Engine") (TyFun (TyCon "NativePropLeaf") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "HelperValidation") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "bridgedPropRows" ((PVar "engine") (PVar "leaf") (PVar "target") (PVar "requests") (PVar "validation")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EFieldAccess (EVar "validation") "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "preparedResults") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preparedPlanError") (EVar "label")) (EVar "err"))) (EVar "requests")))) (arm (PCon "Ok" (PTuple (PVar "env") (PVar "planned"))) () (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedNativeRows") (EVar "label")) (EVar "leaf")) (EApp (EApp (EApp (EApp (EVar "rejectUnbridged") (EVar "env")) (EVar "label")) (EVar "validation")) (EVar "planned"))) (EVar "target")) (EApp (EVar "planModules") (EFieldAccess (EVar "validation") "trees"))))))))
(DTypeSig false "rejectUnbridged" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "HelperValidation") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectUnbridged" ((PVar "env") (PVar "label") (PVar "validation") (PVar "rows")) (EMatch (EFieldAccess (EVar "validation") "fault") (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EApp (EVar "rejectPreparedProtocolCustom") (EVar "env")) (EVar "label")) (EVar "message")) (EVar "rows"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "rejectPreparedHelpers") (EVar "env")) (EVar "label")) (EFieldAccess (EVar "validation") "rejected")) (EVar "rows")))))
(DTypeSig false "runPreparedNativeRows" (TyFun (TyCon "String") (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "runPreparedNativeRows" ((PVar "engine") (PVar "leaf") (PVar "rows") (PVar "target") (PVar "modules")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rows")) (EApp (EApp (EApp (EApp (EVar "leaf") (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EVar "modules")) (EApp (EVar "preparedRequests") (EVar "rows")))))
(DTypeSig false "preparedRequests" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PropRequest"))))
(DFunDef false "preparedRequests" ((PList)) (EListLit))
(DFunDef false "preparedRequests" ((PCons (PCon "PreparedRun" (PVar "request") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "request") (EApp (EVar "preparedRequests") (EVar "rest"))))
(DFunDef false "preparedRequests" ((PCons PWild (PVar "rest"))) (EApp (EVar "preparedRequests") (EVar "rest")))
(DTypeSig false "preparedResults" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "preparedResults" ((PList)) (EListLit))
(DFunDef false "preparedResults" ((PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest"))) (EBinOp "::" (EVar "result") (EApp (EVar "preparedResults") (EVar "rest"))))
(DFunDef false "preparedResults" ((PCons PWild (PVar "rest"))) (EApp (EVar "preparedResults") (EVar "rest")))
(DTypeSig false "mergeNativePreparedRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyCon "PropResult"))))))
(DFunDef false "mergeNativePreparedRows" (PWild (PList) (PList)) (EListLit))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PList) (PCons PWild PWild)) (EListLit (EApp (EVar "unexpectedNativeProtocolResult") (EVar "engine"))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest")) (PVar "native")) (EBinOp "::" (EApp (EApp (EVar "propResultForEngine") (EVar "engine")) (EVar "result")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EVar "native"))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedRun" (PVar "request") PWild PWild) (PVar "rest")) (PList)) (EBinOp "::" (EApp (EApp (EVar "nativeProtocolResult") (EVar "engine")) (EVar "request")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EListLit))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedRun" PWild PWild PWild) (PVar "rest")) (PCons (PVar "native") (PVar "nativeRest"))) (EBinOp "::" (EVar "native") (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EVar "nativeRest"))))
(DTypeSig false "preparedPlanError" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyCon "PropRequest") (TyCon "PreparedPropRequest")))))
(DFunDef false "preparedPlanError" ((PVar "engine") (PVar "err") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases"))))
(DTypeSig false "rejectPreparedHelpers" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectPreparedHelpers" ((PVar "env") (PVar "engine") (PVar "rejected") (PVar "requests")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "row" (PCon "PreparedResult" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PAs "row" (PCon "PreparedRun" (PVar "request") PWild (PVar "plans"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "plansHaveNoRejectedCarrier") (EVar "env")) (EVar "rejected")) (EVar "plans")) (EBinOp "::" (EVar "row") (EVar "next")) (EBinOp "::" (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EVar "helperCapabilityResult") (EVar "env")) (EVar "engine")) (EVar "request")) (EVar "rejected")) (EVar "plans"))) (EVar "next")))))))) (EApp (EVar "go") (EVar "requests"))))
(DTypeSig false "rejectPreparedProtocolCustom" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectPreparedProtocolCustom" ((PVar "env") (PVar "engine") (PVar "message") (PVar "requests")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "row" (PCon "PreparedResult" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PAs "row" (PCon "PreparedRun" (PVar "request") PWild (PVar "plans"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans")) (arm (PList) () (EBinOp "::" (EVar "row") (EVar "next"))) (arm PWild () (EBinOp "::" (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EVar "helperProtocolResult") (EVar "engine")) (EVar "message")) (EVar "request"))) (EVar "next"))))))))) (EApp (EVar "go") (EVar "requests"))))
(DTypeSig false "helperProtocolResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyCon "PropResult")))))
(DFunDef false "helperProtocolResult" ((PVar "engine") (PVar "message") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EVar "message")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "helperCapabilityResult" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "PropResult")))))))
(DFunDef false "helperCapabilityResult" ((PVar "env") (PVar "engine") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PVar "rejected") (PVar "plans")) (EMatch (EApp (EApp (EVar "firstRejectedCarrier") (EVar "rejected")) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans"))) (arm (PCon "Some" (PCon "CustomPlan" PWild (PVar "carrier") (PVar "word"))) () (EBlock (DoLet false false (PVar "detail") (EApp (EApp (EVar "optionOr") (ELit (LString "typed helper could not be elaborated"))) (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "rejected")))) (DoLet false false (PVar "err") (EApp (EApp (EApp (EApp (EApp (EVar "PlanError") (EVar "name")) (ELit (LString "$property-helper"))) (EVar "carrier")) (EVar "PEUnusableArbitrary")) (EVar "detail"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (ELit (LString "property helper rejection lost its carrier"))) (EVar "seed")) (EVar "cases")))))
(DTypeSig false "firstRejectedCarrier" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CustomPlan")) (TyApp (TyCon "Option") (TyCon "CustomPlan")))))
(DFunDef false "firstRejectedCarrier" (PWild (PList)) (EVar "None"))
(DFunDef false "firstRejectedCarrier" ((PVar "rejected") (PCons (PAs "custom" (PCon "CustomPlan" PWild PWild (PVar "word"))) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "rejected")) (EApp (EVar "Some") (EVar "custom")) (EIf (EVar "otherwise") (EApp (EApp (EVar "firstRejectedCarrier") (EVar "rejected")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nativeProtocolResult" (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyCon "PropResult"))))
(DFunDef false "nativeProtocolResult" ((PVar "engine") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner returned no selected result")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "unexpectedNativeProtocolResult" (TyFun (TyCon "String") (TyCon "PropResult")))
(DFunDef false "unexpectedNativeProtocolResult" ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner>")))) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner returned an unexpected selected result")))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "propResultForEngine" (TyFun (TyCon "String") (TyFun (TyCon "PropResult") (TyCon "PropResult"))))
(DFunDef false "propResultForEngine" ((PVar "engine") (PCon "PropResult" PWild (PVar "name") (PVar "status") (PVar "kind") (PVar "detail") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "status")) (EVar "kind")) (EVar "detail")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "planModules" (TyFun (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyCon "PlanModule"))))
(DFunDef false "planModules" ((PVar "trees")) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (ELit (LString "core"))) (EFieldAccess (EFieldAccess (EVar "trees") "written") "core")) (EFieldAccess (EVar "trees") "core")) (EApp (EApp (EVar "planModulesGo") (EFieldAccess (EFieldAccess (EVar "trees") "written") "modules")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "planModulesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "PlanModule")))))
(DFunDef false "planModulesGo" ((PList) (PList)) (EListLit))
(DFunDef false "planModulesGo" ((PCons (PTuple (PVar "_rawId") (PVar "rawDecls")) (PVar "rawRest")) (PCons (PTuple (PVar "runtimeId") (PVar "runtimeDecls")) (PVar "runtimeRest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (EVar "runtimeId")) (EVar "rawDecls")) (EVar "runtimeDecls")) (EApp (EApp (EVar "planModulesGo") (EVar "rawRest")) (EVar "runtimeRest"))))
(DFunDef false "planModulesGo" (PWild PWild) (EListLit))
(DTypeSig false "rootPlanModuleId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rootPlanModuleId" ((PList) (PVar "fallback")) (EVar "fallback"))
(DFunDef false "rootPlanModuleId" ((PList (PTuple (PVar "moduleId") PWild)) PWild) (EVar "moduleId"))
(DFunDef false "rootPlanModuleId" ((PCons PWild (PVar "rest")) (PVar "fallback")) (EApp (EApp (EVar "rootPlanModuleId") (EVar "rest")) (EVar "fallback")))
(DTypeSig false "propRequestsFor" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyApp (TyCon "List") (TyCon "PropRequest")))))))
(DFunDef false "propRequestsFor" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EVar "pins")) (EApp (EVar "engineName") (EVar "engine"))) (EApp (EVar "propSeedValue") (ELit LUnit))) (EFieldAccess (EVar "options") "cases")) (EApp (EApp (EVar "filterPropsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "filterProps") (EFieldAccess (EVar "target") "decls")))))
(DTypeSig false "propRequestsForGo" (TyFun (TyCon "TargetPins") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "PropRequest"))))))))
(DFunDef false "propRequestsForGo" ((PVar "pins") (PVar "engine") (PVar "seed") (PVar "cases") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "request") (EMatch (EApp (EApp (EApp (EApp (EVar "targetPin") (EVar "pins")) (EVar "PropPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EApp (EApp (EVar "pinSeedOr") (EVar "seed")) (EVar "pin"))) (EApp (EApp (EVar "pinCasesOr") (EVar "cases")) (EVar "pin")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))))) (DoExpr (EBinOp "::" (EVar "request") (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "pinSeedOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinSeedOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinSeed")))
(DTypeSig false "pinCasesOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinCasesOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinCases")))
(DTypeSig false "testDeclsReportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "testDeclsReportPinned" ((PVar "options") (PVar "target") (PVar "pins") (PVar "rows")) (ELetGroup ((lgb "rowsOf" (clause ((PVar "engine")) (EApp (EApp (EMethodRef "map") (EApp (EVar "tagWithEngine") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportOn") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "rows")))))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "runsTests") (EVar "options")) (EVar "target"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "flatMap") (EVar "rowsOf")) (EFieldAccess (EVar "options") "engines")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tagWithEngine" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")) (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "tagWithEngine" ((PVar "e") (PTuple (PVar "name") (PVar "line") (PVar "result"))) (ETuple (EVar "e") (EVar "name") (EVar "line") (EVar "result")))
(DTypeSig false "testDeclsReportOn" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))))))
(DFunDef false "testDeclsReportOn" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "rows")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerTestRows") (EFieldAccess (EVar "rows") "worker"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledTestsReport") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "backend")) (EFieldAccess (EVar "rows") "merged")))))
(DTypeSig false "compiledTestsReport" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))
(DFunDef false "compiledTestsReport" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "backend") (PVar "merged")) (EBlock (DoLet false false (PVar "tests") (EApp (EApp (EVar "filterTestsByName") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source")))) (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "merged")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild PWild (PVar "ordinary") (PVar "pinned"))) () (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "pins")) (EVar "tests")) (EVar "ordinary")) (EVar "pinned"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "ordinary") (PVar "pinned")) (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "pins")) (EVar "tests"))) (DoLet false false (PVar "ordinaryResults") (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EVar "ordinary"))) (DoLet false false (PVar "pinnedResults") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EListLit (EVar "t"))))) (EVar "pinned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "pins")) (EVar "tests")) (EVar "ordinaryResults")) (EVar "pinnedResults")))))))))
(DTypeSig false "notExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")) (TyCon "Bool")))))
(DFunDef false "notExpectedNativeError" ((PVar "engine") (PVar "pins") (PTuple (PVar "name") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "pins")) (EVar "name"))))
(DTypeSig false "isExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isExpectedNativeError" ((PVar "engine") (PVar "pins") (PVar "name")) (EMatch (EApp (EApp (EApp (EApp (EVar "targetPin") (EVar "pins")) (EVar "TestPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EMatch (EFieldAccess (EVar "pin") "pinExpected") (arm (PCon "Some" (PCon "ExpectError" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "nativeTestArms" (TyFun (TyCon "Engine") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))
(DFunDef false "nativeTestArms" ((PVar "engine") (PVar "pins") (PVar "tests")) (ETuple (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "notExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "pins"))) (EVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EApp (EApp (EVar "isExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "pins")) (EApp (EVar "fst3") (EVar "t"))))) (EVar "tests"))))
(DTypeSig false "nativeTestsWithPinnedErrors" (TyFun (TyCon "String") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "ExResult")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))
(DFunDef false "nativeTestsWithPinnedErrors" ((PVar "engine") (PVar "pins") (PVar "xs0") (PVar "ordinary0") (PVar "pinned0")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild) (EListLit)) (clause ((PCons (PTuple (PVar "name") (PVar "line") PWild) (PVar "rest")) (PVar "ordinary") (PVar "pinned")) (EIf (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "pins")) (EVar "name")) (EMatch (EVar "pinned") (arm (PCons (PList (PVar "result")) (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PCons PWild (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinary")) (EListLit))))) (EMatch (EVar "ordinary") (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EListLit)) (EVar "pinned")))) (arm (PCons (PVar "result") (PVar "ordinaryRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "ordinaryRest")) (EVar "pinned"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "ordinary0")) (EVar "pinned0"))))
(DTypeSig false "noSelectedResult" (TyFun (TyCon "String") (TyCon "ExResult")))
(DFunDef false "noSelectedResult" ((PVar "engine")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " test runner returned no selected result")))))
(DTypeSig true "testHelpText" (TyCon "String"))
(DFunDef false "testHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka test — Run doctests + property tests\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka test [--native | --engines eval,native,wasm,vm] [--json | --quiet]\n")) (ELit (LString "              [--filter <substring>] [--seed <n>] [--cases <n>]\n")) (ELit (LString "              [--policy <file>] [file.mdk | dir]\n")) (ELit (LString "\n")) (ELit (LString "  --native            run doctests, properties and `test \"…\"` decls through a\n")) (ELit (LString "                      compiled native binary (the default; shorthand\n")) (ELit (LString "                      for --engines native)\n")) (ELit (LString "  --engines e1,e2,...  run the listed engine set (known: eval, native,\n")) (ELit (LString "                      wasm, vm); all selected engines must pass. `eval`\n")) (ELit (LString "                      walks the tree and `vm` executes bytecode. `wasm` builds for\n")) (ELit (LString "                      wasmgc/node and runs it under node; property tests\n")) (ELit (LString "                      follow this selection\n")) (ELit (LString "  --json               emit a {\"file\":...,\"engine\":...,\"doctests\":...,\n")) (ELit (LString "                      \"properties\":...,\"tests\":...,\"summary\":...} JSON\n")) (ELit (LString "                      object instead of human text (single file.mdk target\n")) (ELit (LString "                      only; agrees with the human report's pass/fail counts\n")) (ELit (LString "                      on all three phases)\n")) (ELit (LString "  --quiet              print only what is not a plain pass: a passing doctest,\n")) (ELit (LString "                      property or `test \"…\"` prints no line, and neither does\n")) (ELit (LString "                      the `running doctests in <file>` header or a test's\n")) (ELit (LString "                      `running` line. A failure keeps its verdict line, its\n")) (ELit (LString "                      detail and its seed; summary\n")) (ELit (LString "                      lines, refusals and the exit code do not change, on\n")) (ELit (LString "                      every engine. Cannot be combined with --json\n")) (ELit (LString "  --filter <substring> restrict to doctests/`test \"…\"`/`prop \"…\"` whose\n")) (ELit (LString "                      name (or, for a doctest, input expression) contains\n")) (ELit (LString "                      <substring>\n")) (ELit (LString "  --seed <n>           seed the property-test RNG (printed on every prop\n")) (ELit (LString "                      failure so the counterexample is replayable); never\n")) (ELit (LString "                      affects a program under test's own random draws\n")) (ELit (LString "  --cases <n>           run each property with <n> generated cases\n")) (ELit (LString "                      instead of the default 100\n")) (ELit (LString "  --policy <file>      hold the run to the policy in <file>, the file\n")) (ELit (LString "                      `medaka run --policy` reads. Needs `--engines vm`: only\n")) (ELit (LString "                      the VM starts a program under a policy. Without one, a\n")) (ELit (LString "                      test that starts a subprocess is refused on the VM;\n")) (ELit (LString "                      under a policy that grants `Exec` it runs. The report\n")) (ELit (LString "                      is written to standard output and each test is marked\n")) (ELit (LString "                      on standard error, so `Stdout` and `Stderr` are granted\n")) (ELit (LString "                      besides what the file grants\n")) (ELit (LString "\n")) (ELit (LString "  --eval-worker         internal evaluator worker, invoked by the test runner\n")) (ELit (LString "\n")) (ELit (LString "Random draws in the program under test use one seed per run: MEDAKA_SEED\n")) (ELit (LString "when set, else OS entropy. A run whose tests failed prints `seed: N (rerun with\n")) (ELit (LString "MEDAKA_SEED=N)` after the summary; a failing --json run adds a top-level\n")) (ELit (LString "`seed` member instead and keeps stderr empty. An abort under the eval\n")) (ELit (LString "engine (a runtime error, a stack overflow, running out of memory) ends the\n")) (ELit (LString "run with no summary: a single-file run prints the seed line on stderr after\n")) (ELit (LString "the error, a directory or project run prints it once on stdout, and under\n")) (ELit (LString "--json the run --json error envelope goes to stderr with a top-level `seed`\n")) (ELit (LString "(nothing on stdout).\n")) (ELit (LString "\n")) (ELit (LString "--native and --engines are mutually exclusive. With neither, the default\n")) (ELit (LString "is the native backend alone.\n")) (ELit (LString "\n")) (ELit (LString "--engines wasm needs MEDAKA_WASM_EMITTER set to a wasm emitter (build one\n")) (ELit (LString "with `sh test/wasm/build_wasm_oracle.sh`), wasm-tools and node on PATH, and\n")) (ELit (LString "<root>/test/wasm/run.js, where <root> is MEDAKA_ROOT, else the directory of\n")) (ELit (LString "the medaka binary. A missing piece is reported once per file, before\n")) (ELit (LString "anything is built, and that file fails.\n")) (ELit (LString "\n")) (ELit (LString "With no target, tests the project containing the current directory: the\n")) (ELit (LString "nearest directory at or above it with a medaka.toml, walked like a dir\n")) (ELit (LString "target. Outside any project, pass a file.mdk or dir target.\n")))))
(DTypeSig true "testArgSpec" (TyCon "ArgSpec"))
(DFunDef false "testArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "test"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--native")))) (ELit (LString "shorthand for --engines native"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "print failures and summaries only"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--engines")))) (ELit (LString "eval,native,wasm,vm"))) (ELit (LString "engines to run each example under"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--filter")))) (ELit (LString "SUBSTRING"))) (ELit (LString "run only matching examples"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--seed")))) (ELit (LString "N"))) (ELit (LString "seed the property RNG"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--cases")))) (ELit (LString "N"))) (ELit (LString "property cases per test"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "policy the vm engine's run is held to"))) (EApp (EVar "internal") (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--eval-worker")))) (ELit (LString "INTERNAL: run the isolated interpreter worker"))))))))
(DTypeSig true "parseTestIntFlag" (TyFun (TyCon "String") (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "parseTestIntFlag" ((PVar "nm") (PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (EVar "nm")) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "s")) () (EMatch (EApp (EVar "Int.parse") (EVar "s")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "n")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "nm"))) (ELit (LString " requires an integer value, got `"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "`")))))))))
(DTypeSig true "parseTestCasesFlag" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseTestCasesFlag" ((PVar "a")) (EMatch (EApp (EApp (EVar "parseTestIntFlag") (ELit (LString "--cases"))) (EVar "a")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--cases requires a positive integer, got ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "n")))))))
(DTypeSig true "parseTestEngines" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseTestEngines" ((PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flagValue") (ELit (LString "--engines"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--native"))) (EVar "a"))) (arm (PTuple (PCon "Some" PWild) (PCon "True")) () (EApp (EVar "Err") (ELit (LString "--native and --engines are mutually exclusive; --native is shorthand for --engines native")))) (arm (PTuple (PCon "Some" (PVar "spec")) (PCon "False")) () (EApp (EVar "parseEngineList") (EVar "spec"))) (arm (PTuple (PCon "None") (PCon "True")) () (EApp (EVar "Ok") (EListLit (EVar "EngNative")))) (arm (PTuple (PCon "None") (PCon "False")) () (EApp (EVar "Ok") (EListLit (EVar "EngNative"))))))
(DTypeSig true "adoptTestPolicy" (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "adoptTestPolicy" ((PVar "a") (PVar "engines")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--policy"))) (EVar "a")) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "path")) () (EIf (EApp (EVar "not") (EApp (EVar "onlyVm") (EVar "engines"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--policy holds a run on the vm engine only, and this run's engines are ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "engineName")) (EVar "engines"))))) (ELit (LString "; pass `--engines vm` with it")))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the policy ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "readPolicy") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the policy ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testPolicyRef")) (EApp (EVar "Some") (EVar "path")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit))))))))))))
(DTypeSig false "onlyVm" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "onlyVm" ((PList (PCon "EngVm"))) (EVar "True"))
(DFunDef false "onlyVm" (PWild) (EVar "False"))
(DTypeSig true "parseTestQuiet" (TyFun (TyCon "Args") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Report"))))
(DFunDef false "parseTestQuiet" ((PVar "a")) (EMatch (ETuple (EApp (EApp (EVar "flag") (ELit (LString "--quiet"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (arm (PTuple (PCon "True") (PCon "True")) () (EApp (EVar "Err") (ELit (LString "--quiet and --json do not combine; --json already prints no per-test lines")))) (arm (PTuple (PCon "True") (PCon "False")) () (EApp (EVar "Ok") (EVar "OmitPlainPasses"))) (arm (PTuple (PCon "False") PWild) () (EApp (EVar "Ok") (EVar "EveryRow")))))
(DTypeSig false "parseEngineList" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseEngineList" ((PVar "spec")) (EBlock (DoLet false false (PVar "names") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString ","))) (EVar "spec")) (EApp (EMethodRef "map") (EVar "trimAscii"))) (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "")))))) (EVar "unique"))) (DoExpr (EMatch (EVar "names") (arm (PList) () (EApp (EVar "Err") (ELit (LString "--engines requires at least one of: eval, native, wasm, vm")))) (arm PWild () (EApp (EVar "parseEngineNames") (EVar "names")))))))
(DTypeSig false "parseEngineNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "parseEngineNames" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "parseEngineNames" ((PCons (PVar "n") (PVar "rest"))) (EMatch (EApp (EVar "engineOfName") (EVar "n")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown engine `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` (known: eval, native, wasm, vm)"))))) (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "e") (EVar "$sec$s")))) (EApp (EVar "parseEngineNames") (EVar "rest"))))))
(DTypeSig false "engineOfName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Engine"))))
(DFunDef false "engineOfName" ((PLit (LString "eval"))) (EApp (EVar "Some") (EVar "EngInterp")))
(DFunDef false "engineOfName" ((PLit (LString "native"))) (EApp (EVar "Some") (EVar "EngNative")))
(DFunDef false "engineOfName" ((PLit (LString "wasm"))) (EApp (EVar "Some") (EVar "EngWasm")))
(DFunDef false "engineOfName" ((PLit (LString "vm"))) (EApp (EVar "Some") (EVar "EngVm")))
(DFunDef false "engineOfName" (PWild) (EVar "None"))
(DTypeSig true "initTestSeed" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "initTestSeed" (PWild) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED"))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "Int.parse") (EVar "text")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EApp (EVar "adoptTestSeed") (EVar "n")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_SEED must be a decimal integer, got ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString ""))))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "adoptTestSeed") (EApp (EVar "entropySeed") (EApp (EVar "osEntropyBytes") (ELit (LInt 8)))))))))
(DTypeSig false "entropySeed" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "entropySeed" ((PVar "bytes")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EVar "b")))) (ELit (LInt 0))) (EApp (EApp (EVar "take") (ELit (LInt 7))) (EApp (EMethodRef "toList") (EVar "bytes")))))
(DTypeSig false "adoptTestSeed" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "adoptTestSeed" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "testSeedRef")) (EApp (EVar "Some") (EVar "n")))) (DoExpr (EApp (EVar "seedRunRng") (EVar "n")))))
(DTypeSig false "testSeedLine" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "testSeedLine" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " (rerun with MEDAKA_SEED="))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ")"))))
(DTypeSig false "armAbortReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Unit")))
(DFunDef false "armAbortReport" ((PVar "engines")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) ((GBool (EApp (EVar "hasInterpEngine") (EVar "engines")))) (EIf (EUnOp "!" (EVar "runJsonMode")) (EApp (EApp (EVar "setAbortReport") (ELit (LString ""))) (EApp (EVar "abortEnvelopeTemplate") (ELit LUnit))) (EApp (EApp (EVar "setAbortReport") (EApp (EVar "testSeedLine") (EVar "n"))) (ELit (LString ""))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "abortEnvelopeTemplate" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "abortEnvelopeTemplate" (PWild) (EBlock (DoLet false false (PVar "diag") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EPanic")) (ELit (LString "\u{02}"))) (EVar "None"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "cjAllToJsonWith") (EApp (EVar "abortEnvelopeFields") (ELit LUnit))) (EListLit (ETuple (EUnOp "!" (EVar "currentEvalFile")) (ELit (LString "")) (EListLit (EVar "diag"))))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"code\":\"E-PANIC\""))) (ELit (LString "\"code\":\"\u{01}\"")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\"message\":\"\\u0002\""))) (ELit (LString "\"message\":\"\u{02}\"")))))))
(DTypeSig true "printTestSeedLine" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printTestSeedLine" (PWild) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "putStrLn") (EApp (EVar "testSeedLine") (EVar "n")))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "seedHintUnless" (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "seedHintUnless" ((PVar "ok")) (EIf (EVar "ok") (EVar "True") (EBlock (DoExpr (EApp (EVar "printTestSeedLine") (ELit LUnit))) (DoExpr (EVar "False")))))
(DTypeSig false "dropSeedLine" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))
(DFunDef false "dropSeedLine" ((PVar "out")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" (PVar "n")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EApp (EVar "testSeedLine") (EVar "n")) (ELit (LString "\n")))) (ELit (LString ""))) (EVar "out"))) (DoExpr (ETuple (EVar "shown") (EBinOp "/=" (EVar "shown") (EVar "out")))))) (arm (PCon "None") () (ETuple (EVar "out") (EVar "False")))))
(DTypeSig true "runTestOne" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runTestOne" ((PVar "options") (PVar "report") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTest") (EVar "options")) (EVar "report")) (EVar "rtPath")) (EVar "corePath")) (EVar "target")) (EVar "roots"))) (DoExpr (EIf (EApp (EVar "not") (EVar "ok")) (EApp (EVar "stageExit") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EVar "putStrLn") (EApp (EVar "walkAckLine") (EVar "target"))) (ELit LUnit))))))
(DTypeSig false "cliAllDoctestRunsOk" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Bool")))
(DFunDef false "cliAllDoctestRunsOk" ((PList)) (EVar "True"))
(DFunDef false "cliAllDoctestRunsOk" ((PCons (PTuple PWild (PVar "run")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "run")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "run")) (ELit (LInt 0)))) (EApp (EVar "cliAllDoctestRunsOk") (EVar "rest"))))
(DTypeSig false "cliMergedDoctestRun" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "RunResult")))
(DFunDef false "cliMergedDoctestRun" ((PVar "runs")) (ELetGroup ((lgb "addRun" (clause ((PCon "RunResult" (PVar "t") (PVar "p") (PVar "f") (PVar "e") (PVar "d")) (PTuple PWild (PCon "RunResult" (PVar "t2") (PVar "p2") (PVar "f2") (PVar "e2") (PVar "d2")))) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (EBinOp "+" (EVar "t") (EVar "t2"))) (EBinOp "+" (EVar "p") (EVar "p2"))) (EBinOp "+" (EVar "f") (EVar "f2"))) (EBinOp "+" (EVar "e") (EVar "e2"))) (EBinOp "++" (EVar "d") (EVar "d2")))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "addRun")) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))) (EVar "runs"))))
(DTypeSig false "cliExampleJson" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json"))))
(DFunDef false "cliExampleJson" ((PVar "engine") (PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EApp (EVar "exampleLine") (EVar "ex")))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex")))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "engineName") (EVar "engine"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "cliDoctestsJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Json")))
(DFunDef false "cliDoctestsJson" ((PVar "runs")) (EBlock (DoLet false false (PVar "run") (EApp (EVar "cliMergedDoctestRun") (EVar "runs"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EDictApp "flatMap") (EVar "cliEngineExamplesJson")) (EVar "runs")))))))))
(DTypeSig false "cliEngineExamplesJson" (TyFun (TyTuple (TyCon "Engine") (TyCon "RunResult")) (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "cliEngineExamplesJson" ((PTuple (PVar "engine") (PVar "run"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "cliExampleJson") (EVar "engine"))) (EApp (EVar "runDetails") (EVar "run"))))
(DTypeSig false "cliTypeErrorField" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypeErrorField" ((PCon "Err" (PVar "err"))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EVar "renderTestReportError") (EVar "err"))))))
(DFunDef false "cliTypeErrorField" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig false "cliTypecheckSkippedField" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypecheckSkippedField" ((PCon "False")) (EListLit))
(DFunDef false "cliTypecheckSkippedField" ((PCon "True")) (EListLit (ETuple (ELit (LString "typecheckSkipped")) (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "cliDoctestRunEngineNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "Engine"))))
(DFunDef false "cliDoctestRunEngineNames" ((PList)) (EListLit))
(DFunDef false "cliDoctestRunEngineNames" ((PCons (PTuple (PVar "e") PWild) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "cliDoctestRunEngineNames") (EVar "rest"))))
(DTypeSig false "cliPrimaryEngineName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "cliPrimaryEngineName" ((PList)) (ELit (LString "unknown")))
(DFunDef false "cliPrimaryEngineName" ((PCons (PVar "e") PWild)) (EApp (EVar "engineName") (EVar "e")))
(DTypeSig true "cliGradedTestReportOk" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Bool")))
(DFunDef false "cliGradedTestReportOk" ((PCon "Err" PWild)) (EVar "False"))
(DFunDef false "cliGradedTestReportOk" ((PCon "Ok" (PVar "graded"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "cliAllDoctestRunsOk") (EFieldAccess (EVar "graded") "doctests")) (EApp (EVar "allGradedPropsPass") (EFieldAccess (EVar "graded") "props"))) (EApp (EVar "allGradedTestsPass") (EFieldAccess (EVar "graded") "tests"))))
(DTypeSig false "allGradedPropsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Bool")))
(DFunDef false "allGradedPropsPass" ((PList)) (EVar "True"))
(DFunDef false "allGradedPropsPass" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "row")) (EApp (EVar "allGradedPropsPass") (EVar "rest"))))
(DTypeSig false "allGradedTestsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool")))
(DFunDef false "allGradedTestsPass" ((PList)) (EVar "True"))
(DFunDef false "allGradedTestsPass" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedTestPassed") (EVar "row")) (EApp (EVar "allGradedTestsPass") (EVar "rest"))))
(DTypeSig false "cliGradedPropJson" (TyFun (TyCon "GradedProp") (TyCon "Json")))
(DFunDef false "cliGradedPropJson" ((PVar "row")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "raw")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "raw")))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "raw")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "raw")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "raw")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "raw"))))) (EApp (EVar "cliIssueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "cliPinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
(DTypeSig false "cliGradedTestJson" (TyFun (TyCon "GradedTest") (TyCon "Json")))
(DFunDef false "cliGradedTestJson" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "engine") (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EVar "engine"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedTestStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedTestRawStatus") (EVar "row"))))) (EApp (EVar "cliRawTestOperands") (EVar "raw"))) (EApp (EVar "cliIssueField") (EApp (EVar "gradedTestIssue") (EVar "row")))) (EApp (EVar "cliPinField") (EApp (EVar "gradedTestPinDetail") (EVar "row"))))))))
(DTypeSig false "cliRawTestOperands" (TyFun (TyCon "ExResult") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliRawTestOperands" ((PCon "Pass" (PVar "expected") (PVar "actual"))) (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))))
(DFunDef false "cliRawTestOperands" ((PCon "Fail" (PVar "detail") (PVar "expected") (PVar "actual"))) (EBinOp "++" (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail")))))))
(DFunDef false "cliRawTestOperands" ((PCon "Errored" (PVar "detail"))) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "cliIssueField" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliIssueField" ((PCon "None")) (EListLit))
(DFunDef false "cliIssueField" ((PCon "Some" (PVar "issue"))) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "issue")))))
(DTypeSig false "cliPinField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliPinField" ((PCon "None")) (EListLit))
(DFunDef false "cliPinField" ((PCon "Some" (PVar "detail"))) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "cliCountPassedGradedProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "cliCountPassedGradedProps" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountPassedGradedProps" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "+" (EIf (EBinOp "&&" (EApp (EVar "propResultPassed") (EApp (EVar "gradedPropRaw") (EVar "row"))) (EApp (EVar "gradedPropPassed") (EVar "row"))) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "cliCountPassedGradedProps") (EVar "rest"))))
(DTypeSig false "cliCountFailedGradedProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "cliCountFailedGradedProps" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountFailedGradedProps" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "+" (EIf (EApp (EVar "gradedPropPassed") (EVar "row")) (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "cliCountFailedGradedProps") (EVar "rest"))))
(DTypeSig false "cliCountPassedGradedTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "cliCountPassedGradedTests" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountPassedGradedTests" ((PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoExpr (EBinOp "+" (EIf (EBinOp "&&" (EApp (EVar "rawTestPassed") (EVar "raw")) (EApp (EVar "gradedTestPassed") (EVar "row"))) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "cliCountPassedGradedTests") (EVar "rest"))))))
(DTypeSig false "rawTestPassed" (TyFun (TyCon "ExResult") (TyCon "Bool")))
(DFunDef false "rawTestPassed" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "rawTestPassed" (PWild) (EVar "False"))
(DTypeSig false "cliCountFailedGradedTests" (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Int")))
(DFunDef false "cliCountFailedGradedTests" ((PList)) (ELit (LInt 0)))
(DFunDef false "cliCountFailedGradedTests" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "+" (EIf (EApp (EVar "gradedTestPassed") (EVar "row")) (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "cliCountFailedGradedTests") (EVar "rest"))))
(DTypeSig true "cliGradedTestReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Json")))))
(DFunDef false "cliGradedTestReportJson" ((PVar "path") (PVar "engines") (PVar "outcome")) (EBlock (DoLet false false (PRec "GradedReport" ((rf "doctests" None) (rf "props" None) (rf "tests" None) (rf "typecheckSkipped" None)) false) (EApp (EVar "gradedRows") (EVar "outcome"))) (DoLet false false (PVar "runEngines") (EIf (EApp (EVar "isOk") (EVar "outcome")) (EApp (EVar "cliDoctestRunEngineNames") (EVar "doctests")) (EVar "engines"))) (DoLet false false (PVar "known") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests")))) (DoLet false false (PVar "merged") (EApp (EVar "cliMergedDoctestRun") (EVar "doctests"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "runEngines"))))) (EApp (EVar "cliTypeErrorField") (EVar "outcome"))) (EApp (EVar "cliTypecheckSkippedField") (EVar "typecheckSkipped"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "cliDoctestsJson") (EVar "doctests"))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "cliGradedPropJson")) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "cliGradedTestJson")) (EVar "tests")))) (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "merged")) (EApp (EVar "cliCountPassedGradedProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EVar "merged")) (EApp (EVar "runErrors") (EVar "merged"))) (EApp (EVar "cliCountFailedGradedProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EVar "known"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "cliGradedTestReportOk") (EVar "outcome")))))))))))))
(DTypeSig true "cliSeedOnFailure" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json")))))
(DFunDef false "cliSeedOnFailure" ((PVar "outcome") (PVar "report")) (EMatch (ETuple (EVar "outcome") (EVar "report") (EUnOp "!" (EVar "testSeedRef"))) (arm (PTuple (PCon "Ok" PWild) (PCon "JObject" (PVar "pairs")) (PCon "Some" (PVar "n"))) ((GBool (EApp (EVar "not") (EApp (EVar "cliGradedTestReportOk") (EVar "outcome"))))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "pairs")) (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))))) (arm PWild () (EVar "report"))))
(DTypeSig true "checkTestMdkRoster" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "checkTestMdkRoster" ((PVar "root") (PVar "targets") (PVar "files")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EListLit (ELit (LString "ls-files")) (ELit (LString "--full-name")) (ELit (LString "--"))) (EVar "targets"))) (arm (PCon "Err" PWild) () (EVar "True")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "tracked") (EApp (EApp (EVar "filterList") (EApp (EVar "endsWith") (EVar "testFileSuffix"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "out"))))) (DoLet false false (PVar "relFiles") (EApp (EApp (EMethodRef "map") (EApp (EVar "stripRootPrefix") (EVar "root"))) (EVar "files"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "t")) (EVar "relFiles"))))) (EVar "tracked"))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EVar "True")) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: git-tracked but not discovered: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "missing")))) (ELit (LString ""))))) (DoExpr (EVar "False")))))))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EVar "True"))))
(DTypeSig false "stripRootPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "stripRootPrefix" ((PVar "root") (PVar "p")) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "p")) (EVar "p")))))
(DTypeSig false "testChildArgs" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "testChildArgs" ((PVar "options") (PVar "report") (PVar "seedOpt") (PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "test")) (EVar "f") (ELit (LString "--engines")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "engineName")) (EFieldAccess (EVar "options") "engines"))) (ELit (LString "--cases")) (EApp (EVar "intToString") (EFieldAccess (EVar "options") "cases"))) (EMatch (EVar "report") (arm (PCon "EveryRow") () (EListLit)) (arm (PCon "OmitPlainPasses") () (EListLit (ELit (LString "--quiet")))))) (EMatch (EFieldAccess (EVar "options") "filter") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--filter")) (EVar "s"))) (arm (PCon "None") () (EListLit)))) (EMatch (EVar "seedOpt") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--seed")) (EApp (EVar "intToString") (EVar "s")))) (arm (PCon "None") () (EListLit)))) (EApp (EVar "policyFlagArgs") (ELit LUnit))))
(DTypeSig true "testFilesGo" (TyFun (TyCon "TestOptions") (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "WalkOutcome"))))))))
(DFunDef false "testFilesGo" ((PVar "options") (PVar "report") (PVar "stdlibDir") (PVar "seedOpt") (PVar "files")) (EBlock (DoLet false false (PVar "medaka") (EApp (EVar "executablePath") (ELit LUnit))) (DoLet false false (PVar "childArgvs") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "testChildArgs") (EVar "options")) (EVar "report")) (EVar "seedOpt"))) (EVar "files"))) (DoLet false false (PVar "jobs") (EApp (EVar "testJobs") (ELit LUnit))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-group"))) (ELit (LString "build"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openGroupWalk") (EVar "medaka")) (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "options") "filter")) (EVar "stdlibDir")) (EVar "jobs")) (EVar "files"))))) (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "childJobsPrefix") (EApp (EApp (EMethodRef "min") (EVar "jobs")) (EApp (EMethodRef "length") (EVar "files")))) (EVar "jobs")) (EApp (EApp (EVar "childGcMarkersPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_MARKERS"))) (ELit (LString "")))) (EVar "jobs"))) (EApp (EVar "groupWalkEnv") (EVar "groups")))) (DoLet false false (PVar "argvs") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "f") (PVar "argv")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "seedAssignments") (ELit LUnit)) (EVar "prefix")) (EApp (EVar "childAckPrefix") (EVar "f"))) (EListLit (EVar "medaka"))) (EVar "argv")))) (EVar "files")) (EVar "childArgvs"))) (DoLet false false (PVar "walk") (EIf (EBinOp "<=" (EVar "jobs") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (ELit (LString "env"))) (EVar "files")) (EVar "argvs")) (EVar "nothingWalked")) (EApp (EApp (EApp (EVar "testFilesReport") (EVar "files")) (EApp (EApp (EApp (EVar "runCommandBatch") (ELit (LString "env"))) (EVar "jobs")) (EVar "argvs"))) (EVar "nothingWalked")))) (DoExpr (EApp (EVar "closeGroupWalk") (EVar "groups"))) (DoExpr (ERecordUpdate (EVar "walk") ((fa "walkFailed" (EBinOp "||" (EFieldAccess (EVar "walk") "walkFailed") (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "options") "filter")) (EApp (EVar "not") (EFieldAccess (EVar "walk") "walkNotMissed"))))))))))
(DTypeSig false "childJobsPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childJobsPrefix" ((PVar "outer") (PVar "budget")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_TEST_JOBS=")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EBinOp "/" (EVar "budget") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "outer"))))))) (ELit (LString "")))))
(DTypeSig false "childGcMarkersPrefix" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childGcMarkersPrefix" ((PVar "caller") (PVar "budget")) (EIf (EBinOp "||" (EBinOp "/=" (EVar "caller") (ELit (LString ""))) (EBinOp "<=" (EVar "budget") (ELit (LInt 1)))) (EListLit) (EListLit (ELit (LString "GC_MARKERS=1")))))
(DTypeSig false "walkAckEnv" (TyCon "String"))
(DFunDef false "walkAckEnv" () (ELit (LString "MEDAKA_TEST_WALK_ACK")))
(DTypeSig true "walkAckLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "walkAckLine" ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": ran to the end"))))
(DTypeSig true "childAckPrefix" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "childAckPrefix" ((PVar "file")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "walkAckEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))))
(DTypeSig false "dropAckLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropAckLine" ((PVar "file") (PVar "out")) (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EApp (EVar "walkAckLine") (EVar "file")) (ELit (LString "\n")))) (ELit (LString ""))) (EVar "out")))
(DData Public "WalkOutcome" () ((variant "WalkOutcome" (ConNamed (field "walkFailed" (TyCon "Bool")) (field "walkSeed" (TyCon "Bool")) (field "walkNotMissed" (TyCon "Bool"))))) ())
(DTypeSig false "nothingWalked" (TyCon "WalkOutcome"))
(DFunDef false "nothingWalked" () (ERecordCreate "WalkOutcome" ((fa "walkFailed" (EVar "False")) (fa "walkSeed" (EVar "False")) (fa "walkNotMissed" (EVar "False")))))
(DTypeSig false "walkJoin" (TyFun (TyCon "WalkOutcome") (TyFun (TyCon "WalkOutcome") (TyCon "WalkOutcome"))))
(DFunDef false "walkJoin" ((PCon "WalkOutcome" (PVar "f") (PVar "s") (PVar "n")) (PCon "WalkOutcome" (PVar "f2") (PVar "s2") (PVar "n2"))) (EApp (EApp (EApp (EVar "WalkOutcome") (EBinOp "||" (EVar "f") (EVar "f2"))) (EBinOp "||" (EVar "s") (EVar "s2"))) (EBinOp "||" (EVar "n") (EVar "n2"))))
(DTypeSig false "testFilesSerial" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome")))))))
(DFunDef false "testFilesSerial" ((PVar "medaka") (PCons (PVar "f") (PVar "rest")) (PCons (PVar "argv") (PVar "argvs")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EApp (EApp (EApp (EVar "testFilesReport") (EListLit (EVar "f"))) (EListLit (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EVar "argv")))) (EVar "nothingWalked"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (EVar "medaka")) (EVar "rest")) (EVar "argvs")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
(DFunDef false "testFilesSerial" (PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "testFilesReport" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome"))))))
(DFunDef false "testFilesReport" ((PCons (PVar "f") (PVar "rest")) (PCons (PVar "r") (PVar "results")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EMatch (EVar "r") (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ": failed to start test runner: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "True")) (EVar "False")) (EVar "True"))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "seenLine")) (EApp (EVar "dropSeedLine") (EApp (EApp (EVar "dropAckLine") (EVar "f")) (EVar "out")))) (DoExpr (EApp (EVar "putStr") (EVar "shown"))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "childDied") (EVar "f")) (EVar "code")) (EVar "out")))) (EBlock (DoExpr (EIf (EApp (EVar "perfEnabled") (ELit LUnit)) (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EApp (EVar "perfRowsOf") (EVar "err"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "False")) (EVar "seenLine")) (EVar "True")))) (EBlock (DoLet false false (PTuple (PVar "shownErr") (PVar "seenNote")) (EApp (EVar "dropSeedLine") (EVar "err"))) (DoExpr (EApp (EVar "ePutStr") (EVar "shownErr"))) (DoLet false false (PVar "missed") (EApp (EApp (EApp (EApp (EVar "childMatchedNothing") (EVar "f")) (EVar "code")) (EVar "out")) (EVar "err"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "missed")) (EApp (EApp (EApp (EVar "childDied") (EVar "f")) (EVar "code")) (EVar "out"))) (EApp (EVar "not") (EApp (EApp (EVar "childGateFailed") (EVar "f")) (EVar "err")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ": test runner died (child exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ")")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "WalkOutcome") (EApp (EVar "not") (EVar "missed"))) (EBinOp "||" (EVar "seenLine") (EVar "seenNote"))) (EApp (EVar "not") (EVar "missed"))))))))))) (DoExpr (EApp (EApp (EApp (EVar "testFilesReport") (EVar "rest")) (EVar "results")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
(DFunDef false "testFilesReport" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "perfRowsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "perfRowsOf" ((PVar "err")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "startsWith") (ELit (LString "[perf]")))) (EApp (EVar "splitNl") (EVar "err"))))
(DTypeSig false "childMatchedNothing" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "childMatchedNothing" ((PVar "file") (PVar "code") (PVar "out") (PVar "err")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "code") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "reportClosingLine") (EVar "file"))) (EApp (EVar "splitNl") (EVar "out"))))) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "filterMatchedNothingText") (EVar "file"))))) (EApp (EVar "splitNl") (EVar "err")))))
(DTypeSig false "childGateFailed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "childGateFailed" ((PVar "file") (PVar "err")) (EApp (EApp (EVar "anyList") (ELam ((PVar "l")) (EBinOp "||" (EBinOp "==" (EVar "l") (EApp (EVar "typecheckGateHead") (EVar "file"))) (EBinOp "==" (EVar "l") (EApp (EVar "nameGateHead") (EVar "file")))))) (EApp (EVar "splitNl") (EVar "err"))))
(DTypeSig false "childDied" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "childDied" ((PVar "file") (PVar "code") (PVar "out")) (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "walkAckLine") (EVar "file"))))) (EApp (EVar "splitNl") (EVar "out")))) (EIf (EVar "otherwise") (EBinOp "||" (EBinOp "/=" (EVar "code") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "reportClosingLine") (EVar "file"))) (EApp (EVar "splitNl") (EVar "out"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "reportClosingLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "reportClosingLine" ((PVar "file") (PVar "line")) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "kind")) (EApp (EApp (EVar "summaryLineFor") (EApp (EApp (EVar "summaryLead") (EVar "file")) (EVar "kind"))) (EVar "line")))) (EListLit (EVar "plainKind") (EVar "totalKind") (EVar "propertyKind"))) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "propRowLead")) (EVar "line")) (EApp (EApp (EVar "substringMatch") (EVar "propRowArrow")) (EVar "line")))))
(DTypeSig false "summaryLineFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "summaryLineFor" ((PVar "lead") (PVar "line")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "lead")) (EVar "line"))) (EVar "False") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "lead"))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line"))) (DoExpr (EMatch (EApp (EVar "words") (EVar "rest")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "count") PWild) () (EMatch (EApp (EApp (EMethodRef "map") (EVar "Int.parse")) (EApp (EApp (EVar "split") (EVar "countsSep")) (EDictApp "count"))) (arm (PList (PCon "Some" (PVar "passed")) (PCon "Some" (PVar "total"))) () (EApp (EApp (EVar "startsWith") (EApp (EApp (EVar "summaryCounts") (EVar "passed")) (EVar "total"))) (EVar "rest"))) (arm PWild () (EVar "False"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
