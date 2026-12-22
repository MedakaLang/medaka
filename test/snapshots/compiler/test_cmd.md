# META
source_lines=6501
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_cmd.mdk — `medaka test` logic (doctests + property tests),
-- factored out of test_main.mdk so BOTH the interpreted driver (test_main.mdk)
-- and the native CLI (medaka_cli.mdk's runTestCmd) share one implementation.
--
-- This file is over 3,000 code lines because the driver, its report twin and the
-- three engines' per-file orchestration share one prepared pair and one abort
-- rule, so they live together.  The merged-probe glue (`mergesNativeArms` and
-- the functions it calls) stays here: it reads `TestPair` and the property phase,
-- which `native_probe.mdk` cannot import without a cycle.
--
-- Exports:
--   runTest runtimeP coreP target roots   read the three sources + drive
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
  loadErrorMessage,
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
  shippedInputs,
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
  buildSynthResults,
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
  runAllPlannedPropRequestsResults,
  preparePlannedPropRequests,
  runPreparedPropRequestsResults,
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
  PinIndex,
  PinKind(..),
  TestExpectedFailure(..),
  TestPin,
  buildPinIndex,
  pinFromIndex,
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
import tools.test_record.{noteTestSources}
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
-- `engines` selects which execution engine(s) run doctests, `test "…"`
-- declarations and properties — `[EngNative]` (the default),
-- `[EngInterp]` under `--engines eval`, or an explicit `--engines eval,native`
-- list. Each selected engine reports its own results.
-- `cases` overrides the prop sample count (`--cases`, default 100 at the CLI);
-- `filterOpt` restricts doctests/`test "…"`/`prop "…"` to names containing a
-- substring (`--filter`, #2295).
-- The prelude is read from the directory of `runtimeP`, so `coreP` must be the
-- `core.mdk` beside it; any other path is refused.
export
runTest : List Engine ->
  Report ->
  String ->
  String ->
  String ->
  List String ->
  Int ->
  Option String ->
  <IO> Bool
runTest engines report runtimeP coreP target roots cases filterOpt
  | not (besideRuntime runtimeP coreP) =
    ePutStrLn
      "error: `core.mdk` must be the one beside `runtime.mdk`, got `\{coreP}`"
    False
  | otherwise = match prepareTarget engines (dirOf runtimeP) target
    Err failure =>
      ePutStrLn (renderTestReportError failure)
      False
    Ok _ =>
      runTestUnderProfile engines report runtimeP target roots cases filterOpt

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
runTestUnderProfile : List Engine ->
  Report ->
  String ->
  String ->
  List String ->
  Int ->
  Option String ->
  <IO> Bool
runTestUnderProfile engines report runtimeP target roots cases filterOpt =
  match readPreludeSources (dirOf runtimeP)
    Err e =>
      ePutStrLn e
      False
    Ok prelude => match readSource target
      Err e =>
        ePutStrLn e
        False
      -- A parse error in the target's own source must print the same located
      -- `file:L:C:` diagnostic `medaka check` prints, not the unlocated panic that
      -- the memoized `targetDesugared`/`targetRaw` below would raise.  So gate on
      -- the non-panicking `parseTargetResult` first and render the `ParseError`
      -- through `parseErrDiag`/`ppDiagCliSrc`; returning False makes the caller
      -- exit nonzero.
      Ok tsrc => match parseTargetResult tsrc
        Err e =>
          ePutStrLn (ppDiagCliSrc tsrc target (parseErrDiag target e))
          False
        Ok _ =>
          let userDecls = targetDesugared tsrc
          let exempt =
            typecheckExempt target userDecls tsrc
              && not (typecheckFirst engines)
          exemptNotice exempt target userDecls
          match pinIndexForTarget target userDecls
            Err err =>
              ePutStrLn err
              False
            Ok (file, index) =>
              holdTestPrelude True prelude
              -- The prelude halves go through the content-keyed `desugaredPrelude`
              -- memo; only the user source is parsed and desugared fresh here.
              driveAll
                engines
                report
                (desugaredPrelude prelude.pnRuntimeSrc)
                (desugaredPrelude prelude.pnCoreSrc)
                prelude.pnRuntimeSrc
                prelude.pnCoreSrc
                prelude.pnStdlibDir
                target
                tsrc
                roots
                cases
                filterOpt
                userDecls
                exempt
                file
                index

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

pinIndexForTarget : String -> List Decl -> <IO> Result String (String, PinIndex)
pinIndexForTarget target userDecls = do
  context <- loadPinContext target
  let names =
    validatePinNames
      context.contextPins
      context.contextFile
      (propNamesOf userDecls)
      (testNamesOf userDecls)
  _ <- names
  map
    (index => (context.contextFile, index))
    (buildPinIndex context.contextPins)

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
-- data-returning arm `runTestReport`/`medaka mcp`'s medaka_test uses (#1443).
-- Doctest presence still wins over the `test`/`prop` exemption (same precedence
-- as before the factor-out).
--
-- The exemption suppresses the typechecker's VERDICT, not the typecheck: the
-- phases evaluate trees that come out of an elaboration, so an exempt module
-- is still elaborated and its type diagnostics are simply not rendered.  It is
-- not exempt from the load or from resolve: a load fault (`loadGate`) or a name
-- error refuses the module (exit 1) before any engine runs it
-- (`exemptResolveGate`).
--
-- #1445/#2513: the exemption is narrowed by PATH, not just by decl shape —
-- `isNewVehiclePath` below excludes the `[P-TEST-SIBLING]` `*_test.mdk`
-- convention (AGENTS.md) so a test sibling that lives in the tree — under
-- `compiler/`/`stdlib/`, or in a real project's own `test/` directory — is
-- always type-checked, never silently swallowed the way `test/ported/*.mdk`
-- deliberately still is.
typecheckExempt : String -> List Decl -> String -> <IO> Bool
typecheckExempt target userDecls tsrc
  | isNonEmptyL (targetExamples tsrc) = False
  | isNewVehiclePath target = False
  | otherwise = hasProps userDecls || hasTests userDecls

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

-- The exemption ANNOUNCEMENT, on the printing arm only (#1680).  The silent
-- twin (`runTestReport`, for MCP/`--json`) has no stderr channel of its own and
-- makes the same decision without it.
exemptNotice : Bool -> String -> List Decl -> <IO> Unit
exemptNotice False _ _ = ()
exemptNotice True target userDecls =
  ePutStrLn (typecheckSkipNotice target userDecls)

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
-- Returns two components: the structured diagnostics, non-empty iff the module has an error,
-- and the held pair, `None` for an exempt module (one that is not type-checked).
-- An exempt module is refused on resolve's errors alone (`nameGateFail`),
-- an unbound name with `check`'s import remedy.
singleFileGateParts : Bool ->
  List Decl ->
  List Decl ->
  String ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  List Decl ->
  <IO> (Option TestReportError, Option TestPair)
singleFileGateParts True runtimeDecls coreDecls _ _ stdlibDir target tsrc _ _ =
  let trust = targetTrust target stdlibDir
  let guard = internalGuardFor trust.etTrusted trust.etClass
  match resolveProgramG2 guard runtimeDecls coreDecls (targetDesugared tsrc)
    [] => (None, None)
    errs => (
      Some
        (TestDiagnosticError [
          (
            target,
            tsrc,
            map
              diagOfResError
              (hintResErrors (stdlibExportsReader stdlibDir) errs),
          ),
        ]),
      None,
    )
singleFileGateParts False runtimeDecls coreDecls rsrc csrc stdlibDir target tsrc roots userDecls =
  let rootId = singleRootId roots target
  let trust = targetTrust target stdlibDir
  let front = perfRow "test-gate" "single" (_ =>
    frontEnd
      (stdlibExportsReader stdlibDir)
      (d =>
        singlePairDrive
          runtimeDecls
          coreDecls
          target
          roots
          (frontUserDecls d userDecls)
          d.fdResolved)
      FrontInput {
        fiInputs = testDriveInputs [] coreDecls,
        fiAllowInternal = trust.etTrusted,
        fiTrusted = [],
        fiClasses = ownClasses trust.etClass,
        fiRuntimeSrc = rsrc,
        fiCoreSrc = csrc,
        fiPolicy = NeverDriveRejected,
        fiProgram =
          FrontNamedFile
            FrontNaming { fnDriveName = rootId, fnStampedUnder = "" }
            ("", "", targetRaw tsrc),
      })
  let diags = flatMap snd front.foDiags
  if isNonEmptyL (filter diagIsError diags) then
    (Some (TestDiagnosticError [(target, tsrc, diags)]), None)
  else
    (None, front.foDriven)

-- `singleFileGateParts` with its error as the refusal to print (`gateRefusal`).
singleFileGate : Bool ->
  List Decl ->
  List Decl ->
  String ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  List Decl ->
  <IO> (Option String, Option TestPair)
singleFileGate exempt runtimeDecls coreDecls rsrc csrc stdlibDir target tsrc roots userDecls =
  let (err, held) =
    singleFileGateParts
      exempt
      runtimeDecls
      coreDecls
      rsrc
      csrc
      stdlibDir
      target
      tsrc
      roots
      userDecls
  (
    map (gateRefusal exempt (typecheckExempt target userDecls tsrc) target) err,
    held,
  )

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
singleRootScope : List Decl ->
  String ->
  List String ->
  List Decl ->
  <IO> (List Decl, String)
singleRootScope coreDecls target roots userDecls =
  let rootId = singleRootId roots target
  modulePathMap := [(rootId, target)]
  (livePreludeOf coreDecls userDecls, rootId)

-- The tree the front end desugared from the located parse of the target: the
-- drive must read it, because a caller's own `userDecls` may come from an
-- unlocated parse, and a diagnostic raised against that tree has no range.
frontUserDecls : FrontDriveIn -> List Decl -> List Decl
frontUserDecls d fallback = match resolvedModules d.fdResolved
  (_, decls) :: _ => decls
  [] => fallback

-- `prepareSingleDiags`' elaboration as the gate's one drive: it poses the
-- value-main obligation the check drive poses, and keeps the pair the phases
-- go on to read.  It does not apply the target profile's capability check, so a
-- profile-gated `main` that `check` refuses can still pass this gate.
singlePairDrive : List Decl ->
  List Decl ->
  String ->
  List String ->
  List Decl ->
  ResolvedProgram ->
  <IO> (TestPair, TcReport, DriveOutputs)
singlePairDrive runtimeDecls coreDecls target roots userDecls resolved =
  let (livePrelude, rootId) = singleRootScope coreDecls target roots userDecls
  let rawM = [(rootId, userDecls)]
  -- [resolved] reads the whole prelude; the prelude under test resolves against
  -- none, so that one program is resolved again.
  let driven =
    if programIsCore userDecls then
      resolveSingle runtimeDecls livePrelude rootId userDecls
    else
      resolved
  let ((coreM, modsM), factsM, _, report, outputs) =
    elaborateModulesMangledReport (valueMainCandidate coreDecls rawM) driven
  (TestPair runtimeDecls livePrelude coreM rawM modsM factsM, report, outputs)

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
-- read off [written], the graph as `prepareMultiParts` resolved it once, with
-- the internal-extern guard lifted for the modules [trusted] names.
gatedDrive : String ->
  List SiblingPair ->
  List String ->
  TrustClasses ->
  String ->
  String ->
  String ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  (ResolvedProgram -> <IO> (ElabResult, TcReport, DriveOutputs)) ->
  <IO> (Option TestReportError, Option ElabResult)
gatedDrive stdlibDir sibling trusted classes rsrc csrc chainKey sources mods written drive =
  let front =
    frontEnd
      (stdlibExportsReader stdlibDir)
      (d => drive d.fdResolved)
      FrontInput {
        fiInputs = { driveInputsFor !selectedProfile False [] |
          diSibling = sibling,
        },
        fiAllowInternal = False,
        fiTrusted = trusted,
        fiClasses = classes,
        fiRuntimeSrc = rsrc,
        fiCoreSrc = csrc,
        fiPolicy = DriveUnblockedOf chainKey NoSteps written,
        fiProgram = FrontGraph mods (desugaredModPairs mods),
      }
  (diagnosticGate sources front.foDiags, front.foDriven)

-- A load failure reaches the gate as the diagnostic `analyzeProject` attributes
-- to it: a parse failure to the module that owns it, anything else (unknown
-- module, cycle, unreadable file, package fault) to the entry.  An exempt
-- target is refused here too: the exemption suppresses the typechecker's
-- verdict, and a load that failed gives the native probe's scratch project
-- nothing true to report.
loadGate : String -> String -> LoadError -> <IO> Option TestReportError
loadGate stdlibDir target le = Some (loadFailure stdlibDir target le)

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
-- which kind of fault refused the file.  An exempt module's gate is resolve
-- alone.  A module of the exempt class that a compiled engine has typechecked
-- first (`typecheckFirst`) keeps that line for a refusal that is resolve's
-- alone, so its scope fault reads the same under every engine.
gateRefusal : Bool -> Bool -> String -> TestReportError -> String
gateRefusal exempt exemptClass target err =
  let text = renderTestReportError err
  if exempt || exemptClass && namesAlone err then
    nameGateFail target text
  else
    typecheckGateFail target text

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
-- `prepareMultiParts` resolved it with the gated arm's guard and sibling view,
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
  List Example ->
  List (Result String (List Decl)) ->
  <IO> (List (Result String (List Decl)), Option ResolvedProgram)
examplesResolved walk written stdlibDir examples synthResults =
  examplesJudged stdlibDir examples synthResults (injectedResolved walk written)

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
singleExamplesResolved : List Decl ->
  List Decl ->
  String ->
  String ->
  List String ->
  List Decl ->
  List Example ->
  <IO> (List (Result String (List Decl)), Option ResolvedProgram)
singleExamplesResolved runtimeDecls coreDecls stdlibDir target roots userDecls examples =
  let livePrelude = livePreludeOf coreDecls userDecls
  let synthResults = buildSynthResults userDecls examples
  let trust = targetTrust target stdlibDir
  let walk = { openWalk runtimeDecls livePrelude |
    rwAllowInternal = trust.etTrusted,
    rwClasses = ownClasses trust.etClass,
  }
  examplesJudged stdlibDir examples synthResults (synthDecls =>
    resolveFile walk (singleRootId roots target) (userDecls ++ synthDecls))

-- [synthResults] with resolve's verdict on the examples folded in, beside the
-- program [resolve] made when the examples' drive runs that same tree.
-- [resolve] judges the program the synth bindings are appended to, by the
-- errors of its entry, the module they are appended to.  An example resolve
-- rejects carries resolve's message, with `check`'s import remedy, from here
-- on, so no engine runs it; its binding is then not in the tree the drive runs,
-- so the program is not handed on.  With no binding to judge, resolve is not
-- run.
examplesJudged : String ->
  List Example ->
  List (Result String (List Decl)) ->
  (List Decl -> <IO> ResolvedProgram) ->
  <IO> (List (Result String (List Decl)), Option ResolvedProgram)
examplesJudged stdlibDir examples synthResults resolve =
  match buildSynthDecls synthResults
    [] => (synthResults, None)
    synthDecls =>
      let resolved = resolve synthDecls
      let judged =
        withLineErrors
          (resErrorLines
            examples
            (hintResErrors
              (stdlibExportsReader stdlibDir)
              (entryResErrors resolved)))
          examples
          synthResults
      let whole = map isOk judged == map isOk synthResults
      (judged, if whole then Some resolved else None)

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
typecheckSkipNotice : String -> List Decl -> String
typecheckSkipNotice target userDecls =
  "note: typechecking was skipped for \{target}: it declares \{skipReasonDecls userDecls} and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check \{target}`"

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
filterMatchedNothing : Option String -> String -> List Decl -> Bool
filterMatchedNothing None _ _ = False
filterMatchedNothing filterOpt tsrc userDecls =
  selectedCounts filterOpt tsrc userDecls == (0, 0, 0)

-- How many doctests, properties and `test "…"` decls of a file a run selects.
export
selectedCounts : Option String -> String -> List Decl -> (Int, Int, Int)
selectedCounts filterOpt tsrc userDecls = (
  listLen (filterExamplesByName filterOpt (targetExamples tsrc)),
  listLen (filterPropsByName filterOpt (filterProps userDecls)),
  listLen (filterTestsByName filterOpt (nativeRawTests tsrc)),
)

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
--
--   TestPair runtime rawCore core raw mods facts  loaded source declarations paired
--                                   with the elaborated, ctor-mangled graph every
--                                   phase evaluates and the facts of the
--                                   elaboration that produced it
--   TestPairErr msg     a loader failure standing in for it, so each phase
--                       reports it exactly as it always has
data TestPair =
  | TestPair (List Decl) (List Decl) (List Decl) (List (String, List Decl)) (List (String, List Decl)) ProgramFacts
  | TestPairErr String

-- Helper elaboration is a second, temporary graph elaboration used only by
-- custom Arbitrary property parameters.  It carries the reduced helper graph
-- and the route words whose helpers the typechecker rejected.
data HelperValidation =
  HelperValidation TestPair (List PropHelper) (OrdMap String) (Option String)

-- What the DOCTEST phase's interpreter arm evaluates.  The two shapes are NOT
-- interchangeable, which is why this is a separate type rather than a third
-- `TestPair` constructor: the single-file arm elaborates the one `__main__` unit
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
  | DtPair TestPair
  | DtSingle (List Decl) (List Decl) String (List String) (List Decl) (Option ResolvedProgram)

-- The gate judges the graph as written. Only a phase that runs can force
-- its prepared trees. Interpreter doctests elaborate their injected entry then;
-- every other phase receives the pair already computed by the gate.
type Prepared = Unit -> <IO> TestPair

-- One import-bearing target as `prepareMulti` is asked to prepare it: the
-- stdlib directory and the prelude sources, the target and its search roots,
-- the three facts that choose the gate's arm (below), and the examples with
-- their synth bindings.
data MultiRequest = MultiRequest {
  mrStdlibDir : String,
  mrShipped : Option PreludeInputs,
  mrRuntimeSrc : String,
  mrCoreSrc : String,
  mrTarget : String,
  mrRoots : List String,
  mrExempt : Bool,
  -- `typecheckExempt` of the target, which `mrExempt` narrows by engine
  mrExemptClass : Bool,
  mrTreesUnread : Bool,
  mrInjectDoctests : Bool,
  mrExamples : List Example,
  mrSynthResults : List (Result String (List Decl)),
  -- a group probe already compiled the target (`heldByGroup`)
  mrHeld : Bool,
}

-- A request for [target] that reads its trees and injects nothing, with no
-- examples: a run that only drives the module graph.
multiRequestOf : String ->
  String ->
  String ->
  String ->
  List String ->
  Bool ->
  MultiRequest
multiRequestOf stdlibDir rsrc csrc target roots exempt = MultiRequest {
  mrStdlibDir = stdlibDir,
  mrShipped = None,
  mrRuntimeSrc = rsrc,
  mrCoreSrc = csrc,
  mrTarget = target,
  mrRoots = roots,
  mrExempt = exempt,
  mrExemptClass = exempt,
  mrTreesUnread = False,
  mrInjectDoctests = False,
  mrExamples = [],
  mrSynthResults = [],
  mrHeld = False,
}

-- Whether the walk this process is a child of already compiled [target] with
-- every one of its tests, in a group probe (`tools/probe_group.mdk`); a target
-- with nothing to run is held the same way, with no test.  That
-- build is the emitter's strict one over this exact source, so the
-- typechecker's verdict on the file is in and the gate need not elaborate it
-- again.  A project profile judges more than the probe's build does, so a
-- target under one is always elaborated.
heldByGroup : List Engine -> Option String -> String -> String -> <IO> Bool
heldByGroup [engine] None target tsrc = match probeBackendOf engine
  Some backend =>
    isNone !selectedProfile
      && testsHeldByGroup backend target tsrc (nativeRawTests tsrc)
  None => False
heldByGroup _ _ _ _ = False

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
-- `mrInjectDoctests` uses unfiltered doctest presence and the selected engines:
-- native doctests compile their own probe and do not read the injected tree.
-- Unfiltered presence keeps `--filter` from moving the interpreter's gate.
--
-- `mrTreesUnread` is `treesUnread` for the run. An exempt target needing no
-- injection has no tree reader, so the elaboration is skipped and only its
-- resolve gate runs; the load and `modulePathMap` still happen.
prepareMultiParts : MultiRequest ->
  <IO> (Option TestReportError, Prepared, List (Result String (List Decl)))
prepareMultiParts request =
  let target = request.mrTarget
  let roots = request.mrRoots
  let exempt = request.mrExempt
  let injectDoctests = request.mrInjectDoctests
  let rsrc = request.mrRuntimeSrc
  let csrc = request.mrCoreSrc
  let stdlibDir = request.mrStdlibDir
  let (loaded, sources) = perfRow "test-load" target (_ =>
    loadProgramFilesLocatedCachedSourcesNotesE
      (shippedModuleParser (msg => reportTestLine (Some msg)) request.mrShipped)
      (Ref omEmpty)
      (_ => None)
      target
      roots)
  noteTestSources sources
  match loaded
    Err le => (
      loadGate stdlibDir target le,
      preparedPair (TestPairErr (loadErrorMessage le)),
      request.mrSynthResults,
    )
    Ok (mods, _) =>
      modulePathMap := map modIdToPath mods
      let sibling = siblingPairsOf roots mods
      -- The graph as written is resolved once, and every reader of it (the gate,
      -- the exempt gate, the examples, the injected drive) reads this value.
      -- Internal externs are judged as `medaka check` judges them.
      let (trusted, classes) =
        graphTrust target roots stdlibDir (map dropPathTriple mods)
      let walk = guardedFrontWalk False trusted classes sibling rsrc csrc
      let written = resolveGraph walk (desugaredModPairs mods)
      let (resolved, injectedProgram) =
        examplesResolved
          walk
          written
          stdlibDir
          request.mrExamples
          request.mrSynthResults
      if (exempt || request.mrHeld)
        && request.mrTreesUnread
        && not injectDoctests then
        (
          exemptResolveGate stdlibDir sources mods written,
          preparedPair unreadTrees,
          resolved,
        )
      else
        let (gate, prepared) =
          perfRow
            "test-gate"
            (if injectDoctests then "check" else "elaborate")
            (_ =>
              elaborateFor
                request
                walk
                sources
                mods
                written
                (buildSynthDecls resolved)
                injectedProgram)
        (gate, prepared, resolved)

prepareMulti : MultiRequest ->
  <IO> (Option String, Prepared, List (Result String (List Decl)))
prepareMulti request =
  let (gate, prepared, resolved) = prepareMultiParts request
  (
    map
      (gateRefusal request.mrExempt request.mrExemptClass request.mrTarget)
      gate,
    prepared,
    resolved,
  )

elaborateFor : MultiRequest ->
  ResolveWalk ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  List Decl ->
  Option ResolvedProgram ->
  <IO> (Option TestReportError, Prepared)
elaborateFor request walk sources mods written synthDecls injectedProgram =
  let stdlibDir = request.mrStdlibDir
  let rsrc = request.mrRuntimeSrc
  let csrc = request.mrCoreSrc
  let target = request.mrTarget
  let roots = request.mrRoots
  let exempt = request.mrExempt
  let sibling = siblingPairsOf roots mods
  if request.mrInjectDoctests then
    let chainKey = chainKeyOf target roots
    let drive = recordingTestDrive request sibling chainKey mods
    let gate =
      if exempt then
        None
      else
        fst
          (gatedDrive
            stdlibDir
            sibling
            walk.rwTrusted
            walk.rwClasses
            rsrc
            csrc
            chainKey
            sources
            mods
            written
            (drive
              (valueMainCandidate
                (desugaredPrelude csrc)
                (desugaredModPairs mods))))
    (
      gate,
      _ => perfRow "test-elab" "injected" (_ =>
        forceInjected
          walk
          sibling
          rsrc
          csrc
          drive
          mods
          synthDecls
          written
          injectedProgram),
    )
  else
    let rawModules = desugaredModPairs mods
    let drive = oneShotElab request mods sibling
    if exempt then match exemptResolveGate stdlibDir sources mods written
      None =>
        let (elaborated, _, _) = drive written
        (
          None,
          preparedPair (pairOfElab sibling rsrc csrc rawModules elaborated),
        )
      refused => (refused, preparedPair unelaboratedTrees)
    else
      let (gate, elaborated) =
        gatedDrive
          stdlibDir
          sibling
          walk.rwTrusted
          walk.rwClasses
          rsrc
          csrc
          (chainKeyOf target roots)
          sources
          mods
          written
          drive
      (
        gate,
        preparedPair
          (option
            unelaboratedTrees
            (pairOfElab sibling rsrc csrc rawModules)
            elaborated),
      )

-- The graph as written supplies both the gate and the test phases. Its subject
-- remains a fresh check so a test sibling sees the subject's private bindings.
oneShotElab : MultiRequest ->
  List (String, String, List Decl) ->
  List SiblingPair ->
  ResolvedProgram ->
  <IO> (ElabResult, TcReport, DriveOutputs)
oneShotElab request mods sibling resolved =
  let coreDecls = resolvedCore resolved
  let decls = resolvedModules resolved
  let valueMain = valueMainCandidate coreDecls decls
  let inputs = testDriveInputs sibling coreDecls
  let seeded = seedTestTrees request mods resolved
  match savedTreeKeys (omKeys seeded) mods resolved
    None => elaborateModulesWithReport inputs valueMain None resolved
    Some keys => elaborateModulesChainReport inputs valueMain "" keys resolved

seedTestTrees : MultiRequest ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <IO> OrdMap String
seedTestTrees request mods resolved = match request.mrShipped
  None => omEmpty
  Some prelude =>
    let (_, owned) =
      stdlibOwnership
        request.mrTarget
        request.mrRoots
        prelude.pnStdlibDir
        (map dropPathTriple mods)
    seedStdlibTreeFiles failWith prelude owned mods (resolvedModules resolved)

-- The phases' trees: [modules] paired with their elaboration.
pairOfElab : List SiblingPair ->
  String ->
  String ->
  List (String, List Decl) ->
  ElabResult ->
  TestPair
pairOfElab sibling rsrc csrc modules elaborated = match elaborated
  ElabResult { erCore = coreE, erModules = modulesE, ... } =>
    uncurryPair
      (desugaredPrelude rsrc)
      (desugaredPrelude csrc)
      modules
      (mangleCtorCollisionsPair sibling (coreE, modulesE))
      (withSibling sibling (factsOfElab elaborated))

-- Stands in for the trees of a graph resolve rejected.  Its gate is an error, so
-- no phase reads them.
unelaboratedTrees : TestPair
unelaboratedTrees =
  TestPairErr
    "medaka test: internal error: a graph resolve rejected has no elaborated trees"

type TestTreeDrive = Bool -> ResolvedProgram -> <IO> (ElabResult, TcReport, DriveOutputs)

-- The verbatim and injected drives share the same imports and their binders.
-- Relocate their files once so an in-process recording keeps its imports' identities.
recordingTestDrive : MultiRequest ->
  List SiblingPair ->
  String ->
  List (String, String, List Decl) ->
  TestTreeDrive
recordingTestDrive request sibling chainKey mods =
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
      (testDriveInputs sibling (resolvedCore resolved))
      valueMain
      chainKey
      keys
      resolved

preparedPair : TestPair -> Prepared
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
forceInjected : ResolveWalk ->
  List SiblingPair ->
  String ->
  String ->
  TestTreeDrive ->
  List (String, String, List Decl) ->
  List Decl ->
  ResolvedProgram ->
  Option ResolvedProgram ->
  <IO> TestPair
forceInjected walk sibling rsrc csrc drive mods synthDecls written injectedProgram =
  let injected = injectIntoLast synthDecls (desugaredModPairs mods)
  let resolved = match injectedProgram
    Some program => program
    None => injectedResolved walk written synthDecls
  let (elab, _, _) = drive False resolved
  match elab
    ElabResult { erPerModule = perModule, ... } =>
      injectedExampleDiags := exampleDiagLines perModule
      pairOfElab sibling rsrc csrc injected elab

-- The phases' trees, or `unreadTrees` when no phase under `engines` reads
-- them.  The gate is decided before this and does not depend on it.
phaseTrees : List Engine -> List Decl -> Prepared -> <IO> TestPair
phaseTrees engines userDecls prepared =
  if treesUnread engines userDecls then unreadTrees else prepared ()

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
unreadTrees : TestPair
unreadTrees =
  TestPairErr
    "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"

uncurryPair : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  (List Decl, List (String, List Decl)) ->
  ProgramFacts ->
  TestPair
uncurryPair runtimeDecls rawCore rawModules (core, mods) facts =
  TestPair runtimeDecls rawCore core rawModules mods facts

-- The single-file prop/`test "…"` arm's elaboration: the degenerate 1-module
-- list over the whole prelude (`programIsCore` ⇒ [], so `medaka test
-- stdlib/core.mdk` does not double-prepend it).  Built once and shared by the
-- two phases, rather than elaborated once in each.
prepareSingle : List Decl ->
  List Decl ->
  String ->
  List String ->
  List Decl ->
  <IO> TestPair
prepareSingle runtimeDecls coreDecls target roots userDecls =
  fst (prepareSingleDiags runtimeDecls coreDecls target roots userDecls)

-- `prepareSingle` beside its elaboration's diagnostics.  Nothing is injected,
-- so they are the `helperElabDiags` of the pair it returns.
prepareSingleDiags : List Decl ->
  List Decl ->
  String ->
  List String ->
  List Decl ->
  <IO> (TestPair, List (String, TcDiag))
prepareSingleDiags runtimeDecls coreDecls target roots userDecls =
  let (livePrelude, rootId) = singleRootScope coreDecls target roots userDecls
  perfRow "test-elab" "single" (_ =>
    helperElaboration runtimeDecls livePrelude [(rootId, userDecls)] [])

-- One `[perf]` row (`MEDAKA_PERF`, support/timer.mdk) around a step of the
-- harness itself, so the parent's load, gate, phase elaboration and prop
-- planning are measured beside the child builds' `emit-ir`/`clang` rows.
perfRow : String -> String -> (Unit -> <IO> a) -> <IO> a
perfRow label ops work =
  let t0 = now ()
  let result = work ()
  emitPhase (perfEnabled ()) label (now () - t0) ops
  result

-- `preparePlannedPropRequests` under the `prop-plan` row.
planPropRequestsTimed : String ->
  List PlanModule ->
  List PropRequest ->
  List Decl ->
  <IO> Result PlanError (PlanEnv, List PreparedPropRequest)
planPropRequestsTimed root modules requests rootProps = perfRow
  "prop-plan"
  root
  (_ => preparePlannedPropRequests root modules requests rootProps)

driveAll : List Engine ->
  Report ->
  List Decl ->
  List Decl ->
  String ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  Int ->
  Option String ->
  List Decl ->
  Bool ->
  String ->
  PinIndex ->
  <IO> Bool
driveAll engines report runtimeDecls coreDecls rsrc csrc stdlibDir target tsrc roots cases filterOpt userDecls exempt file index
  | hasUseDecls userDecls =
    driveMulti
      engines
      report
      rsrc
      csrc
      stdlibDir
      target
      tsrc
      roots
      cases
      filterOpt
      userDecls
      exempt
      file
      index
  | otherwise =
    let (gate, held) =
      singleFileGate
        exempt
        runtimeDecls
        coreDecls
        rsrc
        csrc
        stdlibDir
        target
        tsrc
        roots
        userDecls
    match gate
      Some refusal =>
        ePutStrLn refusal
        False
      None =>
        driveSingle
          engines
          report
          runtimeDecls
          coreDecls
          stdlibDir
          target
          tsrc
          roots
          cases
          filterOpt
          userDecls
          held
          file
          index

driveMulti : List Engine ->
  Report ->
  String ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  Int ->
  Option String ->
  List Decl ->
  Bool ->
  String ->
  PinIndex ->
  <IO> Bool
driveMulti engines report rsrc csrc stdlibDir target tsrc roots cases filterOpt userDecls exempt file index =
  currentEvalFile := target
  let allExamples = targetExamples tsrc
  let examples = filterExamplesByName filterOpt allExamples
  let gated = prepareMulti
    { multiRequestOf stdlibDir rsrc csrc target roots exempt |
      mrExemptClass = typecheckExempt target userDecls tsrc,
      mrShipped = Some (shippedInputs stdlibDir rsrc csrc),
      mrTreesUnread = treesUnread engines userDecls,
      mrInjectDoctests = hasInterpEngine engines && isNonEmptyL allExamples,
      mrExamples = examples,
      mrSynthResults = buildSynthResults userDecls examples,
      mrHeld = heldByGroup engines filterOpt target tsrc,
    }
  match gated
    (Some refusal, _, _) =>
      ePutStrLn refusal
      False
    (None, prepared, synthResults) =>
      if filterMatchedNothing filterOpt tsrc userDecls then
        filterMatchedNothingNotice target
        False
      else
        let pair = phaseTrees engines userDecls prepared
        let native =
          multiNativeRuns
            engines
            pair
            target
            tsrc
            userDecls
            examples
            synthResults
            True
            cases
            filterOpt
            file
            index
        armAbortReport engines
        let (doctestsOk, doctestsTally) =
          runDoctests
            engines
            report
            (DtPair pair)
            native
            target
            tsrc
            userDecls
            examples
            synthResults
        let worker =
          evalWorkerFor
            PropsAndTests
            engines
            stdlibDir
            pair
            target
            tsrc
            userDecls
            cases
            filterOpt
            file
            index
        let (propsOk, propsTally) =
          runPropsPinned
            engines
            report
            pair
            native
            worker
            target
            tsrc
            userDecls
            cases
            filterOpt
            file
            index
        let (testsOk, testsTally) =
          runTestDeclsPinned
            engines
            report
            native
            worker
            target
            tsrc
            userDecls
            filterOpt
            file
            index
        printTotalLine engines target [doctestsTally, propsTally, testsTally]
        seedHintUnless (doctestsOk && propsOk && testsOk)

-- The prelude-only arm.  Its doctest phase evaluates a flat `elaborateOne` tree
-- and its prop/`test "…"` phases a pair, so the two cannot share one
-- elaboration; the two PHASES that can share one now do, and neither
-- elaboration happens for a module that declares nothing for it to run.
driveSingle : List Engine ->
  Report ->
  List Decl ->
  List Decl ->
  String ->
  String ->
  String ->
  List String ->
  Int ->
  Option String ->
  List Decl ->
  Option TestPair ->
  String ->
  PinIndex ->
  <IO> Bool
driveSingle engines report runtimeDecls coreDecls stdlibDir target tsrc roots cases filterOpt userDecls held file index =
  currentEvalFile := target
  let examples = filterExamplesByName filterOpt (targetExamples tsrc)
  if filterMatchedNothing filterOpt tsrc userDecls then
    filterMatchedNothingNotice target
    False
  else
    let (synthResults, examplesProgram) =
      singleExamplesResolved
        runtimeDecls
        coreDecls
        stdlibDir
        target
        roots
        userDecls
        examples
    let laterPhases = hasProps userDecls || hasTests userDecls
    let trees =
      _ =>
        singlePhaseTrees
          engines
          runtimeDecls
          coreDecls
          target
          roots
          userDecls
          held
    let (early, native) =
      singleNativeRuns
        engines
        trees
        target
        tsrc
        userDecls
        examples
        synthResults
        laterPhases
        True
        cases
        filterOpt
        file
        index
    armAbortReport engines
    let (doctestsOk, doctestsTally) = singleDoctestPhase (_ =>
      runDoctests
        engines
        report
        (DtSingle runtimeDecls coreDecls target roots userDecls examplesProgram)
        native
        target
        tsrc
        userDecls
        examples
        synthResults)
    if laterPhases then
      let pair = match early
        Some p => p
        None => trees ()
      let worker =
        evalWorkerFor
          PropsAndTests
          engines
          stdlibDir
          pair
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index
      let (propsOk, propsTally) =
        runPropsPinned
          engines
          report
          pair
          native
          worker
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index
      let (testsOk, testsTally) =
        runTestDeclsPinned
          engines
          report
          native
          worker
          target
          tsrc
          userDecls
          filterOpt
          file
          index
      printTotalLine engines target [doctestsTally, propsTally, testsTally]
      seedHintUnless (doctestsOk && propsOk && testsOk)
    else
      printTotalLine engines target [doctestsTally]
      seedHintUnless doctestsOk

-- The prelude-only arm's prop/`test "…"` pair, or `unreadTrees` when no phase
-- under `engines` reads it.  [held] is the gate's pair; only an exempt module,
-- which holds no pair, elaborates one here.
singlePhaseTrees : List Engine ->
  List Decl ->
  List Decl ->
  String ->
  List String ->
  List Decl ->
  Option TestPair ->
  <IO> TestPair
singlePhaseTrees engines runtimeDecls coreDecls target roots userDecls held =
  if treesUnread engines userDecls then
    unreadTrees
  else match held
    Some pair => pair
    None => prepareSingle runtimeDecls coreDecls target roots userDecls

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
mergesNativeArms : List Engine ->
  String ->
  String ->
  List Decl ->
  List Example ->
  Bool ->
  Option String ->
  String ->
  PinIndex ->
  Bool
mergesNativeArms [engine] target tsrc userDecls examples includeTests filterOpt file index =
  isSome (probeBackendOf engine)
    && not (programIsCore userDecls)
    && baseOf target /= "core.mdk"
    && not (anyList (e => isNone (exampleExpected e)) examples)
    && nativeProbeCount
        engine
        tsrc
        userDecls
        examples
        includeTests
        filterOpt
        file
        index
      >= 2
mergesNativeArms _ _ _ _ _ _ _ _ _ = False

-- The probes the compiled arms build one per arm: the doctests, the batch of
-- ordinary tests, each test pinned as an expected error of [engine], and the
-- properties.
nativeProbeCount : Engine ->
  String ->
  List Decl ->
  List Example ->
  Bool ->
  Option String ->
  String ->
  PinIndex ->
  Int
nativeProbeCount engine tsrc userDecls examples includeTests filterOpt file index =
  let doctests = if isNonEmptyL examples then 1 else 0
  let tests =
    match (nativeTestArmsOf
      engine
      includeTests
      userDecls
      tsrc
      filterOpt
      file
      index)
      Some (_, pinned) => 1 + listLen pinned
      None => 0
  let props = if hasProps userDecls then 1 else 0
  doctests + tests + props

nativeTestArmsOf : Engine ->
  Bool ->
  List Decl ->
  String ->
  Option String ->
  String ->
  PinIndex ->
  Option (List (String, Int, Expr), List (String, Int, Expr))
nativeTestArmsOf engine includeTests userDecls tsrc filterOpt file index =
  if includeTests && hasTests userDecls then
    Some
      (nativeTestArms
        engine
        index
        file
        (filterTestsByName filterOpt (nativeRawTests tsrc)))
  else
    None

-- `nativeRunsFor` on the import-bearing arm, whose pair is already prepared.
multiNativeRuns : List Engine ->
  TestPair ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  Bool ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> Option NativeArmResults
multiNativeRuns engines pair target tsrc userDecls examples synthResults includeTests cases filterOpt file index =
  nativeRunsFor
    (mergesNativeArms
      engines
      target
      tsrc
      userDecls
      examples
      includeTests
      filterOpt
      file
      index)
    engines
    pair
    target
    tsrc
    userDecls
    examples
    synthResults
    includeTests
    cases
    filterOpt
    file
    index

-- `nativeRunsFor` on the prelude-only arm, with the pair it prepares early when
-- the merged probe needs it: a merged probe plans the properties before the
-- doctest phase, and the native doctest arm reads no tree, so nothing that
-- phase evaluates is elaborated in between.  The first component is that early
-- pair, None when each arm runs on a probe of its own; [trees] builds it.
singleNativeRuns : List Engine ->
  (Unit -> <IO> TestPair) ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  Bool ->
  Bool ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> (Option TestPair, Option NativeArmResults)
singleNativeRuns engines trees target tsrc userDecls examples synthResults laterPhases includeTests cases filterOpt file index =
  let merges =
    mergesNativeArms
      engines
      target
      tsrc
      userDecls
      examples
      includeTests
      filterOpt
      file
      index
  let early = if merges && laterPhases then Some (trees ()) else None
  (
    early,
    nativeRunsFor
      merges
      engines
      (optionOr unreadTrees early)
      target
      tsrc
      userDecls
      examples
      synthResults
      includeTests
      cases
      filterOpt
      file
      index,
  )

-- The compiled arms' results from one merged probe (`tools/native_probe.mdk`)
-- run before the phases, or None when each arm runs on a probe of its own.
-- `merges` is `mergesNativeArms`'s verdict, which holds only for one compiled
-- engine; `pair` the trees the property phase reads.
nativeRunsFor : Bool ->
  List Engine ->
  TestPair ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  Bool ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> Option NativeArmResults
nativeRunsFor True [engine] pair target tsrc userDecls examples synthResults includeTests cases filterOpt file index =
  map
    (backend =>
      runMergedNativeArms
        backend
        target
        tsrc
        userDecls
        (if isNonEmptyL examples then Some (examples, synthResults) else None)
        (nativeTestArmsOf
          engine
          includeTests
          userDecls
          tsrc
          filterOpt
          file
          index)
        (nativePropPhase
          engine
          pair
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index))
    (probeBackendOf engine)
nativeRunsFor _ _ _ _ _ _ _ _ _ _ _ _ _ = None

-- The compiled property phase on the leaf the merged probe hands it: the path
-- `propsReportEngines` takes for a compiled engine.
nativePropPhase : Engine ->
  TestPair ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  NativePropLeaf ->
  <IO> List PropResult
nativePropPhase engine pair target tsrc userDecls cases filterOpt file index leaf
  | not (hasProps userDecls) = []
  | otherwise = match pair
    TestPairErr _ => []
    TestPair runtimeM rawCoreM coreM rawM modsM factsM =>
      propsReportEnginesInProcess
        leaf
        [engine]
        runtimeM
        rawCoreM
        coreM
        rawM
        modsM
        factsM
        target
        tsrc
        userDecls
        cases
        filterOpt
        file
        index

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

runDoctests : List Engine ->
  Report ->
  DoctestTrees ->
  Option NativeArmResults ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> (Bool, Tally)
runDoctests engines report trees native target tsrc userDecls examples synthResults =
  match report
    EveryRow => putStrLn ("running doctests in " ++ target)
    OmitPlainPasses => ()
  match examples
    [] =>
      match report
        EveryRow => putStrLn "  (no doctests found)"
        OmitPlainPasses => ()
      (True, noTally)
    _ =>
      runEngines
        engines
        report
        trees
        native
        target
        tsrc
        userDecls
        examples
        synthResults

-- Run the doctests under each requested engine in turn, AND-ing pass/fail
-- across engines. With exactly one engine (the default `[EngNative]`, or
-- `--engines eval`) no engine tag is printed and only ONE build/run happens.
-- With more than one, each engine's block is labelled so the reports (and
-- their independent pass/fail) don't run together.
runEngines : List Engine ->
  Report ->
  DoctestTrees ->
  Option NativeArmResults ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> (Bool, Tally)
runEngines [e] report trees native target tsrc userDecls examples synthResults =
  reportDoctests
    report
    target
    (runChosenOn e trees native target tsrc userDecls examples synthResults)
runEngines engines report trees native target tsrc userDecls examples synthResults =
  runEnginesTagged
    engines
    report
    trees
    native
    target
    tsrc
    userDecls
    examples
    synthResults

runEnginesTagged : List Engine ->
  Report ->
  DoctestTrees ->
  Option NativeArmResults ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> (Bool, Tally)
-- Bound: the where-go head line would exceed 80 columns and fmt lays it out as a head the parser rejects (#4896); convert when that is fixed.
-- lint-disable-next-line rule-threaded-invariant
runEnginesTagged [] _ _ _ _ _ _ _ _ = (True, noTally)
runEnginesTagged (e :: rest) report trees native target tsrc userDecls examples synthResults =
  putStrLn ""
  putStrLn "-- \{engineName e} --"
  let (ok, tally) =
    reportDoctests
      report
      target
      (runChosenOn e trees native target tsrc userDecls examples synthResults)
  let (restOk, restTally) =
    runEnginesTagged
      rest
      report
      trees
      native
      target
      tsrc
      userDecls
      examples
      synthResults
  (ok && restOk, tallyAdd tally restTally)

-- ── engine dispatch (#81 Stage 3) ────────────────────────────────────────────
-- The SINGLE call site that picks an execution engine. `EngInterp` runs
-- `runChosen` (today's interpreter path, verbatim); `EngNative` compiles the
-- module to a real native binary via `tools.native_doctest` (Stage 2) and runs
-- that, and `EngWasm` builds the same probe for `wasmgc/node`.  All three judge
-- through the SAME `buildDetailsFrom` seam (one inside `runChosen`, the others
-- inside `runNativeDoctests` itself) — extraction, synth generation, and
-- judging are never duplicated here, only the execution engine differs.
export
runChosenOn : Engine ->
  DoctestTrees ->
  Option NativeArmResults ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> RunResult
runChosenOn engine trees native target tsrc userDecls examples synthResults =
  match probeBackendOf engine
    None => runChosen trees examples synthResults
    Some backend =>
      compiledDoctests
        engine
        backend
        native
        target
        tsrc
        userDecls
        examples
        synthResults

-- A compiled engine's doctests: the merged probe's result when that engine
-- built it, else a doctest probe of its own.
compiledDoctests : Engine ->
  ProbeBackend ->
  Option NativeArmResults ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> RunResult
compiledDoctests engine backend native target tsrc userDecls examples synthResults =
  match armResultsFor engine native
    Some (NativeArmResults _ result _ _ _) => result
    None =>
      runNativeDoctests backend target tsrc userDecls examples synthResults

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
runChosen : DoctestTrees ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> RunResult
runChosen (DtPair (TestPairErr e)) examples synthResults =
  buildDetailsFrom (Err e) synthResults examples
runChosen (DtPair (TestPair _runtimeM _rawCoreM coreM _rawM modsM facts)) examples synthResults =
  -- The root's full env (locals, imports, globals); an example's synth binding
  -- is in its local cells, first in this flattened list.
  let rendered =
    let env = evalModulesRootEnvFacts facts (testCapableExterns ()) coreM modsM
    renderExamples env injectedExampleDiags.value synthResults examples
  buildDetailsFrom (Ok rendered) synthResults examples
runChosen (DtSingle runtimeDecls coreDecls target roots userDecls examplesProgram) examples synthResults =
  let allUser = userDecls ++ buildSynthDecls synthResults
  let isCore = programIsCore userDecls
  let livePrelude = livePreludeOf coreDecls userDecls
  let resolved = match examplesProgram
    Some program => program
    None =>
      resolveSingle runtimeDecls livePrelude (singleRootId roots target) allUser
  modulePathMap := [("__main__", target)]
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
    renderExamples env (exampleDiagLines perModule) synthResults examples
  buildDetailsFrom (Ok rendered) synthResults examples

-- ── The interpreter's adapter onto doctest.mdk's buildDetailsFrom seam ──────
-- buildDetailsFrom (Stage 1) wants "one rendered actual per example, or one
-- whole-file error" — not a raw interpreter env. This is the thin adapter:
-- for each example i, look up its synthesized unit function, `synthBinderName i`,
-- in the post-run env, apply it to `()`, and render the result.
renderExamples : List (String, Value e) ->
  OrdMap String ->
  List (Result String (List Decl)) ->
  List Example ->
  <e> List (Result String String)
renderExamples env diags synthResults examples =
  renderExamplesGo env diags synthResults 0 examples

renderExamplesGo : List (String, Value e) ->
  OrdMap String ->
  List (Result String (List Decl)) ->
  Int ->
  List Example ->
  <e> List (Result String String)
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
renderExamplesGo _ _ _ _ [] = []
renderExamplesGo _ _ [] _ (_ :: _) = []
renderExamplesGo env diags (sr :: srRest) i (ex :: rest) =
  renderOneExample env diags sr i ex
    :: renderExamplesGo env diags srRest (i + 1) rest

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
runPropsPinned : List Engine ->
  Report ->
  TestPair ->
  Option NativeArmResults ->
  EvalWorkerRows ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> (Bool, Tally)
runPropsPinned engines report pair native worker target tsrc userDecls cases filterOpt file index
  | not (hasProps userDecls) = (True, noTally)
  | otherwise = match pair
    TestPairErr err =>
      ePutStrLn err
      (False, noTally)
    TestPair runtimeM rawCoreM coreM rawM modsM factsM =>
      let rows =
        gradeProps
          index
          file
          (nativePropRowsOr engines native (_ =>
            propsReportEngines
              engines
              worker
              runtimeM
              rawCoreM
              coreM
              rawM
              modsM
              factsM
              target
              tsrc
              userDecls
              cases
              filterOpt
              file
              index))
      let ok = printGradedPropRows None (quietPropRows report rows)
      printPropSummary target rows
      (
        ok,
        Tally {
          tallyPassed = cliCountPassedGradedProps rows,
          tallyFailed = cliCountFailedGradedProps rows,
          tallyErrors = 0,
          tallyKnownRed = knownRedCountProps rows,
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
runTestDeclsPinned : List Engine ->
  Report ->
  Option NativeArmResults ->
  EvalWorkerRows ->
  String ->
  String ->
  List Decl ->
  Option String ->
  String ->
  PinIndex ->
  <IO> (Bool, Tally)
runTestDeclsPinned engines report native worker target tsrc userDecls filterOpt file index
  | not (hasTests userDecls) = (True, noTally)
  | otherwise =
    let rows =
      gradeTests
        index
        file
        (testRowsForPins
          (testDeclsReportPinned
            engines
            native
            worker
            target
            tsrc
            userDecls
            filterOpt
            file
            index))
    let ok = printGradedTestRows engines report target rows
    (
      ok,
      Tally {
        tallyPassed = cliCountPassedGradedTests rows,
        tallyFailed = cliCountFailedGradedTests rows,
        tallyErrors = snd (gradedTestHumanFailureCounts rows),
        tallyKnownRed = knownRedCountTests rows,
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
  String ->
  List (String, List Decl) ->
  List Decl ->
  List (String, Int, Expr)
rootTestsOf filterOpt tsrc modsM userDecls =
  filterTestsByName
    filterOpt
    (attachRawLines
      (testLineTests tsrc)
      (collectTests (elaboratedRootProps modsM userDecls)))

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

-- ── structured (non-printing) report — for `medaka mcp`'s medaka_test (#252) ──
-- Returns the doctest RunResult (per-example ExResult details) plus a PropResult
-- per property for `target`, WITHOUT printing anything: the human `medaka test`
-- path (runTest/driveAll above) is left entirely intact.  It reuses the SAME
-- drivers — `prepareMulti`/`prepareSingle` for the trees, `runChosen` for
-- doctests, `propsReportPinned` for props — so
-- what medaka_test decides can never diverge from what `medaka test` would
-- decide, only how it is reported.  The prelude sources are parsed+desugared
-- here (mirroring runTest), and the module-search roots are derived exactly as
-- the CLI does (entry dir + project root, then stdlib).
--
-- #1443: gated by the SAME exemption decision (`typecheckExempt`, less
-- `typecheckFirst`) and the same two gates `runTest` uses (`singleFileGate`
-- prelude-only, `prepareMulti`'s per-module verdict import-bearing), so a module that fails the type check can
-- no longer report a green (empty, `"ok":true`) summary here — the located
-- type-error text is returned as the first element instead, and no phase runs
-- (mirrors `runTest`, which never reaches a phase on a gate failure).  A
-- correctly EXEMPTED module (`test`/`prop`-bearing, no doctest) still runs
-- doctests+props normally with `None` here, just without the CLI's stderr
-- notice, since this path has no stderr channel of its own.
--
-- Results are under the engine(s) the caller asks for.  An interpreter-only run
-- cannot see a native-only miscompile (see #81), so a caller that asked for the
-- interpreter must present its results as "passes under eval", never as an
-- unqualified pass.
--
-- #2295 (d): the return tuple carries a 4th element, the `test "…"` phase's
-- structured results (`testDeclsReportPinned`, above), plus a 5th, whether the
-- module was exempted from typechecking (`typecheckExempt`, F7: #1680/#1443's
-- skip marker would otherwise be human-arm-stderr-only, invisible to `--json`/MCP).
--
-- `cases`/`filterOpt` (F1) and `includeTestDecls` (F3) are per-caller: `medaka
-- mcp`'s `medaka_test` (#252/#1443) passes `(100, None, False)` — unchanged
-- counts/filtering (MCP has no --cases/--filter of its own) AND, as of F3,
-- the test-decl phase is no longer EVALUATED AT ALL on this path (previously
-- it always ran and only its result was discarded, so a panicking `test "…"`
-- decl could still kill the MCP server even though medaka_test never reports
-- test decls).  `medaka test --json` (the CLI, #2295) passes the user's own
-- `--cases`/`--filter` and `True`, so the JSON and human `medaka test` arms
-- agree on ALL THREE phases' counts for one target.
export
runTestReport : List Engine ->
  String ->
  String ->
  String ->
  String ->
  String ->
  Int ->
  Option String ->
  Bool ->
  <IO> (Option String, List (Engine, RunResult), List PropResult, List (Engine, String, Int, ExResult), Bool)
runTestReport engines runtimeSrc coreSrc target tsrc stdlibDir cases filterOpt includeTestDecls =
  let (err, runs, props, tests, skipped) =
    runTestReportPinned
      engines
      runtimeSrc
      coreSrc
      target
      tsrc
      (targetDesugared tsrc)
      stdlibDir
      cases
      filterOpt
      includeTestDecls
      ""
      omEmpty
  (map renderTestReportError err, runs, props, tests, skipped)

runTestReportPinned : List Engine ->
  String ->
  String ->
  String ->
  String ->
  List Decl ->
  String ->
  Int ->
  Option String ->
  Bool ->
  String ->
  PinIndex ->
  <IO> (Option TestReportError, List (Engine, RunResult), List PropResult, List (Engine, String, Int, ExResult), Bool)
runTestReportPinned engines runtimeSrc coreSrc target tsrc userDecls stdlibDir cases filterOpt includeTestDecls file index =
  -- The prelude halves come from the content-keyed `desugaredPrelude` memo.
  let runtimeDecls = desugaredPrelude runtimeSrc
  let coreDecls = desugaredPrelude coreSrc
  let roots = targetSearchRoots stdlibDir target
  let exempt =
    typecheckExempt target userDecls tsrc && not (typecheckFirst engines)
  -- A panic during a graded run names the target, as `driveSingle`/`driveMulti`
  -- do for the printing arm.
  currentEvalFile := target
  if hasUseDecls userDecls then
    reportMulti
      engines
      runtimeSrc
      coreSrc
      stdlibDir
      target
      tsrc
      roots
      cases
      filterOpt
      includeTestDecls
      userDecls
      exempt
      file
      index
  else match (singleFileGateParts
    exempt
    runtimeDecls
    coreDecls
    runtimeSrc
    coreSrc
    stdlibDir
    target
    tsrc
    roots
    userDecls)
    (Some errText, _) => (Some errText, [], [], [], False)
    (None, held) =>
      reportSingle
        engines
        runtimeDecls
        coreDecls
        stdlibDir
        target
        tsrc
        roots
        cases
        filterOpt
        includeTestDecls
        userDecls
        exempt
        held
        file
        index

-- The ledger is loaded exactly once for the selected target. Declaration names
-- are checked before any name filter applies, so a stale/ambiguous pin cannot
-- disappear behind `--filter`. The returned wrappers retain every raw result;
-- callers choose their status and summaries from the attached verdict only.
export
runTestGradedReport : List Engine ->
  String ->
  String ->
  String ->
  String ->
  List Decl ->
  String ->
  Int ->
  Option String ->
  Bool ->
  <IO> (Option String, List (Engine, RunResult), List GradedProp, List GradedTest, Bool)
runTestGradedReport engines runtimeSrc coreSrc target tsrc userDecls stdlibDir cases filterOpt includeTestDecls =
  let (err, runs, props, tests, skipped) =
    runTestGradedReportParts
      engines
      runtimeSrc
      coreSrc
      target
      tsrc
      userDecls
      stdlibDir
      cases
      filterOpt
      includeTestDecls
  (map renderTestReportError err, runs, props, tests, skipped)

export
runTestGradedReportParts : List Engine ->
  String ->
  String ->
  String ->
  String ->
  List Decl ->
  String ->
  Int ->
  Option String ->
  Bool ->
  <IO> (Option TestReportError, List (Engine, RunResult), List GradedProp, List GradedTest, Bool)
runTestGradedReportParts engines runtimeSrc coreSrc target tsrc userDecls stdlibDir cases filterOpt includeTestDecls =
  match prepareTarget engines stdlibDir target
    Err failure => (Some failure, [], [], [], False)
    Ok _ =>
      gradedReportUnderProfile
        engines
        runtimeSrc
        coreSrc
        target
        tsrc
        userDecls
        stdlibDir
        cases
        filterOpt
        includeTestDecls

gradedReportUnderProfile : List Engine ->
  String ->
  String ->
  String ->
  String ->
  List Decl ->
  String ->
  Int ->
  Option String ->
  Bool ->
  <IO> (Option TestReportError, List (Engine, RunResult), List GradedProp, List GradedTest, Bool)
gradedReportUnderProfile engines runtimeSrc coreSrc target tsrc userDecls stdlibDir cases filterOpt includeTestDecls =
  do
    match loadPinContext target
      Err err => (Some (TestSetupError err), [], [], [], False)
      Ok context =>
        match (validatePinNames
          context.contextPins
          context.contextFile
          (propNamesOf userDecls)
          (testNamesOf userDecls))
          Err err => (Some (TestSetupError err), [], [], [], False)
          Ok () => match buildPinIndex context.contextPins
            Err err => (Some (TestSetupError err), [], [], [], False)
            Ok index =>
              let (reportError, runs, props, tests, skipped) =
                runTestReportPinned
                  engines
                  runtimeSrc
                  coreSrc
                  target
                  tsrc
                  userDecls
                  stdlibDir
                  cases
                  filterOpt
                  includeTestDecls
                  context.contextFile
                  index
              (
                reportError,
                runs,
                gradeProps index context.contextFile props,
                gradeTests index context.contextFile (testRowsForPins tests),
                skipped,
              )

propNamesOf : List Decl -> List String
propNamesOf [] = []
propNamesOf ((DProp _ name _ _) :: rest) = name :: propNamesOf rest
propNamesOf (_ :: rest) = propNamesOf rest

testNamesOf : List Decl -> List String
testNamesOf [] = []
testNamesOf ((DTest _ name _) :: rest) = name :: testNamesOf rest
testNamesOf (_ :: rest) = testNamesOf rest

-- The import-bearing arm of `runTestReport`: the SAME one load + one
-- elaboration + one gate `medaka test`'s printing arm uses (`driveMulti`), so
-- MCP and the CLI can never disagree about a module.
reportMulti : List Engine ->
  String ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  Int ->
  Option String ->
  Bool ->
  List Decl ->
  Bool ->
  String ->
  PinIndex ->
  <IO> (Option TestReportError, List (Engine, RunResult), List PropResult, List (Engine, String, Int, ExResult), Bool)
reportMulti engines rsrc csrc stdlibDir target tsrc roots cases filterOpt includeTestDecls userDecls exempt file index =
  let allExamples = targetExamples tsrc
  let examples = filterExamplesByName filterOpt allExamples
  let prepared = prepareMultiParts
    { multiRequestOf stdlibDir rsrc csrc target roots exempt |
      mrTreesUnread = treesUnread engines userDecls,
      mrInjectDoctests = hasInterpEngine engines && isNonEmptyL allExamples,
      mrExamples = examples,
      mrSynthResults = buildSynthResults userDecls examples,
    }
  match prepared
    (Some errText, _, _) => (Some errText, [], [], [], False)
    (None, prepared, synthResults) =>
      let pair = phaseTrees engines userDecls prepared
      let native =
        multiNativeRuns
          engines
          pair
          target
          tsrc
          userDecls
          examples
          synthResults
          includeTestDecls
          cases
          filterOpt
          file
          index
      armAbortReport engines
      let doctestRuns =
        doctestReport
          engines
          (DtPair pair)
          native
          target
          tsrc
          userDecls
          examples
          synthResults
      let worker =
        evalWorkerFor
          (workerScopeOf includeTestDecls)
          engines
          stdlibDir
          pair
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index
      (
        None,
        doctestRuns,
        propsReportPinned
          engines
          pair
          native
          worker
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index,
        reportTestDecls
          includeTestDecls
          engines
          native
          worker
          target
          tsrc
          userDecls
          filterOpt
          file
          index,
        exempt,
      )

-- The prelude-only arm: the prop and `test "…"` phases share one elaboration,
-- and neither it nor the doctest arm's flat tree is built for a module that
-- declares nothing for it to run.
reportSingle : List Engine ->
  List Decl ->
  List Decl ->
  String ->
  String ->
  String ->
  List String ->
  Int ->
  Option String ->
  Bool ->
  List Decl ->
  Bool ->
  Option TestPair ->
  String ->
  PinIndex ->
  <IO> (Option TestReportError, List (Engine, RunResult), List PropResult, List (Engine, String, Int, ExResult), Bool)
reportSingle engines runtimeDecls coreDecls stdlibDir target tsrc roots cases filterOpt includeTestDecls userDecls exempt held file index =
  let examples = filterExamplesByName filterOpt (targetExamples tsrc)
  let (synthResults, examplesProgram) =
    singleExamplesResolved
      runtimeDecls
      coreDecls
      stdlibDir
      target
      roots
      userDecls
      examples
  let laterPhases = hasProps userDecls || includeTestDecls && hasTests userDecls
  let trees =
    _ =>
      singlePhaseTrees
        engines
        runtimeDecls
        coreDecls
        target
        roots
        userDecls
        held
  let (early, native) =
    singleNativeRuns
      engines
      trees
      target
      tsrc
      userDecls
      examples
      synthResults
      laterPhases
      includeTestDecls
      cases
      filterOpt
      file
      index
  armAbortReport engines
  let doctestRuns = singleDoctestPhase (_ =>
    doctestReport
      engines
      (DtSingle runtimeDecls coreDecls target roots userDecls examplesProgram)
      native
      target
      tsrc
      userDecls
      examples
      synthResults)
  if laterPhases then
    let pair = match early
      Some p => p
      None => trees ()
    let worker =
      evalWorkerFor
        (workerScopeOf includeTestDecls)
        engines
        stdlibDir
        pair
        target
        tsrc
        userDecls
        cases
        filterOpt
        file
        index
    (
      None,
      doctestRuns,
      propsReportPinned
        engines
        pair
        native
        worker
        target
        tsrc
        userDecls
        cases
        filterOpt
        file
        index,
      reportTestDecls
        includeTestDecls
        engines
        native
        worker
        target
        tsrc
        userDecls
        filterOpt
        file
        index,
      exempt,
    )
  else
    (None, doctestRuns, [], [], exempt)

-- `includeTestDecls` (F3) is per-caller: `medaka mcp`'s medaka_test passes
-- False, so the phase is not EVALUATED at all there — a panicking `test "…"`
-- decl cannot kill the MCP server through a result it never reports.
reportTestDecls : Bool ->
  List Engine ->
  Option NativeArmResults ->
  EvalWorkerRows ->
  String ->
  String ->
  List Decl ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List (Engine, String, Int, ExResult)
reportTestDecls False _ _ _ _ _ _ _ _ _ = []
reportTestDecls True engines native worker target tsrc userDecls filterOpt file index =
  testDeclsReportPinned
    engines
    native
    worker
    target
    tsrc
    userDecls
    filterOpt
    file
    index

-- Doctest phase as pure data: extraction + runChosenOn per requested engine,
-- minus reportDoctests' printing.  A file with zero doctests yields the empty
-- RunResult for every engine.  Positionally tagged by engine so a caller
-- (e.g. `medaka mcp`'s medaka_test) can derive an "engine" label instead of
-- hardcoding one.  `filterOpt` mirrors `runDoctests`' `filterExamplesByName`
-- (F1: `medaka test --json --filter` was silently ignoring this) — MCP's
-- medaka_test still passes `None` (unchanged behavior, #2295 scoped to CLI).
doctestReport : List Engine ->
  DoctestTrees ->
  Option NativeArmResults ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> List (Engine, RunResult)
doctestReport engines _trees _native _target _tsrc _userDecls [] _synthResults =
  emptyDoctestRuns engines
doctestReport engines trees native target tsrc userDecls examples synthResults =
  doctestReportGo
    engines
    trees
    native
    target
    tsrc
    userDecls
    examples
    synthResults

emptyDoctestRuns : List Engine -> List (Engine, RunResult)
emptyDoctestRuns [] = []
emptyDoctestRuns (e :: rest) =
  (e, RunResult 0 0 0 0 []) :: emptyDoctestRuns rest

doctestReportGo : List Engine ->
  DoctestTrees ->
  Option NativeArmResults ->
  String ->
  String ->
  List Decl ->
  List Example ->
  List (Result String (List Decl)) ->
  <IO> List (Engine, RunResult)
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
doctestReportGo [] _ _ _ _ _ _ _ = []
doctestReportGo (e :: rest) trees native target tsrc userDecls examples synthResults =
  (e, runChosenOn e trees native target tsrc userDecls examples synthResults)
    :: doctestReportGo
      rest
      trees
      native
      target
      tsrc
      userDecls
      examples
      synthResults

-- Prop phase as pure data: same single-file/multi-module split as the human
-- path, with raw engine outcomes graded only after both engines complete.
-- `cases`/`filterOpt` mirror `runProps`' own parameters (F1: `medaka test
-- --json --cases`/`--filter` were silently ignored) — MCP's medaka_test still
-- passes `(100, None)` (unchanged behavior, #2295 is scoped to the CLI).
-- The raw runner stays ledger-agnostic. A command report builds this index once
-- for its selected file, derives per-engine requests (including a pin's replay
-- seed/case count), then grades the raw rows separately.
propsReportPinned : List Engine ->
  TestPair ->
  Option NativeArmResults ->
  EvalWorkerRows ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List PropResult
propsReportPinned engines pair native worker target tsrc userDecls cases filterOpt file index
  | not (hasProps userDecls) = []
  | otherwise = match pair
    TestPairErr _ => []
    TestPair runtimeM rawCoreM coreM rawM modsM factsM => nativePropRowsOr
      engines
      native
      (_ =>
        propsReportEngines
          engines
          worker
          runtimeM
          rawCoreM
          coreM
          rawM
          modsM
          factsM
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index)

propsReportEnginesInProcess : NativePropLeaf ->
  List Engine ->
  List Decl ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  ProgramFacts ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List PropResult
propsReportEnginesInProcess _ [] _ _ _ _ _ _ _ _ _ _ _ _ _ = []
propsReportEnginesInProcess leaf engines runtimeM rawCoreM coreM rawM modsM factsM target tsrc userDecls cases filterOpt file index =
  let modules = planModules rawCoreM coreM rawM modsM
  let root = rootPlanModuleId rawM target
  let planningRequests =
    propRequestsFor index file "eval" userDecls cases filterOpt
  match (planPropRequestsTimed
    root
    modules
    planningRequests
    (elaboratedRootProps modsM userDecls))
    Err _ =>
      propsReportEnginesPlain
        leaf
        engines
        rawCoreM
        coreM
        rawM
        modsM
        factsM
        target
        tsrc
        userDecls
        cases
        filterOpt
        file
        index
    Ok (planEnv, planningRows) =>
      let plans = preparedPlans planningRows
      match customPlansReachable planEnv plans
        [] =>
          propsReportEnginesPlain
            leaf
            engines
            rawCoreM
            coreM
            rawM
            modsM
            factsM
            target
            tsrc
            userDecls
            cases
            filterOpt
            file
            index
        _ =>
          let validation =
            validateHelperPlans
              planEnv
              (helperElabDiags runtimeM rawCoreM rawM)
              runtimeM
              rawCoreM
              rawM
              plans
          runValidatedPropEngines
            leaf
            engines
            validation
            target
            tsrc
            userDecls
            cases
            filterOpt
            file
            index

-- The parent keeps the native engine in-process, but isolates every interpreter
-- property batch. A language panic cannot cross this process boundary, so native
-- results still arrive after a panicking generator, shrinker, or property body.
propsReportEngines : List Engine ->
  EvalWorkerRows ->
  List Decl ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  ProgramFacts ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List PropResult
-- Bound: the where-go head line would exceed 80 columns and fmt lays it out as a head the parser rejects (#4896); convert when that is fixed.
-- lint-disable-next-line rule-threaded-invariant
propsReportEngines [] _ _ _ _ _ _ _ _ _ _ _ _ _ _ = []
propsReportEngines (engine :: rest) worker runtimeM rawCoreM coreM rawM modsM factsM target tsrc userDecls cases filterOpt file index =
  let here = match probeBackendOf engine
    None => workerPropRows worker
    Some backend =>
      propsReportEnginesInProcess
        (runNativePlannedPropRequests backend)
        [engine]
        runtimeM
        rawCoreM
        coreM
        rawM
        modsM
        factsM
        target
        tsrc
        userDecls
        cases
        filterOpt
        file
        index
  here
    ++ propsReportEngines
      rest
      worker
      runtimeM
      rawCoreM
      coreM
      rawM
      modsM
      factsM
      target
      tsrc
      userDecls
      cases
      filterOpt
      file
      index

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

-- Whether the worker also runs the file's `test` decls: the reports that carry
-- no `test` decls ask for the properties alone.
data WorkerScope = PropsAndTests | PropsOnly

workerScopeOf : Bool -> WorkerScope
workerScopeOf True = PropsAndTests
workerScopeOf False = PropsOnly

-- The worker's rows for a file under [engines], or none when no interpreter
-- engine runs, the trees are unavailable, or nothing was selected.
evalWorkerFor : WorkerScope ->
  List Engine ->
  String ->
  TestPair ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> EvalWorkerRows
evalWorkerFor _ _ _ (TestPairErr _) _ _ _ _ _ _ _ = EvalWorkerRows [] []
evalWorkerFor scope engines stdlibDir (TestPair _ _ _ _ modsM _) target tsrc userDecls cases filterOpt file index
  | not (hasInterpEngine engines) = EvalWorkerRows [] []
  | otherwise =
    superviseEvalWorker
      (propWorkerCli stdlibDir)
      (dirOf stdlibDir)
      target
      filterOpt
      (evalWorkerRequests (propRequestsFor
        index
        file
        "eval"
        userDecls
        cases
        filterOpt) (match scope
        PropsAndTests => rootTestsOf filterOpt tsrc modsM userDecls
        PropsOnly => []))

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
    Ok prelude => match readSource target
      Err message => evalWorkerDie "could not read worker target: \{message}"
      Ok tsrc => match parseTargetResult tsrc
        Err _ => evalWorkerDie "could not parse worker target"
        Ok _ =>
          runEvalWorkerSource
            target
            nonce
            filterOpt
            requests
            prelude
            tsrc
            (targetDesugared tsrc)

evalWorkerDie : String -> <IO> Unit
evalWorkerDie message = do
  let _ = ePutStrLn "medaka test --eval-worker: \{message}"
  stageExit 1

runEvalWorkerSource : String ->
  String ->
  Option String ->
  List EvalWorkerRequest ->
  PreludeInputs ->
  String ->
  List Decl ->
  <IO> Unit
runEvalWorkerSource target nonce filterOpt requests prelude tsrc userDecls =
  let runtimeSrc = prelude.pnRuntimeSrc
  let coreSrc = prelude.pnCoreSrc
  let stdlibDir = prelude.pnStdlibDir
  holdTestPrelude False prelude
  let runtimeDecls = desugaredPrelude runtimeSrc
  let coreDecls = desugaredPrelude coreSrc
  let roots = targetSearchRoots stdlibDir target
  let exempt = typecheckExempt target userDecls tsrc
  currentEvalFile := target
  if hasUseDecls userDecls then
    let prepared =
      prepareMulti
        (multiRequestOf stdlibDir runtimeSrc coreSrc target roots exempt)
    match prepared
      (Some refusal, _, _) => evalWorkerDie refusal
      (None, work, _) =>
        runEvalRequestRows
          nonce
          (work ())
          None
          runtimeDecls
          target
          tsrc
          userDecls
          filterOpt
          requests
        emitEvalPropEnd nonce
  else
    -- No gate here: the parent refused an ill-typed target before spawning
    -- this worker (`driveAll`).
    let (pair, diags) =
      prepareSingleDiags runtimeDecls coreDecls target roots userDecls
    runEvalRequestRows
      nonce
      pair
      (Some diags)
      runtimeDecls
      target
      tsrc
      userDecls
      filterOpt
      requests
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
  TestPair ->
  Option (List (String, TcDiag)) ->
  List Decl ->
  String ->
  String ->
  List Decl ->
  Option String ->
  List EvalWorkerRequest ->
  <IO> Unit
runEvalRequestRows nonce pair held runtimeDecls target tsrc userDecls filterOpt requests =
  let props = workerPropRequests requests
  if isNonEmptyL props then
    runEvalPropRows nonce pair held target tsrc userDecls props
  if any isTestRequest requests then
    runEvalTestRows
      nonce
      pair
      runtimeDecls
      target
      tsrc
      userDecls
      filterOpt
      requests

runEvalPropRows : String ->
  TestPair ->
  Option (List (String, TcDiag)) ->
  String ->
  String ->
  List Decl ->
  List PropRequest ->
  <IO> Unit
runEvalPropRows nonce (TestPairErr message) _ _ _ _ requests =
  emitWorkerRuntimeRows
    nonce
    requests
    "interpreter property worker could not prepare properties: \{message}"
runEvalPropRows nonce (TestPair runtimeM rawCoreM coreM rawM modsM factsM) held target tsrc userDecls requests =
  let root = rootPlanModuleId rawM target
  let modules = planModules rawCoreM coreM rawM modsM
  match (planPropRequestsTimed
    root
    modules
    requests
    (elaboratedRootProps modsM userDecls))
    Err err => emitPlanErrorRows nonce err requests
    Ok (planEnv, rows) =>
      match customPlansReachable planEnv (preparedPlans rows)
        [] => runEvalPreparedRows nonce planEnv [] rows tsrc coreM modsM factsM
        _ =>
          let baseline = match held
            Some diags => diags
            None => helperElabDiags runtimeM rawCoreM rawM
          runValidatedEvalRequests
            nonce
            (validateHelperPlans
              planEnv
              baseline
              runtimeM
              rawCoreM
              rawM
              (preparedPlans rows))
            target
            tsrc
            userDecls
            requests

runValidatedEvalRequests : String ->
  HelperValidation ->
  String ->
  String ->
  List Decl ->
  List PropRequest ->
  <IO> Unit
runValidatedEvalRequests nonce (HelperValidation pair helpers rejected protocol) target tsrc userDecls requests =
  match protocol
    Some message =>
      runPlannedEvalRequests
        nonce
        pair
        []
        (env rows => rejectPreparedProtocolCustom env "eval" message rows)
        target
        tsrc
        userDecls
        requests
    None =>
      runPlannedEvalRequests
        nonce
        pair
        helpers
        (env rows => rejectPreparedHelpers env "eval" rejected rows)
        target
        tsrc
        userDecls
        requests

-- [reject] marks the requests the helper validation ruled out; the rest run.
runPlannedEvalRequests : String ->
  TestPair ->
  List PropHelper ->
  (PlanEnv -> List PreparedPropRequest -> List PreparedPropRequest) ->
  String ->
  String ->
  List Decl ->
  List PropRequest ->
  <IO> Unit
runPlannedEvalRequests nonce (TestPairErr message) _ _ _ _ _ requests =
  emitWorkerRuntimeRows
    nonce
    requests
    "interpreter property helpers could not prepare: \{message}"
runPlannedEvalRequests nonce (TestPair _runtimeM rawCoreM coreM rawM modsM factsM) helpers reject target tsrc userDecls requests =
  let root = rootPlanModuleId rawM target
  let modules = planModules rawCoreM coreM rawM modsM
  match (planPropRequestsTimed
    root
    modules
    requests
    (elaboratedRootProps modsM userDecls))
    Err err => emitPlanErrorRows nonce err requests
    Ok (planEnv, rows) =>
      runEvalPreparedRows
        nonce
        planEnv
        helpers
        (reject planEnv rows)
        tsrc
        coreM
        modsM
        factsM

-- The marker goes out once the root environment exists and before the first
-- law runs; each row follows as its law finishes.
runEvalPreparedRows : String ->
  PlanEnv ->
  List PropHelper ->
  List PreparedPropRequest ->
  String ->
  List Decl ->
  List (String, List Decl) ->
  ProgramFacts ->
  <IO> Unit
runEvalPreparedRows nonce env helpers rows tsrc coreM modsM factsM = withRootEvalEnv
  factsM
  coreM
  modsM
  (evalEnv =>
    emitEvalPropPrepared nonce
    streamPreparedPropRequests
      env
      helpers
      rows
      (propLineTests tsrc)
      evalEnv
      (coreM ++ flatMap snd modsM)
      (emitEvalPropRow nonce))

-- [consume] over the root environment of [coreM] and [modsM], inside the bracket
-- of [facts], the facts of the elaboration that produced them.
withRootEvalEnv : ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  (EvalEnv (Value <IO>) -> <IO> a) ->
  <IO> a
withRootEvalEnv facts coreM modsM consume =
  consume
    (evalModulesRootEvalEnvFacts facts (testCapableExterns ()) coreM modsM)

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
  TestPair ->
  List Decl ->
  String ->
  String ->
  List Decl ->
  Option String ->
  List EvalWorkerRequest ->
  <IO> Unit
runEvalTestRows nonce (TestPairErr message) _ _ _ _ _ requests =
  if markerOut requests then () else emitEvalPropPrepared nonce
  emitTestRequestErrors
    nonce
    "interpreter test worker could not prepare tests: \{message}"
    requests
runEvalTestRows nonce (TestPair _ _ coreM _ modsM factsM) runtimeDecls target tsrc userDecls filterOpt requests = withRootEvalEnv
  factsM
  coreM
  modsM
  (evalEnv =>
    if markerOut requests then () else emitEvalPropPrepared nonce
    seedTestDraws ()
    let tests = rootTestsOf filterOpt tsrc modsM userDecls
    let refused =
      uncapableExternsEnv
        (runtimeDecls ++ coreM ++ flatMap snd modsM)
        evalEnv
        tests
    match refused
      [] => runRequestedTests nonce evalEnv tests requests
      names =>
        emitTestRequestErrors nonce (uncapableExternsMsg target names) requests)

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

-- The structural-only path keeps the established engine behavior unchanged.
propsReportEnginesPlain : NativePropLeaf ->
  List Engine ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  ProgramFacts ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List PropResult
-- Bound: the where-go head line would exceed 80 columns and fmt lays it out as a head the parser rejects (#4896); convert when that is fixed.
-- lint-disable-next-line rule-threaded-invariant
propsReportEnginesPlain _ [] _ _ _ _ _ _ _ _ _ _ _ _ = []
propsReportEnginesPlain leaf (EngInterp :: rest) rawCoreM coreM rawM modsM factsM target tsrc userDecls cases filterOpt file index =
  withRootEvalEnv factsM coreM modsM (evalEnv =>
      runAllPlannedPropRequestsResults
        (rootPlanModuleId rawM target)
        (planModules rawCoreM coreM rawM modsM)
        (propRequestsFor index file "eval" userDecls cases filterOpt)
        (propLineTests tsrc)
        evalEnv
        (elaboratedRootProps modsM userDecls))
    ++ propsReportEnginesPlain
      leaf
      rest
      rawCoreM
      coreM
      rawM
      modsM
      factsM
      target
      tsrc
      userDecls
      cases
      filterOpt
      file
      index
propsReportEnginesPlain leaf (engine :: rest) rawCoreM coreM rawM modsM factsM target tsrc userDecls cases filterOpt file index =
  leaf
      target
      tsrc
      (planModules rawCoreM coreM rawM modsM)
      (propRequestsFor index file (engineName engine) userDecls cases filterOpt)
    ++ propsReportEnginesPlain
      leaf
      rest
      rawCoreM
      coreM
      rawM
      modsM
      factsM
      target
      tsrc
      userDecls
      cases
      filterOpt
      file
      index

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

-- Baseline diagnostics are keyed by their complete typecheck goal.  A helper
-- pass is allowed to add only diagnostics located in a synthetic helper body.
-- `baseline` is the program's own elaboration diagnostics, as
-- `helperElabDiags` computes them.
validateHelperPlans : PlanEnv ->
  List (String, TcDiag) ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List GenPlan ->
  HelperValidation
validateHelperPlans planEnv baseline runtimeM rawCoreM rawM plans =
  validateHelperPlansGo
    planEnv
    runtimeM
    rawCoreM
    rawM
    plans
    (helperDiagIndex baseline)
    omEmpty

validateHelperPlansGo : PlanEnv ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List GenPlan ->
  OrdMap Unit ->
  OrdMap String ->
  HelperValidation
-- Bound: the where-go head line would exceed 80 columns and fmt lays it out as a head the parser rejects (#4896); convert when that is fixed.
-- lint-disable-next-line rule-threaded-invariant
validateHelperPlansGo planEnv runtimeM rawCoreM rawM plans baseline rejected =
  let (PropHelpers helpers decls) = propHelpersForPlans planEnv plans
  match helpers
    [] =>
      HelperValidation (helperPair runtimeM rawCoreM rawM []) [] rejected None
    _ =>
      let (candidate, diags) = helperElaboration runtimeM rawCoreM rawM decls
      let delta = helperDiagDelta baseline diags
      let helperFiles = helperFileIndex helpers 0 omEmpty
      let (bad, unexpected) = helperDiagFailures helperFiles delta omEmpty False
      if isEmpty (omKeys bad) then
        if unexpected then
          HelperValidation
            (helperPair runtimeM rawCoreM rawM [])
            []
            rejected
            (Some
              "property helper elaboration produced an unattributed diagnostic")
        else
          HelperValidation candidate helpers rejected None
      else
        let merged = mergeHelperFailures rejected bad
        let kept = filterHelperPlans planEnv merged plans
        validateHelperPlansGo
          planEnv
          runtimeM
          rawCoreM
          rawM
          kept
          baseline
          merged

helperPair : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List Decl ->
  TestPair
helperPair runtimeM rawCoreM rawM decls =
  fst (helperElaboration runtimeM rawCoreM rawM decls)

-- One drive over the program with [decls] injected into its last module: the
-- trees with their facts, and the diagnostics of the same elaboration.
helperElaboration : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List Decl ->
  (TestPair, List (String, TcDiag))
helperElaboration runtimeM rawCoreM rawM decls =
  let injected = injectIntoLast decls rawM
  let ((coreM, modsM), factsM, diags) =
    elaborateModulesMangled (resolveGraph (openWalk runtimeM rawCoreM) injected)
  (TestPair runtimeM rawCoreM coreM injected modsM factsM, diags)

-- The program's own elaboration diagnostics: the baseline a helper pass is
-- measured against.  A diagnostics-only drive, so it restores the evidence
-- table the trees evaluated after it were elaborated under.
helperElabDiags : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List (String, TcDiag)
helperElabDiags runtimeM rawCoreM rawM =
  let elab =
    elaborateModules
      (testDriveInputs [] rawCoreM)
      (resolveGraph (openWalk runtimeM rawCoreM) rawM)
  match elab
    ElabResult { erPerModule = perModule, erResidual = residual, ... } =>
      residual ++ perModuleErrors perModule []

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

runValidatedPropEngines : NativePropLeaf ->
  List Engine ->
  HelperValidation ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List PropResult
runValidatedPropEngines _ [] _ _ _ _ _ _ _ _ = []
runValidatedPropEngines leaf engines (HelperValidation pair helpers rejected protocol) target tsrc userDecls cases filterOpt file index =
  match protocol
    Some message =>
      runProtocolHelperEngines
        leaf
        engines
        pair
        message
        target
        tsrc
        userDecls
        cases
        filterOpt
        file
        index
    None => match pair
      TestPairErr message =>
        protocolPropResults engines message userDecls cases filterOpt
      TestPair _runtimeM rawCoreM coreM rawM modsM factsM =>
        runValidatedPropEnginesGo
          leaf
          engines
          helpers
          rejected
          rawCoreM
          coreM
          rawM
          modsM
          factsM
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index

-- If elaborating a generated bridge changes diagnostics outside its synthetic
-- source location, only properties which need a bridge become protocol rows.
-- Structural properties continue against the original graph.
runProtocolHelperEngines : NativePropLeaf ->
  List Engine ->
  TestPair ->
  String ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List PropResult
runProtocolHelperEngines _ [] _ _ _ _ _ _ _ _ _ = []
runProtocolHelperEngines _ engines (TestPairErr err) _ _ _ userDecls cases filterOpt _ _ =
  protocolPropResults engines err userDecls cases filterOpt
runProtocolHelperEngines leaf engines (TestPair _runtimeM rawCoreM coreM rawM modsM factsM) message target tsrc userDecls cases filterOpt file index =
  runProtocolHelperEnginesGo
    leaf
    engines
    message
    rawCoreM
    coreM
    rawM
    modsM
    factsM
    target
    tsrc
    userDecls
    cases
    filterOpt
    file
    index

runProtocolHelperEnginesGo : NativePropLeaf ->
  List Engine ->
  String ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  ProgramFacts ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List PropResult
-- Bound: the where-go head line would exceed 80 columns and fmt lays it out as a head the parser rejects (#4896); convert when that is fixed.
-- lint-disable-next-line rule-threaded-invariant
runProtocolHelperEnginesGo _ [] _ _ _ _ _ _ _ _ _ _ _ _ _ = []
runProtocolHelperEnginesGo leaf (engine :: rest) message rawCoreM coreM rawM modsM factsM target tsrc userDecls cases filterOpt file index =
  let engineText = engineName engine
  let requests = propRequestsFor index file engineText userDecls cases filterOpt
  let root = rootPlanModuleId rawM target
  let modules = planModules rawCoreM coreM rawM modsM
  let next =
    runProtocolHelperEnginesGo
      leaf
      rest
      message
      rawCoreM
      coreM
      rawM
      modsM
      factsM
      target
      tsrc
      userDecls
      cases
      filterOpt
      file
      index
  match (planPropRequestsTimed
    root
    modules
    requests
    (elaboratedRootProps modsM userDecls))
    Err err =>
      preparedResults (map (preparedPlanError engineText err) requests) ++ next
    Ok (env, prepared) =>
      let rows = rejectPreparedProtocolCustom env engineText message prepared
      let here = match probeBackendOf engine
        None => withRootEvalEnv factsM coreM modsM (evalEnv =>
          runPreparedPropRequestsResults
            env
            []
            rows
            (propLineTests tsrc)
            evalEnv
            (coreM ++ flatMap snd modsM))
        Some _ => runPreparedNativeRows engineText leaf rows target tsrc modules
      here ++ next

runValidatedPropEnginesGo : NativePropLeaf ->
  List Engine ->
  List PropHelper ->
  OrdMap String ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  ProgramFacts ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List PropResult
-- Bound: the where-go head line would exceed 80 columns and fmt lays it out as a head the parser rejects (#4896); convert when that is fixed.
-- lint-disable-next-line rule-threaded-invariant
runValidatedPropEnginesGo _ [] _helpers _rejected _rawCoreM _coreM _rawM _modsM _factsM _target _tsrc _userDecls _cases _filterOpt _file _index =
  []
runValidatedPropEnginesGo leaf (engine :: rest) helpers rejected rawCoreM coreM rawM modsM factsM target tsrc userDecls cases filterOpt file index =
  let engineText = engineName engine
  let requests = propRequestsFor index file engineText userDecls cases filterOpt
  let root = rootPlanModuleId rawM target
  let modules = planModules rawCoreM coreM rawM modsM
  match (planPropRequestsTimed
    root
    modules
    requests
    (elaboratedRootProps modsM userDecls))
    Err err =>
      preparedResults (map (preparedPlanError engineText err) requests)
        ++ runValidatedPropEnginesGo
          leaf
          rest
          helpers
          rejected
          rawCoreM
          coreM
          rawM
          modsM
          factsM
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index
    Ok (env, prepared) =>
      let rows = rejectPreparedHelpers env engineText rejected prepared
      let here = match probeBackendOf engine
        None => withRootEvalEnv factsM coreM modsM (evalEnv =>
          runPreparedPropRequestsResults
            env
            helpers
            rows
            (propLineTests tsrc)
            evalEnv
            (coreM ++ flatMap snd modsM))
        Some _ => runPreparedNativeRows engineText leaf rows target tsrc modules
      here
        ++ runValidatedPropEnginesGo
          leaf
          rest
          helpers
          rejected
          rawCoreM
          coreM
          rawM
          modsM
          factsM
          target
          tsrc
          userDecls
          cases
          filterOpt
          file
          index

runPreparedNativeRows : String ->
  NativePropLeaf ->
  List PreparedPropRequest ->
  String ->
  String ->
  List PlanModule ->
  <IO> List PropResult
runPreparedNativeRows engine leaf rows target tsrc modules =
  mergeNativePreparedRows
    engine
    rows
    (leaf target tsrc modules (preparedRequests rows))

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

protocolPropResults : List Engine ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  List PropResult
protocolPropResults xs0 message userDecls cases filterOpt = go xs0
  where
    go [] = []
    go (engine :: rest) =
      protocolPropsForEngine
          (engineName engine)
          message
          (filterPropsByName filterOpt (filterProps userDecls))
          cases
        ++ go rest

protocolPropsForEngine : String -> String -> List Decl -> Int -> List PropResult
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
protocolPropsForEngine _ _ [] _ = []
protocolPropsForEngine engine message ((DProp _ name _ _) :: rest) cases =
  PropResult
      engine
      name
      PropErroredResult
      (Some PropProtocolError)
      message
      (propSeedValue ())
      cases
    :: protocolPropsForEngine engine message rest cases
protocolPropsForEngine engine message (_ :: rest) cases =
  protocolPropsForEngine engine message rest cases

-- The loader and elaborator produce these graphs in the same dependency-first
-- order. Keep the source declarations beside their elaborated counterparts so
-- native property planning retains spelling while it keys semantics by the
-- resolved declarations; do not reconstruct names from mangled runtime tags.
planModules : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  List PlanModule
planModules rawCore coreM rawModules runtimeModules =
  PlanModule "core" rawCore coreM :: planModulesGo rawModules runtimeModules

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

propRequestsFor : PinIndex ->
  String ->
  String ->
  List Decl ->
  Int ->
  Option String ->
  List PropRequest
propRequestsFor index file engine userDecls cases filterOpt =
  propRequestsForGo
    index
    file
    engine
    (propSeedValue ())
    cases
    (filterPropsByName filterOpt (filterProps userDecls))

propRequestsForGo : PinIndex ->
  String ->
  String ->
  Int ->
  Int ->
  List Decl ->
  List PropRequest
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
propRequestsForGo _ _ _ _ _ [] = []
propRequestsForGo index file engine seed cases ((DProp _ name _ _) :: rest) =
  let request = match pinFromIndex index file PropPin name engine
    Some pin => PropRequest name (pinSeedOr seed pin) (pinCasesOr cases pin)
    None => PropRequest name seed cases
  request :: propRequestsForGo index file engine seed cases rest
propRequestsForGo index file engine seed cases (_ :: rest) =
  propRequestsForGo index file engine seed cases rest

pinSeedOr : Int -> TestPin -> Int
pinSeedOr fallback pin = optionOr fallback pin.pinSeed

pinCasesOr : Int -> TestPin -> Int
pinCasesOr fallback pin = optionOr fallback pin.pinCases

-- ── test-decl phase as pure data (#2295 (d)) ────────────────────────────────
-- Symmetric with `propsReportPinned` above: the same single-file/multi-module split
-- `runTestDecls` uses, but collecting a `(name, line, ExResult)` per `test
-- "…"` decl instead of printing.  Exists so `medaka test --json` can report
-- the SAME `test "…"` counts the human runner does — `runTestReport`'s
-- structured contract (medaka mcp's medaka_test, #1443) deliberately excludes
-- this phase entirely (see `runTestReport`'s `includeTestDecls` parameter),
-- so this is a second, CLI-only consumer of the same discovery/eval
-- machinery, not a change to what medaka_test reports.  `filterOpt` mirrors
-- `runTestDeclsPinned`'s `filterTestsByName` (F1).
--
-- #2588: each result carries the `Engine` that produced it, so `--json` can tag
-- it.  Under `--engines eval,native` a file's tests appear once per engine —
-- the same test judged twice is two results, not one, because that is exactly
-- the disagreement a second engine exists to expose.
testDeclsReportPinned : List Engine ->
  Option NativeArmResults ->
  EvalWorkerRows ->
  String ->
  String ->
  List Decl ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List (Engine, String, Int, ExResult)
testDeclsReportPinned engines native worker target tsrc userDecls filterOpt file index
  | not (hasTests userDecls) = []
  | otherwise =
    testDeclsReportEngines
      engines
      native
      worker
      target
      tsrc
      filterOpt
      file
      index

testDeclsReportEngines : List Engine ->
  Option NativeArmResults ->
  EvalWorkerRows ->
  String ->
  String ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List (Engine, String, Int, ExResult)
-- Bound: the where-go head line would exceed 80 columns and fmt lays it out as a head the parser rejects (#4896); convert when that is fixed.
-- lint-disable-next-line rule-threaded-invariant
testDeclsReportEngines [] _ _ _ _ _ _ _ = []
testDeclsReportEngines (e :: rest) native worker target tsrc filterOpt file index =
  map
      (t => tagWithEngine e t)
      (testDeclsReportOn e native worker target tsrc filterOpt file index)
    ++ testDeclsReportEngines
      rest
      native
      worker
      target
      tsrc
      filterOpt
      file
      index

tagWithEngine : Engine ->
  (String, Int, ExResult) ->
  (Engine, String, Int, ExResult)
tagWithEngine e (name, line, result) = (e, name, line, result)

testDeclsReportOn : Engine ->
  Option NativeArmResults ->
  EvalWorkerRows ->
  String ->
  String ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List (String, Int, ExResult)
testDeclsReportOn engine native worker target tsrc filterOpt file index =
  match probeBackendOf engine
    None => workerTestRows worker
    Some backend =>
      compiledTestsReport engine backend native target tsrc filterOpt file index

-- A compiled engine's `test "…"` results: the merged probe's when that engine
-- built it, else the batch probe and one probe per pinned test.
compiledTestsReport : Engine ->
  ProbeBackend ->
  Option NativeArmResults ->
  String ->
  String ->
  Option String ->
  String ->
  PinIndex ->
  <IO> List (String, Int, ExResult)
compiledTestsReport engine backend native target tsrc filterOpt file index =
  let tests = filterTestsByName filterOpt (nativeRawTests tsrc)
  let engineText = engineName engine
  match armResultsFor engine native
    Some (NativeArmResults _ _ _ ordinary pinned) =>
      nativeTestsWithPinnedErrors engineText index file tests ordinary pinned
    None =>
      let (ordinary, pinned) = nativeTestArms engine index file tests
      let ordinaryResults = runNativeTests backend target tsrc ordinary
      let pinnedResults =
        map (t => runNativeTests backend target tsrc [t]) pinned
      nativeTestsWithPinnedErrors
        engineText
        index
        file
        tests
        ordinaryResults
        pinnedResults

notExpectedNativeError : String ->
  PinIndex ->
  String ->
  (String, Int, Expr) ->
  Bool
notExpectedNativeError engine index file (name, _, _) =
  not (isExpectedNativeError engine index file name)

-- Is [name] pinned as an expected error of the engine named [engine]?
isExpectedNativeError : String -> PinIndex -> String -> String -> Bool
isExpectedNativeError engine index file name =
  match pinFromIndex index file TestPin name engine
    Some pin => match pin.pinExpected
      Some (ExpectError _) => True
      _ => False
    None => False

-- The ordinary tests, which run as one batch, and the tests pinned as an
-- expected error of [engine], each of which runs on its own so that its abort
-- cannot end the batch.
nativeTestArms : Engine ->
  PinIndex ->
  String ->
  List (String, Int, Expr) ->
  (List (String, Int, Expr), List (String, Int, Expr))
nativeTestArms engine index file tests = (
  filterList (notExpectedNativeError (engineName engine) index file) tests,
  filterList
    (t => isExpectedNativeError (engineName engine) index file (fst3 t))
    tests,
)

-- Recombine the batch's results and each pinned test's own by source tuple, so
-- later ordinary tests cannot vanish behind the known abort and duplicate
-- unpinned names stay ordered.
nativeTestsWithPinnedErrors : String ->
  PinIndex ->
  String ->
  List (String, Int, Expr) ->
  List ExResult ->
  List (List ExResult) ->
  List (String, Int, ExResult)
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
nativeTestsWithPinnedErrors _ _ _ [] _ _ = []
nativeTestsWithPinnedErrors engine index file ((name, line, _) :: rest) ordinary pinned =
  if isExpectedNativeError engine index file name then match pinned
    [result] :: pinnedRest =>
      (name, line, result)
        :: nativeTestsWithPinnedErrors
          engine
          index
          file
          rest
          ordinary
          pinnedRest
    _ :: pinnedRest =>
      (name, line, noSelectedResult engine)
        :: nativeTestsWithPinnedErrors
          engine
          index
          file
          rest
          ordinary
          pinnedRest
    [] =>
      (name, line, noSelectedResult engine)
        :: nativeTestsWithPinnedErrors engine index file rest ordinary []
  else match ordinary
    [] =>
      (name, line, noSelectedResult engine)
        :: nativeTestsWithPinnedErrors engine index file rest [] pinned
    result :: ordinaryRest =>
      (name, line, result)
        :: nativeTestsWithPinnedErrors
          engine
          index
          file
          rest
          ordinaryRest
          pinned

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
runTestOne : List Engine ->
  Report ->
  Int ->
  Option String ->
  String ->
  <IO> Unit
runTestOne engines report cases filterOpt target =
  let root = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
  let rtPath = root ++ "/stdlib/runtime.mdk"
  let corePath = root ++ "/stdlib/core.mdk"
  let stdlibDir = root ++ "/stdlib"
  let roots = targetSearchRoots stdlibDir target
  let ok = runTest engines report rtPath corePath target roots cases filterOpt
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

cliTypeErrorField : Option String -> List (String, Json)
cliTypeErrorField None = []
cliTypeErrorField (Some errText) = [("typeError", JString errText)]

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
cliGradedTestReportOk : Option String ->
  List (Engine, RunResult) ->
  List GradedProp ->
  List GradedTest ->
  Bool
cliGradedTestReportOk reportError runs props tests =
  isNone reportError
    && cliAllDoctestRunsOk runs
    && allGradedPropsPass props
    && allGradedTestsPass tests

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
  Option String ->
  List Engine ->
  List (Engine, RunResult) ->
  List GradedProp ->
  List GradedTest ->
  Bool ->
  Json
cliGradedTestReportJson path reportError engines runs props tests typecheckSkipped =
  let runEngines =
    if isNone reportError then cliDoctestRunEngineNames runs else engines
  let known = knownRedCountProps props + knownRedCountTests tests
  let merged = cliMergedDoctestRun runs
  jObject
    ([
        ("file", JString path),
        ("engine", JString (cliPrimaryEngineName runEngines)),
      ]
      ++ cliTypeErrorField reportError
      ++ cliTypecheckSkippedField typecheckSkipped
      ++ [
        ("doctests", cliDoctestsJson runs),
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
            ("ok", JBool (cliGradedTestReportOk reportError runs props tests)),
          ],
        ),
      ])

-- Adds the run seed as a top-level `seed` member when the run failed, the
-- JSON twin of the failing run's seed line; a green run and a refusal (a type
-- error, where nothing ran) keep their envelope unchanged.
export
cliSeedOnFailure : Option String -> Bool -> Json -> <IO> Json
cliSeedOnFailure reportError ok report = match (
  reportError,
  ok,
  report,
  !testSeedRef,
)
  (None, False, JObject pairs, Some n) =>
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
testChildArgs : List Engine ->
  Report ->
  Int ->
  Option String ->
  Option Int ->
  String ->
  List String
testChildArgs engines report cases filterOpt seedOpt f =
  [
      "test",
      f,
      "--engines",
      joinWith "," (map engineName engines),
      "--cases",
      intToString cases,
    ]
    ++ (match report
      EveryRow => []
      OmitPlainPasses => ["--quiet"])
    ++ (match filterOpt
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
testFilesGo : List Engine ->
  Report ->
  String ->
  String ->
  String ->
  Int ->
  Option String ->
  Option Int ->
  List String ->
  (Bool, Bool) ->
  <IO> (Bool, Bool)
testFilesGo _ _ _ _ _ _ _ _ [] acc = acc
testFilesGo engines report _ _ stdlibDir cases filterOpt seedOpt files acc =
  let medaka = executablePath ()
  let childArgvs =
    map (testChildArgs engines report cases filterOpt seedOpt) files
  let jobs = testJobs ()
  let groups = perfRow "test-group" "build" (_ =>
    openGroupWalk medaka engines filterOpt stdlibDir jobs files)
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
  let (failedSoFar, seenSoFar) = acc
  let (WalkOutcome failed seen notMissed) =
    if jobs <= 1 then
      testFilesSerial
        "env"
        files
        argvs
        (WalkOutcome failedSoFar seenSoFar False)
    else
      testFilesReport
        files
        (runCommandBatch "env" jobs argvs)
        (WalkOutcome failedSoFar seenSoFar False)
  closeGroupWalk groups
  -- With `--filter`, a directory run fails when no file matched anything: a
  -- file whose tests all miss the filter is not a failure, but a filter that
  -- misses every file is as much an error as it is for a single file.
  (failed || isSome filterOpt && not notMissed, seen)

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
data WalkOutcome = WalkOutcome {
  walkFailed : Bool,
  walkSeed : Bool,
  walkNotMissed : Bool,
}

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
  let one =
    testFilesReport [f] [runCommand medaka argv] (WalkOutcome False False False)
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
(DUse false (UseGroup ("tools" "target_parse") ((mem "parseTargetResult" false) (mem "targetRaw" false) (mem "targetDesugared" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResError" false) (mem "ResolvedProgram" false) (mem "TrustClasses" false) (mem "internalGuardFor" false) (mem "openWalk" false) (mem "ownClasses" false) (mem "resErrorLoc" false) (mem "resolveFile" false) (mem "ResolveWalk" false) (mem "resolveGraph" false) (mem "resolveLastAgain" false) (mem "resolveProgramG2" false) (mem "resolvedCore" false) (mem "resolvedErrorsByFile" false) (mem "resolvedErrorsByModule" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedCachedSourcesNotesE" false) (mem "stdlibOwnership" false) (mem "dropPathTriple" false) (mem "modIdToPath" false) (mem "loadErrorMessage" false) (mem "LoadError" true) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false) (mem "canonicalPathId" false) (mem "readDeps" false) (mem "findProjectRoot" false) (mem "findProjectRootOrSelf" false) (mem "readSource" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "EntryTrust" true) (mem "entryTrust" false) (mem "heldEntryTrust" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "readPreludeSources" false) (mem "defaultMedakaRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "loadPreludeElab" false) (mem "treesLoaded" false) (mem "seedStdlibTreeFiles" false) (mem "shippedModuleParser" false) (mem "shippedInputs" false) (mem "withHeldPrelude" false) (mem "FileVerdict" false) (mem "SideFile" true) (mem "PreludeInputs" true) (mem "staleLine" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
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
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "withPrinted" false) (mem "withoutPrinted" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "buildSynthResults" false) (mem "buildSynthDecls" false) (mem "withLineErrors" false) (mem "buildDetailsFrom" false) (mem "doctestFailSuffix" false) (mem "hasUseDecls" false) (mem "printDoctestDetails" false) (mem "runDetails" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "exampleExpected" false) (mem "exampleInput" false) (mem "exampleLabel" false) (mem "exampleLine" false) (mem "synthBinderName" false) (mem "exResultJsonFields" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "runNativeTests" false) (mem "testsHeldByGroup" false))))
(DUse false (UseGroup ("tools" "test_groups") ((mem "closeGroupWalk" false) (mem "groupWalkEnv" false) (mem "openGroupWalk" false))))
(DUse false (UseGroup ("tools" "native_props") ((mem "propLines" false) (mem "runNativePlannedPropRequests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "NativePropLeaf" false) (mem "runMergedNativeArms" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "probeBackendOf" false) (mem "probeBackendReady" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanModule" true) (mem "CustomPlan" true) (mem "GenPlan" false) (mem "PlanEnv" false) (mem "PlanError" true) (mem "PlanErrorReason" true) (mem "customPlansReachable" false) (mem "planErrorText" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false) (mem "runAllPlannedPropRequestsResults" false) (mem "preparePlannedPropRequests" false) (mem "runPreparedPropRequestsResults" false) (mem "streamPreparedPropRequests" false) (mem "PreparedPropRequest" true) (mem "PropHelper" true) (mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" true) (mem "filterProps" false) (mem "filterPropsByName" false) (mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false) (mem "propSeedValue" false))))
(DUse false (UseGroup ("tools" "prop_helpers") ((mem "PropHelpers" true) (mem "propHelpersForPlans" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRequest" true) (mem "EvalWorkerRows" true) (mem "emitEvalPropPrepared" false) (mem "emitEvalPropRow" false) (mem "emitEvalTestRow" false) (mem "emitEvalPropRows" false) (mem "emitEvalPropEnd" false) (mem "decodeEvalPropRows" false) (mem "decodeEvalPropPrefix" false) (mem "propFailureKindJson" false) (mem "startEvalPropWorker" false) (mem "takeEvalPropBootstrap" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "abortLine" false) (mem "testSeedRef" false) (mem "testPolicyRef" false) (mem "policyFlagArgs" false) (mem "seedAssignments" false) (mem "runUnderSeed" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "readPolicy" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "PinIndex" false) (mem "PinKind" true) (mem "TestExpectedFailure" true) (mem "TestPin" false) (mem "buildPinIndex" false) (mem "pinFromIndex" false) (mem "validatePinNames" false))))
(DUse false (UseGroup ("tools" "test_pins_io") ((mem "loadPinContext" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradeProps" false) (mem "gradeTests" false) (mem "gradedPropPassed" false) (mem "gradedTestPassed" false) (mem "gradedPropRaw" false) (mem "gradedTestRaw" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "gradedTestStatus" false) (mem "gradedTestRawStatus" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "test_record") ((mem "noteTestSources" false))))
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
(DTypeSig true "runTest" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))))
(DFunDef false "runTest" ((PVar "engines") (PVar "report") (PVar "runtimeP") (PVar "coreP") (PVar "target") (PVar "roots") (PVar "cases") (PVar "filterOpt")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "besideRuntime") (EVar "runtimeP")) (EVar "coreP"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `core.mdk` must be the one beside `runtime.mdk`, got `")) (EApp (EVar "$core.display") (EVar "coreP"))) (ELit (LString "`"))))) (DoExpr (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EVar "engines")) (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "renderTestReportError") (EVar "failure")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestUnderProfile") (EVar "engines")) (EVar "report")) (EVar "runtimeP")) (EVar "target")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prepareTarget" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Unit")))))))
(DFunDef false "prepareTarget" ((PVar "engines") (PVar "stdlibDir") (PVar "target")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le")))) (arm (PCon "None") () (EMatch (EApp (EVar "enginesReady") (EVar "engines")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EVar "engineNotReady") (EVar "target")) (EVar "m"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "target")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))
(DTypeSig false "enginesReady" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "enginesReady" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "enginesReady" ((PCons (PVar "engine") (PVar "rest"))) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendReady") (EVar "backend"))) (ELam (PWild) (EApp (EVar "enginesReady") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "enginesReady") (EVar "rest")))))
(DTypeSig false "engineNotReady" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "engineNotReady" ((PVar "target") (PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: medaka test ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))
(DTypeSig false "besideRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "besideRuntime" ((PVar "runtimeP") (PVar "coreP")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "coreP")) (ELit (LString "core.mdk"))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "coreP"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "runtimeP"))))))
(DTypeSig false "runTestUnderProfile" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))))
(DFunDef false "runTestUnderProfile" ((PVar "engines") (PVar "report") (PVar "runtimeP") (PVar "target") (PVar "roots") (PVar "cases") (PVar "filterOpt")) (EMatch (EApp (EVar "readPreludeSources") (EApp (EVar "dirOf") (EVar "runtimeP"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "prelude")) () (EMatch (EApp (EVar "readSource") (EVar "target")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "tsrc")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "tsrc")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "tsrc")) (EVar "target")) (EApp (EApp (EVar "parseErrDiag") (EVar "target")) (EVar "e"))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "userDecls") (EApp (EVar "targetDesugared") (EVar "tsrc"))) (DoLet false false (PVar "exempt") (EBinOp "&&" (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc")) (EApp (EVar "not") (EApp (EVar "typecheckFirst") (EVar "engines"))))) (DoExpr (EApp (EApp (EApp (EVar "exemptNotice") (EVar "exempt")) (EVar "target")) (EVar "userDecls"))) (DoExpr (EMatch (EApp (EApp (EVar "pinIndexForTarget") (EVar "target")) (EVar "userDecls")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PTuple (PVar "file") (PVar "index"))) () (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "True")) (EVar "prelude"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveAll") (EVar "engines")) (EVar "report")) (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnRuntimeSrc"))) (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc"))) (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "userDecls")) (EVar "exempt")) (EVar "file")) (EVar "index")))))))))))))))
(DTypeSig false "holdTestPrelude" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "holdTestPrelude" ((PVar "report") (PVar "inputs")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "inputs"))) (DoLet false false (PVar "first") (EApp (EVar "not") (EApp (EVar "treesLoaded") (ELit LUnit)))) (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeElab") (EVar "inputs"))) (DoExpr (EIf (EBinOp "&&" (EVar "report") (EVar "first")) (EBlock (DoExpr (EApp (EVar "reportTestTrees") (EVar "verdict"))) (DoExpr (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "inputs")))))) (ELit LUnit)))))
(DTypeSig false "reportTestTrees" (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestTrees" ((PVar "verdict")) (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EVar "verdict"))))
(DTypeSig false "reportTestLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestLine" () (EApp (EApp (EVar "reportStaleLine") (EVar "failWith")) (EVar "None")))
(DTypeSig false "testDriveInputs" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DriveInputs"))))
(DFunDef false "testDriveInputs" ((PVar "sibling") (PVar "coreDecls")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "withHeldPrelude") (EVar "coreDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)))) (DoExpr (ERecordUpdate (EVar "held") ((fa "diSibling" (EVar "sibling")))))))
(DTypeSig false "pinIndexForTarget" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "PinIndex")))))))
(DFunDef false "pinIndexForTarget" ((PVar "target") (PVar "userDecls")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadPinContext") (EVar "target"))) (ELam ((PVar "context")) (ELet false (PVar "names") (EApp (EApp (EApp (EApp (EVar "validatePinNames") (EFieldAccess (EVar "context") "contextPins")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "propNamesOf") (EVar "userDecls"))) (EApp (EVar "testNamesOf") (EVar "userDecls"))) (EApp (EApp (EVar "$core.andThen") (EVar "names")) (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PVar "index")) (ETuple (EFieldAccess (EVar "context") "contextFile") (EVar "index")))) (EApp (EVar "buildPinIndex") (EFieldAccess (EVar "context") "contextPins")))))))))
(DTypeSig false "typecheckExempt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "typecheckExempt" ((PVar "target") (PVar "userDecls") (PVar "tsrc")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EVar "targetExamples") (EVar "tsrc"))) (EVar "False") (EIf (EApp (EVar "isNewVehiclePath") (EVar "target")) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EVar "hasProps") (EVar "userDecls")) (EApp (EVar "hasTests") (EVar "userDecls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isNewVehiclePath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isNewVehiclePath" ((PVar "target")) (EIf (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "hasVehicleSegment") (EVar "canon")) (EApp (EVar "underProjectTestDir") (EVar "canon"))) (EApp (EVar "underMedakaRepoTestDir") (EVar "canon"))))) (EVar "False")))
(DTypeSig false "hasVehicleSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasVehicleSegment" ((PVar "path")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterList") (ELam ((PVar "seg")) (EBinOp "||" (EBinOp "==" (EVar "seg") (ELit (LString "compiler"))) (EBinOp "==" (EVar "seg") (ELit (LString "stdlib")))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "path")))))
(DTypeSig false "underProjectTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underProjectTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "d"))) (EVar "False")))))
(DTypeSig false "underMedakaRepoTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underMedakaRepoTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "d"))) (ELit (LString "compiler/medaka.toml"))))))))
(DTypeSig false "exemptNotice" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "exemptNotice" ((PCon "False") PWild PWild) (ELit LUnit))
(DFunDef false "exemptNotice" ((PCon "True") (PVar "target") (PVar "userDecls")) (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "typecheckSkipNotice") (EVar "target")) (EVar "userDecls"))))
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
(DTypeSig false "singleFileGateParts" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "TestPair")))))))))))))))
(DFunDef false "singleFileGateParts" ((PCon "True") (PVar "runtimeDecls") (PVar "coreDecls") PWild PWild (PVar "stdlibDir") (PVar "target") (PVar "tsrc") PWild PWild) (EBlock (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "guard") (EApp (EApp (EVar "internalGuardFor") (EFieldAccess (EVar "trust") "etTrusted")) (EFieldAccess (EVar "trust") "etClass"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "resolveProgramG2") (EVar "guard")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EApp (EVar "targetDesugared") (EVar "tsrc"))) (arm (PList) () (ETuple (EVar "None") (EVar "None"))) (arm (PVar "errs") () (ETuple (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EVar "errs"))))))) (EVar "None")))))))
(DFunDef false "singleFileGateParts" ((PCon "False") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "userDecls")) (EBlock (DoLet false false (PVar "rootId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "target"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singlePairDrive") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EApp (EApp (EVar "frontUserDecls") (EVar "d")) (EVar "userDecls"))) (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EVar "coreDecls"))) (fa "fiAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "fiTrusted" (EListLit)) (fa "fiClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass"))) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontNamedFile") (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EVar "rootId")) (fa "fnStampedUnder" (ELit (LString "")))))) (ETuple (ELit (LString "")) (ELit (LString "")) (EApp (EVar "targetRaw") (EVar "tsrc"))))))))))) (DoLet false false (PVar "diags") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))) (ETuple (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EVar "diags"))))) (EVar "None")) (ETuple (EVar "None") (EFieldAccess (EVar "front") "foDriven"))))))
(DTypeSig false "singleFileGate" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "TestPair")))))))))))))))
(DFunDef false "singleFileGate" ((PVar "exempt") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "userDecls")) (EBlock (DoLet false false (PTuple (PVar "err") (PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleFileGateParts") (EVar "exempt")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "rsrc")) (EVar "csrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "userDecls"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "gateRefusal") (EVar "exempt")) (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc"))) (EVar "target"))) (EVar "err")) (EVar "held")))))
(DTypeSig false "livePreludeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "livePreludeOf" ((PVar "coreDecls") (PVar "userDecls")) (EIf (EApp (EVar "programIsCore") (EVar "userDecls")) (EListLit) (EVar "coreDecls")))
(DTypeSig false "resolveSingle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram"))))))
(DFunDef false "resolveSingle" ((PVar "runtimeDecls") (PVar "livePrelude") (PVar "rootId") (PVar "decls")) (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "livePrelude"))) (EVar "rootId")) (EVar "decls")))
(DTypeSig false "singleRootScope" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))))
(DFunDef false "singleRootScope" ((PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls")) (EBlock (DoLet false false (PVar "rootId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (EVar "rootId") (EVar "target"))))) (DoExpr (ETuple (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EVar "userDecls")) (EVar "rootId")))))
(DTypeSig false "frontUserDecls" (TyFun (TyCon "FrontDriveIn") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "frontUserDecls" ((PVar "d") (PVar "fallback")) (EMatch (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved")) (arm (PCons (PTuple PWild (PVar "decls")) PWild) () (EVar "decls")) (arm (PList) () (EVar "fallback"))))
(DTypeSig false "singlePairDrive" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "TestPair") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))))
(DFunDef false "singlePairDrive" ((PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EApp (EApp (EVar "singleRootScope") (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))) (DoLet false false (PVar "rawM") (EListLit (ETuple (EVar "rootId") (EVar "userDecls")))) (DoLet false false (PVar "driven") (EIf (EApp (EVar "programIsCore") (EVar "userDecls")) (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EVar "runtimeDecls")) (EVar "livePrelude")) (EVar "rootId")) (EVar "userDecls")) (EVar "resolved"))) (DoLet false false (PTuple (PTuple (PVar "coreM") (PVar "modsM")) (PVar "factsM") PWild (PVar "report") (PVar "outputs")) (EApp (EApp (EVar "elaborateModulesMangledReport") (EApp (EApp (EVar "valueMainCandidate") (EVar "coreDecls")) (EVar "rawM"))) (EVar "driven"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TestPair") (EVar "runtimeDecls")) (EVar "livePrelude")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "report") (EVar "outputs")))))
(DTypeSig false "singleDoctestPhase" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "singleDoctestPhase" ((PVar "phase")) (EBlock (DoLet false false (PVar "paths") (EUnOp "!" (EVar "modulePathMap"))) (DoLet false false (PVar "result") (EApp (EVar "phase") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "paths"))) (DoExpr (EVar "result"))))
(DTypeSig false "gatedDrive" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TrustClasses") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ElabResult"))))))))))))))))
(DFunDef false "gatedDrive" ((PVar "stdlibDir") (PVar "sibling") (PVar "trusted") (PVar "classes") (PVar "rsrc") (PVar "csrc") (PVar "chainKey") (PVar "sources") (PVar "mods") (PVar "written") (PVar "drive")) (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (ELam ((PVar "d")) (EApp (EVar "drive") (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)) ((fa "diSibling" (EVar "sibling"))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EApp (EApp (EApp (EVar "DriveUnblockedOf") (EVar "chainKey")) (EVar "NoSteps")) (EVar "written"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (ETuple (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EFieldAccess (EVar "front") "foDiags")) (EFieldAccess (EVar "front") "foDriven")))))
(DTypeSig false "loadGate" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError")))))))
(DFunDef false "loadGate" ((PVar "stdlibDir") (PVar "target") (PVar "le")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le"))))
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
(DTypeSig false "gateRefusal" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "TestReportError") (TyCon "String"))))))
(DFunDef false "gateRefusal" ((PVar "exempt") (PVar "exemptClass") (PVar "target") (PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "renderTestReportError") (EVar "err"))) (DoExpr (EIf (EBinOp "||" (EVar "exempt") (EBinOp "&&" (EVar "exemptClass") (EApp (EVar "namesAlone") (EVar "err")))) (EApp (EApp (EVar "nameGateFail") (EVar "target")) (EVar "text")) (EApp (EApp (EVar "typecheckGateFail") (EVar "target")) (EVar "text"))))))
(DTypeSig false "namesAlone" (TyFun (TyCon "TestReportError") (TyCon "Bool")))
(DFunDef false "namesAlone" ((PCon "TestSetupError" PWild)) (EVar "False"))
(DFunDef false "namesAlone" ((PCon "TestDiagnosticError" (PVar "triples"))) (EMatch (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples"))) (arm (PList) () (EVar "False")) (arm (PVar "errors") () (EApp (EApp (EVar "all") (EVar "isNameDiag")) (EVar "errors")))))
(DTypeSig false "isNameDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameDiag" ((PCon "Diag" PWild (PVar "ident") PWild PWild PWild PWild)) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "ident")) (ELit (LString "resolve"))))
(DTypeSig false "exemptResolveGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError"))))))))
(DFunDef false "exemptResolveGate" ((PVar "stdlibDir") (PVar "sources") (PVar "mods") (PVar "written")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EVar "errs"))))) (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "written"))))))
(DTypeSig false "examplesResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))))
(DFunDef false "examplesResolved" ((PVar "walk") (PVar "written") (PVar "stdlibDir") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EApp (EVar "examplesJudged") (EVar "stdlibDir")) (EVar "examples")) (EVar "synthResults")) (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written"))))
(DTypeSig false "injectedResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "injectedResolved" (PWild (PVar "written") (PList)) (EVar "written"))
(DFunDef false "injectedResolved" ((PVar "walk") (PVar "written") (PVar "synthDecls")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedModules") (EVar "written"))) (arm (PCons (PTuple PWild (PVar "entryDecls")) PWild) () (EApp (EApp (EApp (EVar "resolveLastAgain") (EVar "walk")) (EVar "written")) (EBinOp "++" (EVar "entryDecls") (EVar "synthDecls")))) (arm (PList) () (EVar "written"))))
(DTypeSig false "singleExamplesResolved" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))))))
(DFunDef false "singleExamplesResolved" ((PVar "runtimeDecls") (PVar "coreDecls") (PVar "stdlibDir") (PVar "target") (PVar "roots") (PVar "userDecls") (PVar "examples")) (EBlock (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EVar "userDecls"))) (DoLet false false (PVar "synthResults") (EApp (EApp (EVar "buildSynthResults") (EVar "userDecls")) (EVar "examples"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "walk") (ERecordUpdate (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "livePrelude")) ((fa "rwAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "rwClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "examplesJudged") (EVar "stdlibDir")) (EVar "examples")) (EVar "synthResults")) (ELam ((PVar "synthDecls")) (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "target"))) (EBinOp "++" (EVar "userDecls") (EVar "synthDecls"))))))))
(DTypeSig false "examplesJudged" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "ResolvedProgram"))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyCon "ResolvedProgram")))))))))
(DFunDef false "examplesJudged" ((PVar "stdlibDir") (PVar "examples") (PVar "synthResults") (PVar "resolve")) (EMatch (EApp (EVar "buildSynthDecls") (EVar "synthResults")) (arm (PList) () (ETuple (EVar "synthResults") (EVar "None"))) (arm (PVar "synthDecls") () (EBlock (DoLet false false (PVar "resolved") (EApp (EVar "resolve") (EVar "synthDecls"))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EVar "withLineErrors") (EApp (EApp (EVar "resErrorLines") (EVar "examples")) (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EVar "entryResErrors") (EVar "resolved"))))) (EVar "examples")) (EVar "synthResults"))) (DoLet false false (PVar "whole") (EBinOp "==" (EApp (EApp (EVar "map") (EVar "isOk")) (EVar "judged")) (EApp (EApp (EVar "map") (EVar "isOk")) (EVar "synthResults")))) (DoExpr (ETuple (EVar "judged") (EIf (EVar "whole") (EApp (EVar "Some") (EVar "resolved")) (EVar "None"))))))))
(DTypeSig false "entryResErrors" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "entryResErrors" ((PVar "resolved")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedErrorsByModule") (EVar "resolved"))) (arm (PCons (PTuple PWild (PVar "errs")) PWild) () (EVar "errs")) (arm (PList) () (EListLit))))
(DTypeSig false "resErrorLines" (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "resErrorLines" ((PVar "examples") (PVar "errs")) (EBlock (DoLet false false (PVar "located") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EListLit (ETuple (EVar "line") (EApp (EVar "resErrorText") (EVar "e"))))) (arm (PCon "None") () (EListLit))))) (EVar "errs"))) (DoLet false false (PVar "unlocated") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "ex")) (ETuple (EApp (EVar "exampleLine") (EVar "ex")) (EApp (EVar "resErrorText") (EVar "e"))))) (EVar "examples")))))) (EVar "errs"))) (DoExpr (EApp (EVar "firstMessagePerLine") (EBinOp "++" (EVar "located") (EVar "unlocated"))))))
(DTypeSig false "resErrorText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorText" ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error: ")) (EApp (EVar "$core.display") (EApp (EVar "resDiagText") (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "typecheckSkipNotice" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "typecheckSkipNotice" ((PVar "target") (PVar "userDecls")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: typechecking was skipped for ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": it declares "))) (EApp (EVar "$core.display") (EApp (EVar "skipReasonDecls") (EVar "userDecls")))) (ELit (LString " and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`"))))
(DTypeSig false "compiledBuildName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyApp (TyCon "Option") (TyCon "Engine"))))
(DFunDef false "compiledBuildName" ((PVar "engines")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "NativeProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngNative")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "WasmProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngWasm")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "VmProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngVm")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "skipReasonDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "skipReasonDecls" ((PVar "userDecls")) (EIf (EBinOp "&&" (EApp (EVar "hasTests") (EVar "userDecls")) (EApp (EVar "hasProps") (EVar "userDecls"))) (ELit (LString "`test \"…\"` and `prop \"…\"` decls")) (EIf (EApp (EVar "hasTests") (EVar "userDecls")) (ELit (LString "`test \"…\"` decls")) (EIf (EVar "otherwise") (ELit (LString "`prop \"…\"` decls")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "filterMatchedNothing" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))))
(DFunDef false "filterMatchedNothing" ((PCon "None") PWild PWild) (EVar "False"))
(DFunDef false "filterMatchedNothing" ((PVar "filterOpt") (PVar "tsrc") (PVar "userDecls")) (EBinOp "==" (EApp (EApp (EApp (EVar "selectedCounts") (EVar "filterOpt")) (EVar "tsrc")) (EVar "userDecls")) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))))
(DTypeSig true "selectedCounts" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "selectedCounts" ((PVar "filterOpt") (PVar "tsrc") (PVar "userDecls")) (ETuple (EApp (EVar "listLen") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EVar "tsrc")))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "userDecls")))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EVar "nativeRawTests") (EVar "tsrc"))))))
(DData Private "TestPair" () ((variant "TestPair" (ConPos (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ProgramFacts"))) (variant "TestPairErr" (ConPos (TyCon "String")))) ())
(DData Private "HelperValidation" () ((variant "HelperValidation" (ConPos (TyCon "TestPair") (TyApp (TyCon "List") (TyCon "PropHelper")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DData Private "DoctestTrees" () ((variant "DtPair" (ConPos (TyCon "TestPair"))) (variant "DtSingle" (ConPos (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))) ())
(DTypeAlias false "Prepared" () (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "TestPair"))))
(DData Private "MultiRequest" () ((variant "MultiRequest" (ConNamed (field "mrStdlibDir" (TyCon "String")) (field "mrShipped" (TyApp (TyCon "Option") (TyCon "PreludeInputs"))) (field "mrRuntimeSrc" (TyCon "String")) (field "mrCoreSrc" (TyCon "String")) (field "mrTarget" (TyCon "String")) (field "mrRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "mrExempt" (TyCon "Bool")) (field "mrExemptClass" (TyCon "Bool")) (field "mrTreesUnread" (TyCon "Bool")) (field "mrInjectDoctests" (TyCon "Bool")) (field "mrExamples" (TyApp (TyCon "List") (TyCon "Example"))) (field "mrSynthResults" (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))) (field "mrHeld" (TyCon "Bool"))))) ())
(DTypeSig false "multiRequestOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyCon "MultiRequest"))))))))
(DFunDef false "multiRequestOf" ((PVar "stdlibDir") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "roots") (PVar "exempt")) (ERecordCreate "MultiRequest" ((fa "mrStdlibDir" (EVar "stdlibDir")) (fa "mrShipped" (EVar "None")) (fa "mrRuntimeSrc" (EVar "rsrc")) (fa "mrCoreSrc" (EVar "csrc")) (fa "mrTarget" (EVar "target")) (fa "mrRoots" (EVar "roots")) (fa "mrExempt" (EVar "exempt")) (fa "mrExemptClass" (EVar "exempt")) (fa "mrTreesUnread" (EVar "False")) (fa "mrInjectDoctests" (EVar "False")) (fa "mrExamples" (EListLit)) (fa "mrSynthResults" (EListLit)) (fa "mrHeld" (EVar "False")))))
(DTypeSig false "heldByGroup" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "heldByGroup" ((PList (PVar "engine")) (PCon "None") (PVar "target") (PVar "tsrc")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EBinOp "&&" (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EApp (EApp (EApp (EApp (EVar "testsHeldByGroup") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EApp (EVar "nativeRawTests") (EVar "tsrc"))))) (arm (PCon "None") () (EVar "False"))))
(DFunDef false "heldByGroup" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "prepareMultiParts" (TyFun (TyCon "MultiRequest") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyCon "Prepared") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "prepareMultiParts" ((PVar "request")) (EBlock (DoLet false false (PVar "target") (EFieldAccess (EVar "request") "mrTarget")) (DoLet false false (PVar "roots") (EFieldAccess (EVar "request") "mrRoots")) (DoLet false false (PVar "exempt") (EFieldAccess (EVar "request") "mrExempt")) (DoLet false false (PVar "injectDoctests") (EFieldAccess (EVar "request") "mrInjectDoctests")) (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "request") "mrRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "request") "mrCoreSrc")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "request") "mrStdlibDir")) (DoLet false false (PTuple (PVar "loaded") (PVar "sources")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-load"))) (EVar "target")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesNotesE") (EApp (EApp (EVar "shippedModuleParser") (ELam ((PVar "msg")) (EApp (EVar "reportTestLine") (EApp (EVar "Some") (EVar "msg"))))) (EFieldAccess (EVar "request") "mrShipped"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (ELam (PWild) (EVar "None"))) (EVar "target")) (EVar "roots"))))) (DoExpr (EApp (EVar "noteTestSources") (EVar "sources"))) (DoExpr (EMatch (EVar "loaded") (arm (PCon "Err" (PVar "le")) () (ETuple (EApp (EApp (EApp (EVar "loadGate") (EVar "stdlibDir")) (EVar "target")) (EVar "le")) (EApp (EVar "preparedPair") (EApp (EVar "TestPairErr") (EApp (EVar "loadErrorMessage") (EVar "le")))) (EFieldAccess (EVar "request") "mrSynthResults"))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods")))) (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "graphTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "False")) (EVar "trusted")) (EVar "classes")) (EVar "sibling")) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PTuple (PVar "resolved") (PVar "injectedProgram")) (EApp (EApp (EApp (EApp (EApp (EVar "examplesResolved") (EVar "walk")) (EVar "written")) (EVar "stdlibDir")) (EFieldAccess (EVar "request") "mrExamples")) (EFieldAccess (EVar "request") "mrSynthResults"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EVar "exempt") (EFieldAccess (EVar "request") "mrHeld")) (EFieldAccess (EVar "request") "mrTreesUnread")) (EApp (EVar "not") (EVar "injectDoctests"))) (ETuple (EApp (EApp (EApp (EApp (EVar "exemptResolveGate") (EVar "stdlibDir")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EApp (EVar "preparedPair") (EVar "unreadTrees")) (EVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "gate") (PVar "prepared")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (EIf (EVar "injectDoctests") (ELit (LString "check")) (ELit (LString "elaborate")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateFor") (EVar "request")) (EVar "walk")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EApp (EVar "buildSynthDecls") (EVar "resolved"))) (EVar "injectedProgram"))))) (DoExpr (ETuple (EVar "gate") (EVar "prepared") (EVar "resolved"))))))))))))
(DTypeSig false "prepareMulti" (TyFun (TyCon "MultiRequest") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Prepared") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "prepareMulti" ((PVar "request")) (EBlock (DoLet false false (PTuple (PVar "gate") (PVar "prepared") (PVar "resolved")) (EApp (EVar "prepareMultiParts") (EVar "request"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "gateRefusal") (EFieldAccess (EVar "request") "mrExempt")) (EFieldAccess (EVar "request") "mrExemptClass")) (EFieldAccess (EVar "request") "mrTarget"))) (EVar "gate")) (EVar "prepared") (EVar "resolved")))))
(DTypeSig false "elaborateFor" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyCon "Prepared")))))))))))
(DFunDef false "elaborateFor" ((PVar "request") (PVar "walk") (PVar "sources") (PVar "mods") (PVar "written") (PVar "synthDecls") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "request") "mrStdlibDir")) (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "request") "mrRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "request") "mrCoreSrc")) (DoLet false false (PVar "target") (EFieldAccess (EVar "request") "mrTarget")) (DoLet false false (PVar "roots") (EFieldAccess (EVar "request") "mrRoots")) (DoLet false false (PVar "exempt") (EFieldAccess (EVar "request") "mrExempt")) (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoExpr (EIf (EFieldAccess (EVar "request") "mrInjectDoctests") (EBlock (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (DoLet false false (PVar "drive") (EApp (EApp (EApp (EApp (EVar "recordingTestDrive") (EVar "request")) (EVar "sibling")) (EVar "chainKey")) (EVar "mods"))) (DoLet false false (PVar "gate") (EIf (EVar "exempt") (EVar "None") (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "stdlibDir")) (EVar "sibling")) (EFieldAccess (EVar "walk") "rwTrusted")) (EFieldAccess (EVar "walk") "rwClasses")) (EVar "rsrc")) (EVar "csrc")) (EVar "chainKey")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EApp (EVar "drive") (EApp (EApp (EVar "valueMainCandidate") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (ETuple (EVar "gate") (ELam (PWild) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "injected"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "forceInjected") (EVar "walk")) (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) (EVar "drive")) (EVar "mods")) (EVar "synthDecls")) (EVar "written")) (EVar "injectedProgram")))))))) (EBlock (DoLet false false (PVar "rawModules") (EApp (EVar "desugaredModPairs") (EVar "mods"))) (DoLet false false (PVar "drive") (EApp (EApp (EApp (EVar "oneShotElab") (EVar "request")) (EVar "mods")) (EVar "sibling"))) (DoExpr (EIf (EVar "exempt") (EMatch (EApp (EApp (EApp (EApp (EVar "exemptResolveGate") (EVar "stdlibDir")) (EVar "sources")) (EVar "mods")) (EVar "written")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "elaborated") PWild PWild) (EApp (EVar "drive") (EVar "written"))) (DoExpr (ETuple (EVar "None") (EApp (EVar "preparedPair") (EApp (EApp (EApp (EApp (EApp (EVar "pairOfElab") (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) (EVar "rawModules")) (EVar "elaborated"))))))) (arm (PVar "refused") () (ETuple (EVar "refused") (EApp (EVar "preparedPair") (EVar "unelaboratedTrees"))))) (EBlock (DoLet false false (PTuple (PVar "gate") (PVar "elaborated")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "stdlibDir")) (EVar "sibling")) (EFieldAccess (EVar "walk") "rwTrusted")) (EFieldAccess (EVar "walk") "rwClasses")) (EVar "rsrc")) (EVar "csrc")) (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "drive"))) (DoExpr (ETuple (EVar "gate") (EApp (EVar "preparedPair") (EApp (EApp (EApp (EVar "option") (EVar "unelaboratedTrees")) (EApp (EApp (EApp (EApp (EVar "pairOfElab") (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) (EVar "rawModules"))) (EVar "elaborated")))))))))))))
(DTypeSig false "oneShotElab" (TyFun (TyCon "MultiRequest") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "oneShotElab" ((PVar "request") (PVar "mods") (PVar "sibling") (PVar "resolved")) (EBlock (DoLet false false (PVar "coreDecls") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "decls") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PVar "valueMain") (EApp (EApp (EVar "valueMainCandidate") (EVar "coreDecls")) (EVar "decls"))) (DoLet false false (PVar "inputs") (EApp (EApp (EVar "testDriveInputs") (EVar "sibling")) (EVar "coreDecls"))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "mods")) (EVar "resolved"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "savedTreeKeys") (EApp (EVar "omKeys") (EVar "seeded"))) (EVar "mods")) (EVar "resolved")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "inputs")) (EVar "valueMain")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved")))))))
(DTypeSig false "seedTestTrees" (TyFun (TyCon "MultiRequest") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "seedTestTrees" ((PVar "request") (PVar "mods") (PVar "resolved")) (EMatch (EFieldAccess (EVar "request") "mrShipped") (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "prelude")) () (EBlock (DoLet false false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EFieldAccess (EVar "request") "mrTarget")) (EFieldAccess (EVar "request") "mrRoots")) (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "seedStdlibTreeFiles") (EVar "failWith")) (EVar "prelude")) (EVar "owned")) (EVar "mods")) (EApp (EVar "resolvedModules") (EVar "resolved"))))))))
(DTypeSig false "pairOfElab" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ElabResult") (TyCon "TestPair")))))))
(DFunDef false "pairOfElab" ((PVar "sibling") (PVar "rsrc") (PVar "csrc") (PVar "modules") (PVar "elaborated")) (EMatch (EVar "elaborated") (arm (PRec "ElabResult" ((rf "erCore" (PVar "coreE")) (rf "erModules" (PVar "modulesE"))) true) () (EApp (EApp (EApp (EApp (EApp (EVar "uncurryPair") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (EVar "modules")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EVar "sibling")) (ETuple (EVar "coreE") (EVar "modulesE")))) (EApp (EApp (EVar "withSibling") (EVar "sibling")) (EApp (EVar "factsOfElab") (EVar "elaborated")))))))
(DTypeSig false "unelaboratedTrees" (TyCon "TestPair"))
(DFunDef false "unelaboratedTrees" () (EApp (EVar "TestPairErr") (ELit (LString "medaka test: internal error: a graph resolve rejected has no elaborated trees"))))
(DTypeAlias false "TestTreeDrive" () (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DTypeSig false "recordingTestDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "TestTreeDrive"))))))
(DFunDef false "recordingTestDrive" ((PVar "request") (PVar "sibling") (PVar "chainKey") (PVar "mods")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PVar "keys") (EMatch (EFieldAccess (EVar "held") "value") (arm (PCon "Some" (PVar "before")) () (EVar "before")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "mods")) (EVar "resolved"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "RecordingWithTrees") (EFieldAccess (EApp (EVar "graphIdOf") (EVar "mods")) "giSteps")) (EVar "seeded"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "held")) (EApp (EVar "Some") (EVar "first")))) (DoExpr (EVar "first")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EApp (EApp (EVar "testDriveInputs") (EVar "sibling")) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EVar "valueMain")) (EVar "chainKey")) (EVar "keys")) (EVar "resolved"))))))))
(DTypeSig false "preparedPair" (TyFun (TyCon "TestPair") (TyCon "Prepared")))
(DFunDef false "preparedPair" ((PVar "pair")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EVar "omEmpty"))) (DoExpr (EVar "pair")))))
(DTypeSig false "injectedExampleDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "injectedExampleDiags" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "exampleDiagLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "exampleDiagLines" ((PVar "perMod")) (EMatch (EApp (EVar "reverseL") (EVar "perMod")) (arm (PCons (PTuple PWild (PTuple (PVar "errs") PWild)) PWild) () (EApp (EVar "firstMessagePerLine") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "TcDiag" PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (PVar "msg") PWild PWild) () (EListLit (ETuple (EVar "line") (EVar "msg")))) (arm PWild () (EListLit))))) (EVar "errs")))) (arm (PList) () (EVar "omEmpty"))))
(DTypeSig false "firstMessagePerLine" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "firstMessagePerLine" ((PVar "lineMsgs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "line") (PVar "msg"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "line"))) (EVar "msg")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "lineMsgs")))
(DTypeSig false "forceInjected" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TestTreeDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyCon "TestPair"))))))))))))
(DFunDef false "forceInjected" ((PVar "walk") (PVar "sibling") (PVar "rsrc") (PVar "csrc") (PVar "drive") (PVar "mods") (PVar "synthDecls") (PVar "written") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "injected") (EApp (EApp (EVar "injectIntoLast") (EVar "synthDecls")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PVar "resolved") (EMatch (EVar "injectedProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written")) (EVar "synthDecls"))))) (DoLet false false (PTuple (PVar "elab") PWild PWild) (EApp (EApp (EVar "drive") (EVar "False")) (EVar "resolved"))) (DoExpr (EMatch (EVar "elab") (arm (PRec "ElabResult" ((rf "erPerModule" (PVar "perModule"))) true) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EApp (EVar "exampleDiagLines") (EVar "perModule")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pairOfElab") (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) (EVar "injected")) (EVar "elab")))))))))
(DTypeSig false "phaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Prepared") (TyEffect ("IO") None (TyCon "TestPair"))))))
(DFunDef false "phaseTrees" ((PVar "engines") (PVar "userDecls") (PVar "prepared")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EVar "userDecls")) (EVar "unreadTrees") (EApp (EVar "prepared") (ELit LUnit))))
(DTypeSig false "treesUnread" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "treesUnread" ((PVar "engines") (PVar "userDecls")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EVar "engines"))) (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls")))))
(DTypeSig false "hasInterpEngine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "hasInterpEngine" ((PList)) (EVar "False"))
(DFunDef false "hasInterpEngine" ((PCons (PCon "EngInterp") PWild)) (EVar "True"))
(DFunDef false "hasInterpEngine" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasInterpEngine") (EVar "rest")))
(DTypeSig false "unreadTrees" (TyCon "TestPair"))
(DFunDef false "unreadTrees" () (EApp (EVar "TestPairErr") (ELit (LString "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"))))
(DTypeSig false "uncurryPair" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyCon "ProgramFacts") (TyCon "TestPair")))))))
(DFunDef false "uncurryPair" ((PVar "runtimeDecls") (PVar "rawCore") (PVar "rawModules") (PTuple (PVar "core") (PVar "mods")) (PVar "facts")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TestPair") (EVar "runtimeDecls")) (EVar "rawCore")) (EVar "core")) (EVar "rawModules")) (EVar "mods")) (EVar "facts")))
(DTypeSig false "prepareSingle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "TestPair"))))))))
(DFunDef false "prepareSingle" ((PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "prepareSingleDiags") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))))
(DTypeSig false "prepareSingleDiags" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyCon "TestPair") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))))))
(DFunDef false "prepareSingleDiags" ((PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EApp (EApp (EVar "singleRootScope") (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))) (DoExpr (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "helperElaboration") (EVar "runtimeDecls")) (EVar "livePrelude")) (EListLit (ETuple (EVar "rootId") (EVar "userDecls")))) (EListLit)))))))
(DTypeSig false "perfRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))))
(DFunDef false "perfRow" ((PVar "label") (PVar "ops") (PVar "work")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EApp (EVar "perfEnabled") (ELit LUnit))) (EVar "label")) (EBinOp "-" (EApp (EVar "now") (ELit LUnit)) (EVar "t0"))) (EVar "ops"))) (DoExpr (EVar "result"))))
(DTypeSig false "planPropRequestsTimed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyTuple (TyCon "PlanEnv") (TyApp (TyCon "List") (TyCon "PreparedPropRequest"))))))))))
(DFunDef false "planPropRequestsTimed" ((PVar "root") (PVar "modules") (PVar "requests") (PVar "rootProps")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "prop-plan"))) (EVar "root")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "preparePlannedPropRequests") (EVar "root")) (EVar "modules")) (EVar "requests")) (EVar "rootProps")))))
(DTypeSig false "driveAll" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyCon "Bool")))))))))))))))))))
(DFunDef false "driveAll" ((PVar "engines") (PVar "report") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "userDecls") (PVar "exempt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "hasUseDecls") (EVar "userDecls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveMulti") (EVar "engines")) (EVar "report")) (EVar "rsrc")) (EVar "csrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "userDecls")) (EVar "exempt")) (EVar "file")) (EVar "index")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "gate") (PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleFileGate") (EVar "exempt")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "rsrc")) (EVar "csrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "userDecls"))) (DoExpr (EMatch (EVar "gate") (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "False")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveSingle") (EVar "engines")) (EVar "report")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "userDecls")) (EVar "held")) (EVar "file")) (EVar "index")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "driveMulti" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyCon "Bool")))))))))))))))))
(DFunDef false "driveMulti" ((PVar "engines") (PVar "report") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "userDecls") (PVar "exempt") (PVar "file") (PVar "index")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoLet false false (PVar "allExamples") (EApp (EVar "targetExamples") (EVar "tsrc"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EVar "allExamples"))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiRequestOf") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "roots")) (EVar "exempt")) ((fa "mrExemptClass" (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc"))) (fa "mrShipped" (EApp (EVar "Some") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))) (fa "mrTreesUnread" (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EVar "userDecls"))) (fa "mrInjectDoctests" (EBinOp "&&" (EApp (EVar "hasInterpEngine") (EVar "engines")) (EApp (EVar "isNonEmptyL") (EVar "allExamples")))) (fa "mrExamples" (EVar "examples")) (fa "mrSynthResults" (EApp (EApp (EVar "buildSynthResults") (EVar "userDecls")) (EVar "examples"))) (fa "mrHeld" (EApp (EApp (EApp (EApp (EVar "heldByGroup") (EVar "engines")) (EVar "filterOpt")) (EVar "target")) (EVar "tsrc"))))))) (DoExpr (EMatch (EVar "gated") (arm (PTuple (PCon "Some" (PVar "refusal")) PWild PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "False")))) (arm (PTuple (PCon "None") (PVar "prepared") (PVar "synthResults")) () (EIf (EApp (EApp (EApp (EVar "filterMatchedNothing") (EVar "filterOpt")) (EVar "tsrc")) (EVar "userDecls")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EVar "target"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PVar "pair") (EApp (EApp (EApp (EVar "phaseTrees") (EVar "engines")) (EVar "userDecls")) (EVar "prepared"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "engines")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "True")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (EApp (EVar "armAbortReport") (EVar "engines"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctestsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "engines")) (EVar "report")) (EApp (EVar "DtPair") (EVar "pair"))) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "PropsAndTests")) (EVar "engines")) (EVar "stdlibDir")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoLet false false (PTuple (PVar "propsOk") (PVar "propsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "engines")) (EVar "report")) (EVar "pair")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "testsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "engines")) (EVar "report")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EVar "engines")) (EVar "target")) (EListLit (EVar "doctestsTally") (EVar "propsTally") (EVar "testsTally")))) (DoExpr (EApp (EVar "seedHintUnless") (EBinOp "&&" (EBinOp "&&" (EVar "doctestsOk") (EVar "propsOk")) (EVar "testsOk")))))))))))
(DTypeSig false "driveSingle" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "TestPair")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyCon "Bool")))))))))))))))))
(DFunDef false "driveSingle" ((PVar "engines") (PVar "report") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "userDecls") (PVar "held") (PVar "file") (PVar "index")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EVar "tsrc")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "filterMatchedNothing") (EVar "filterOpt")) (EVar "tsrc")) (EVar "userDecls")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EVar "target"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PTuple (PVar "synthResults") (PVar "examplesProgram")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "stdlibDir")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "examples"))) (DoLet false false (PVar "laterPhases") (EBinOp "||" (EApp (EVar "hasProps") (EVar "userDecls")) (EApp (EVar "hasTests") (EVar "userDecls")))) (DoLet false false (PVar "trees") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EVar "engines")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "native")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "engines")) (EVar "trees")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "laterPhases")) (EVar "True")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (EApp (EVar "armAbortReport") (EVar "engines"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctestsTally")) (EApp (EVar "singleDoctestPhase") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "engines")) (EVar "report")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DtSingle") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "examplesProgram"))) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))))) (DoExpr (EIf (EVar "laterPhases") (EBlock (DoLet false false (PVar "pair") (EMatch (EVar "early") (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EVar "trees") (ELit LUnit))))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "PropsAndTests")) (EVar "engines")) (EVar "stdlibDir")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoLet false false (PTuple (PVar "propsOk") (PVar "propsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "engines")) (EVar "report")) (EVar "pair")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "testsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "engines")) (EVar "report")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EVar "engines")) (EVar "target")) (EListLit (EVar "doctestsTally") (EVar "propsTally") (EVar "testsTally")))) (DoExpr (EApp (EVar "seedHintUnless") (EBinOp "&&" (EBinOp "&&" (EVar "doctestsOk") (EVar "propsOk")) (EVar "testsOk"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EVar "engines")) (EVar "target")) (EListLit (EVar "doctestsTally")))) (DoExpr (EApp (EVar "seedHintUnless") (EVar "doctestsOk")))))))))))
(DTypeSig false "singlePhaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "TestPair")) (TyEffect ("IO") None (TyCon "TestPair"))))))))))
(DFunDef false "singlePhaseTrees" ((PVar "engines") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls") (PVar "held")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EVar "userDecls")) (EVar "unreadTrees") (EMatch (EVar "held") (arm (PCon "Some" (PVar "pair")) () (EVar "pair")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "prepareSingle") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))))))
(DTypeSig false "mergesNativeArms" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyCon "Bool")))))))))))
(DFunDef false "mergesNativeArms" ((PList (PVar "engine")) (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "includeTests") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "probeBackendOf") (EVar "engine"))) (EApp (EVar "not") (EApp (EVar "programIsCore") (EVar "userDecls")))) (EBinOp "/=" (EApp (EVar "baseOf") (EVar "target")) (ELit (LString "core.mdk")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EVar "exampleExpected") (EVar "e"))))) (EVar "examples")))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeProbeCount") (EVar "engine")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "includeTests")) (EVar "filterOpt")) (EVar "file")) (EVar "index")) (ELit (LInt 2)))))
(DFunDef false "mergesNativeArms" (PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "nativeProbeCount" (TyFun (TyCon "Engine") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyCon "Int"))))))))))
(DFunDef false "nativeProbeCount" ((PVar "engine") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "includeTests") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "doctests") (EIf (EApp (EVar "isNonEmptyL") (EVar "examples")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "tests") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "engine")) (EVar "includeTests")) (EVar "userDecls")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EVar "index")) (arm (PCon "Some" (PTuple PWild (PVar "pinned"))) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "pinned")))) (arm (PCon "None") () (ELit (LInt 0))))) (DoLet false false (PVar "props") (EIf (EApp (EVar "hasProps") (EVar "userDecls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "+" (EBinOp "+" (EVar "doctests") (EVar "tests")) (EVar "props")))))
(DTypeSig false "nativeTestArmsOf" (TyFun (TyCon "Engine") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))))))))))
(DFunDef false "nativeTestArmsOf" ((PVar "engine") (PVar "includeTests") (PVar "userDecls") (PVar "tsrc") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EBinOp "&&" (EVar "includeTests") (EApp (EVar "hasTests") (EVar "userDecls"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "index")) (EVar "file")) (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EVar "nativeRawTests") (EVar "tsrc"))))) (EVar "None")))
(DTypeSig false "multiNativeRuns" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))))))))
(DFunDef false "multiNativeRuns" ((PVar "engines") (PVar "pair") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults") (PVar "includeTests") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergesNativeArms") (EVar "engines")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "includeTests")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (EVar "engines")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "includeTests")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))
(DTypeSig false "singleNativeRuns" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "TestPair"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestPair")) (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))))))))))
(DFunDef false "singleNativeRuns" ((PVar "engines") (PVar "trees") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults") (PVar "laterPhases") (PVar "includeTests") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "merges") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergesNativeArms") (EVar "engines")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "includeTests")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoLet false false (PVar "early") (EIf (EBinOp "&&" (EVar "merges") (EVar "laterPhases")) (EApp (EVar "Some") (EApp (EVar "trees") (ELit LUnit))) (EVar "None"))) (DoExpr (ETuple (EVar "early") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EVar "merges")) (EVar "engines")) (EApp (EApp (EVar "optionOr") (EVar "unreadTrees")) (EVar "early"))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "includeTests")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))))
(DTypeSig false "nativeRunsFor" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))))))))))))))
(DFunDef false "nativeRunsFor" ((PCon "True") (PList (PVar "engine")) (PVar "pair") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults") (PVar "includeTests") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EApp (EApp (EVar "map") (ELam ((PVar "backend")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runMergedNativeArms") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EIf (EApp (EVar "isNonEmptyL") (EVar "examples")) (EApp (EVar "Some") (ETuple (EVar "examples") (EVar "synthResults"))) (EVar "None"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "engine")) (EVar "includeTests")) (EVar "userDecls")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativePropPhase") (EVar "engine")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))) (EApp (EVar "probeBackendOf") (EVar "engine"))))
(DFunDef false "nativeRunsFor" (PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "nativePropPhase" (TyFun (TyCon "Engine") (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyFun (TyCon "NativePropLeaf") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))
(DFunDef false "nativePropPhase" ((PVar "engine") (PVar "pair") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index") (PVar "leaf")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "pair") (arm (PCon "TestPairErr" PWild) () (EListLit)) (arm (PCon "TestPair" (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesInProcess") (EVar "leaf")) (EListLit (EVar "engine"))) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nativePropRowsOr" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))
(DFunDef false "nativePropRowsOr" ((PList (PVar "engine")) (PVar "native") (PVar "run")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild (PVar "rows") PWild PWild)) () (EVar "rows")) (arm (PCon "None") () (EApp (EVar "run") (ELit LUnit)))))
(DFunDef false "nativePropRowsOr" (PWild PWild (PVar "run")) (EApp (EVar "run") (ELit LUnit)))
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
(DTypeSig false "runDoctests" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))))))
(DFunDef false "runDoctests" ((PVar "engines") (PVar "report") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "running doctests in ")) (EVar "target")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (EMatch (EVar "examples") (arm (PList) () (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (ELit (LString "  (no doctests found)")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (ETuple (EVar "True") (EVar "noTally"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEngines") (EVar "engines")) (EVar "report")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))))))
(DTypeSig false "runEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))))))
(DFunDef false "runEngines" ((PList (PVar "e")) (PVar "report") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "target")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "e")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))))
(DFunDef false "runEngines" ((PVar "engines") (PVar "report") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "engines")) (EVar "report")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))
(DTypeSig false "runEnginesTagged" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))))))
(DFunDef false "runEnginesTagged" ((PList) PWild PWild PWild PWild PWild PWild PWild PWild) (ETuple (EVar "True") (EVar "noTally")))
(DFunDef false "runEnginesTagged" ((PCons (PVar "e") (PVar "rest")) (PVar "report") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "e")))) (ELit (LString " --"))))) (DoLet false false (PTuple (PVar "ok") (PVar "tally")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "target")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "e")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))) (DoLet false false (PTuple (PVar "restOk") (PVar "restTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "rest")) (EVar "report")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (DoExpr (ETuple (EBinOp "&&" (EVar "ok") (EVar "restOk")) (EApp (EApp (EVar "tallyAdd") (EVar "tally")) (EVar "restTally"))))))
(DTypeSig true "runChosenOn" (TyFun (TyCon "Engine") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "RunResult")))))))))))
(DFunDef false "runChosenOn" ((PVar "engine") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "runChosen") (EVar "trees")) (EVar "examples")) (EVar "synthResults"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledDoctests") (EVar "engine")) (EVar "backend")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))))
(DTypeSig false "compiledDoctests" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "RunResult")))))))))))
(DFunDef false "compiledDoctests" ((PVar "engine") (PVar "backend") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild (PVar "result") PWild PWild PWild)) () (EVar "result")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runNativeDoctests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))))
(DTypeSig false "runChosen" (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "RunResult"))))))
(DFunDef false "runChosen" ((PCon "DtPair" (PCon "TestPairErr" (PVar "e"))) (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Err") (EVar "e"))) (EVar "synthResults")) (EVar "examples")))
(DFunDef false "runChosen" ((PCon "DtPair" (PCon "TestPair" (PVar "_runtimeM") (PVar "_rawCoreM") (PVar "coreM") (PVar "_rawM") (PVar "modsM") (PVar "facts"))) (PVar "examples") (PVar "synthResults")) (EBlock (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreM")) (EVar "modsM"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EFieldAccess (EVar "injectedExampleDiags") "value")) (EVar "synthResults")) (EVar "examples"))))) (DoExpr (EApp (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "synthResults")) (EVar "examples")))))
(DFunDef false "runChosen" ((PCon "DtSingle" (PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls") (PVar "examplesProgram")) (PVar "examples") (PVar "synthResults")) (EBlock (DoLet false false (PVar "allUser") (EBinOp "++" (EVar "userDecls") (EApp (EVar "buildSynthDecls") (EVar "synthResults")))) (DoLet false false (PVar "isCore") (EApp (EVar "programIsCore") (EVar "userDecls"))) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EVar "userDecls"))) (DoLet false false (PVar "resolved") (EMatch (EVar "examplesProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EVar "runtimeDecls")) (EVar "livePrelude")) (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "target"))) (EVar "allUser"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (ELit (LString "__main__")) (EVar "target"))))) (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EVar "livePrelude"))) (EVar "resolved"))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "perModule") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EIf (EVar "isCore") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "coreE") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE"))))) (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreE")) (ETuple (ELit (LString "__main__")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesE")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EApp (EVar "exampleDiagLines") (EVar "perModule"))) (EVar "synthResults")) (EVar "examples"))))) (DoExpr (EApp (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "synthResults")) (EVar "examples")))))
(DTypeSig false "renderExamples" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderExamples" ((PVar "env") (PVar "diags") (PVar "synthResults") (PVar "examples")) (EApp (EApp (EApp (EApp (EApp (EVar "renderExamplesGo") (EVar "env")) (EVar "diags")) (EVar "synthResults")) (ELit (LInt 0))) (EVar "examples")))
(DTypeSig false "renderExamplesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "renderExamplesGo" (PWild PWild PWild PWild (PList)) (EListLit))
(DFunDef false "renderExamplesGo" (PWild PWild (PList) PWild (PCons PWild PWild)) (EListLit))
(DFunDef false "renderExamplesGo" ((PVar "env") (PVar "diags") (PCons (PVar "sr") (PVar "srRest")) (PVar "i") (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "renderOneExample") (EVar "env")) (EVar "diags")) (EVar "sr")) (EVar "i")) (EVar "ex")) (EApp (EApp (EApp (EApp (EApp (EVar "renderExamplesGo") (EVar "env")) (EVar "diags")) (EVar "srRest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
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
(DTypeSig false "runPropsPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))))))))
(DFunDef false "runPropsPinned" ((PVar "engines") (PVar "report") (PVar "pair") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EMatch (EVar "pair") (arm (PCon "TestPairErr" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (ETuple (EVar "False") (EVar "noTally"))))) (arm (PCon "TestPair" (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "gradeProps") (EVar "index")) (EVar "file")) (EApp (EApp (EApp (EVar "nativePropRowsOr") (EVar "engines")) (EVar "native")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "engines")) (EVar "worker")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))))) (DoLet false false (PVar "ok") (EApp (EApp (EVar "printGradedPropRows") (EVar "None")) (EApp (EApp (EVar "quietPropRows") (EVar "report")) (EVar "rows")))) (DoExpr (EApp (EApp (EVar "printPropSummary") (EVar "target")) (EVar "rows"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedProps") (EVar "rows"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedProps") (EVar "rows"))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountProps") (EVar "rows")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DTypeSig false "runTestDeclsPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))))))
(DFunDef false "runTestDeclsPinned" ((PVar "engines") (PVar "report") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasTests") (EVar "userDecls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "gradeTests") (EVar "index")) (EVar "file")) (EApp (EVar "testRowsForPins") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EVar "printGradedTestRows") (EVar "engines")) (EVar "report")) (EVar "target")) (EVar "rows"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedTests") (EVar "rows"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedTests") (EVar "rows"))) (fa "tallyErrors" (EApp (EVar "snd") (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rows")))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountTests") (EVar "rows")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DTypeSig false "rootTestsOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))
(DFunDef false "rootTestsOf" ((PVar "filterOpt") (PVar "tsrc") (PVar "modsM") (PVar "userDecls")) (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EApp (EVar "attachRawLines") (EApp (EVar "testLineTests") (EVar "tsrc"))) (EApp (EVar "collectTests") (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))))))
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
(DTypeSig true "runTestReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyCon "Bool")))))))))))))
(DFunDef false "runTestReport" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls")) (EBlock (DoLet false false (PTuple (PVar "err") (PVar "runs") (PVar "props") (PVar "tests") (PVar "skipped")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestReportPinned") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "tsrc")) (EApp (EVar "targetDesugared") (EVar "tsrc"))) (EVar "stdlibDir")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")) (ELit (LString ""))) (EVar "omEmpty"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "renderTestReportError")) (EVar "err")) (EVar "runs") (EVar "props") (EVar "tests") (EVar "skipped")))))
(DTypeSig false "runTestReportPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyCon "Bool"))))))))))))))))
(DFunDef false "runTestReportPinned" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (DoLet false false (PVar "coreDecls") (EApp (EVar "desugaredPrelude") (EVar "coreSrc"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "exempt") (EBinOp "&&" (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc")) (EApp (EVar "not") (EApp (EVar "typecheckFirst") (EVar "engines"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EVar "userDecls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportMulti") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")) (EVar "userDecls")) (EVar "exempt")) (EVar "file")) (EVar "index")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleFileGateParts") (EVar "exempt")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "userDecls")) (arm (PTuple (PCon "Some" (PVar "errText")) PWild) () (ETuple (EApp (EVar "Some") (EVar "errText")) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PTuple (PCon "None") (PVar "held")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportSingle") (EVar "engines")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")) (EVar "userDecls")) (EVar "exempt")) (EVar "held")) (EVar "file")) (EVar "index"))))))))
(DTypeSig true "runTestGradedReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool"))))))))))))))
(DFunDef false "runTestGradedReport" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls")) (EBlock (DoLet false false (PTuple (PVar "err") (PVar "runs") (PVar "props") (PVar "tests") (PVar "skipped")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestGradedReportParts") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "stdlibDir")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "renderTestReportError")) (EVar "err")) (EVar "runs") (EVar "props") (EVar "tests") (EVar "skipped")))))
(DTypeSig true "runTestGradedReportParts" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool"))))))))))))))
(DFunDef false "runTestGradedReportParts" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls")) (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EVar "engines")) (EVar "stdlibDir")) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (ETuple (EApp (EVar "Some") (EVar "failure")) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gradedReportUnderProfile") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "stdlibDir")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")))))
(DTypeSig false "gradedReportUnderProfile" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool"))))))))))))))
(DFunDef false "gradedReportUnderProfile" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls")) (EMatch (EApp (EVar "loadPinContext") (EVar "target")) (arm (PCon "Err" (PVar "err")) () (ETuple (EApp (EVar "Some") (EApp (EVar "TestSetupError") (EVar "err"))) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PCon "Ok" (PVar "context")) () (EMatch (EApp (EApp (EApp (EApp (EVar "validatePinNames") (EFieldAccess (EVar "context") "contextPins")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "propNamesOf") (EVar "userDecls"))) (EApp (EVar "testNamesOf") (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (ETuple (EApp (EVar "Some") (EApp (EVar "TestSetupError") (EVar "err"))) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "buildPinIndex") (EFieldAccess (EVar "context") "contextPins")) (arm (PCon "Err" (PVar "err")) () (ETuple (EApp (EVar "Some") (EApp (EVar "TestSetupError") (EVar "err"))) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PCon "Ok" (PVar "index")) () (EBlock (DoLet false false (PTuple (PVar "reportError") (PVar "runs") (PVar "props") (PVar "tests") (PVar "skipped")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestReportPinned") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "stdlibDir")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")) (EFieldAccess (EVar "context") "contextFile")) (EVar "index"))) (DoExpr (ETuple (EVar "reportError") (EVar "runs") (EApp (EApp (EApp (EVar "gradeProps") (EVar "index")) (EFieldAccess (EVar "context") "contextFile")) (EVar "props")) (EApp (EApp (EApp (EVar "gradeTests") (EVar "index")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "testRowsForPins") (EVar "tests"))) (EVar "skipped")))))))))))
(DTypeSig false "propNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propNamesOf" ((PList)) (EListLit))
(DFunDef false "propNamesOf" ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "propNamesOf") (EVar "rest"))))
(DFunDef false "propNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "propNamesOf") (EVar "rest")))
(DTypeSig false "testNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testNamesOf" ((PList)) (EListLit))
(DFunDef false "testNamesOf" ((PCons (PCon "DTest" PWild (PVar "name") PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "testNamesOf") (EVar "rest"))))
(DFunDef false "testNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "testNamesOf") (EVar "rest")))
(DTypeSig false "reportMulti" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyCon "Bool"))))))))))))))))))
(DFunDef false "reportMulti" ((PVar "engines") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls") (PVar "userDecls") (PVar "exempt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "allExamples") (EApp (EVar "targetExamples") (EVar "tsrc"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EVar "allExamples"))) (DoLet false false (PVar "prepared") (EApp (EVar "prepareMultiParts") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiRequestOf") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "roots")) (EVar "exempt")) ((fa "mrTreesUnread" (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EVar "userDecls"))) (fa "mrInjectDoctests" (EBinOp "&&" (EApp (EVar "hasInterpEngine") (EVar "engines")) (EApp (EVar "isNonEmptyL") (EVar "allExamples")))) (fa "mrExamples" (EVar "examples")) (fa "mrSynthResults" (EApp (EApp (EVar "buildSynthResults") (EVar "userDecls")) (EVar "examples"))))))) (DoExpr (EMatch (EVar "prepared") (arm (PTuple (PCon "Some" (PVar "errText")) PWild PWild) () (ETuple (EApp (EVar "Some") (EVar "errText")) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PTuple (PCon "None") (PVar "prepared") (PVar "synthResults")) () (EBlock (DoLet false false (PVar "pair") (EApp (EApp (EApp (EVar "phaseTrees") (EVar "engines")) (EVar "userDecls")) (EVar "prepared"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "engines")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "includeTestDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (EApp (EVar "armAbortReport") (EVar "engines"))) (DoLet false false (PVar "doctestRuns") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "engines")) (EApp (EVar "DtPair") (EVar "pair"))) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EApp (EVar "workerScopeOf") (EVar "includeTestDecls"))) (EVar "engines")) (EVar "stdlibDir")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (ETuple (EVar "None") (EVar "doctestRuns") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "engines")) (EVar "pair")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportTestDecls") (EVar "includeTestDecls")) (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EVar "index")) (EVar "exempt")))))))))
(DTypeSig false "reportSingle" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "TestPair")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyCon "Bool")))))))))))))))))))
(DFunDef false "reportSingle" ((PVar "engines") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls") (PVar "userDecls") (PVar "exempt") (PVar "held") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EVar "tsrc")))) (DoLet false false (PTuple (PVar "synthResults") (PVar "examplesProgram")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "stdlibDir")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "examples"))) (DoLet false false (PVar "laterPhases") (EBinOp "||" (EApp (EVar "hasProps") (EVar "userDecls")) (EBinOp "&&" (EVar "includeTestDecls") (EApp (EVar "hasTests") (EVar "userDecls"))))) (DoLet false false (PVar "trees") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EVar "engines")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "native")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "engines")) (EVar "trees")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "laterPhases")) (EVar "includeTestDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (EApp (EVar "armAbortReport") (EVar "engines"))) (DoLet false false (PVar "doctestRuns") (EApp (EVar "singleDoctestPhase") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "engines")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DtSingle") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "examplesProgram"))) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))))) (DoExpr (EIf (EVar "laterPhases") (EBlock (DoLet false false (PVar "pair") (EMatch (EVar "early") (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EVar "trees") (ELit LUnit))))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EApp (EVar "workerScopeOf") (EVar "includeTestDecls"))) (EVar "engines")) (EVar "stdlibDir")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (ETuple (EVar "None") (EVar "doctestRuns") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "engines")) (EVar "pair")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportTestDecls") (EVar "includeTestDecls")) (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EVar "index")) (EVar "exempt")))) (ETuple (EVar "None") (EVar "doctestRuns") (EListLit) (EListLit) (EVar "exempt"))))))
(DTypeSig false "reportTestDecls" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))))))
(DFunDef false "reportTestDecls" ((PCon "False") PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "reportTestDecls" ((PCon "True") (PVar "engines") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "file") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))
(DTypeSig false "doctestReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))))))))))))
(DFunDef false "doctestReport" ((PVar "engines") (PVar "_trees") (PVar "_native") (PVar "_target") (PVar "_tsrc") (PVar "_userDecls") (PList) (PVar "_synthResults")) (EApp (EVar "emptyDoctestRuns") (EVar "engines")))
(DFunDef false "doctestReport" ((PVar "engines") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestReportGo") (EVar "engines")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))
(DTypeSig false "emptyDoctestRuns" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))))
(DFunDef false "emptyDoctestRuns" ((PList)) (EListLit))
(DFunDef false "emptyDoctestRuns" ((PCons (PVar "e") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "e") (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))) (EApp (EVar "emptyDoctestRuns") (EVar "rest"))))
(DTypeSig false "doctestReportGo" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))))))))))))
(DFunDef false "doctestReportGo" ((PList) PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "doctestReportGo" ((PCons (PVar "e") (PVar "rest")) (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EBinOp "::" (ETuple (EVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "e")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestReportGo") (EVar "rest")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))))
(DTypeSig false "propsReportPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))
(DFunDef false "propsReportPinned" ((PVar "engines") (PVar "pair") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "pair") (arm (PCon "TestPairErr" PWild) () (EListLit)) (arm (PCon "TestPair" (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) () (EApp (EApp (EApp (EVar "nativePropRowsOr") (EVar "engines")) (EVar "native")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "engines")) (EVar "worker")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "propsReportEnginesInProcess" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))))))
(DFunDef false "propsReportEnginesInProcess" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "propsReportEnginesInProcess" ((PVar "leaf") (PVar "engines") (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "planningRequests") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "index")) (EVar "file")) (ELit (LString "eval"))) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "planningRequests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesPlain") (EVar "leaf")) (EVar "engines")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planningRows"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "planningRows"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesPlain") (EVar "leaf")) (EVar "engines")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (arm PWild () (EBlock (DoLet false false (PVar "validation") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EApp (EApp (EApp (EVar "helperElabDiags") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM"))) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "plans"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedPropEngines") (EVar "leaf")) (EVar "engines")) (EVar "validation")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))))))))))))
(DTypeSig false "propsReportEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))))))
(DFunDef false "propsReportEngines" ((PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "propsReportEngines" ((PCons (PVar "engine") (PVar "rest")) (PVar "worker") (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerPropRows") (EVar "worker"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesInProcess") (EApp (EVar "runNativePlannedPropRequests") (EVar "backend"))) (EListLit (EVar "engine"))) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "rest")) (EVar "worker")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))))
(DTypeSig false "propWorkerCli" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "propWorkerCli" ((PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" PWild) () (EApp (EVar "executablePath") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (ELit (LString "medaka"))))))
(DTypeSig false "workerPropRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "workerPropRows" ((PCon "EvalWorkerRows" (PVar "props") PWild)) (EVar "props"))
(DTypeSig false "workerTestRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "workerTestRows" ((PCon "EvalWorkerRows" PWild (PVar "tests"))) (EVar "tests"))
(DTypeSig false "appendWorkerRows" (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "EvalWorkerRows") (TyCon "EvalWorkerRows"))))
(DFunDef false "appendWorkerRows" ((PCon "EvalWorkerRows" (PVar "props") (PVar "tests")) (PCon "EvalWorkerRows" (PVar "moreProps") (PVar "moreTests"))) (EApp (EApp (EVar "EvalWorkerRows") (EBinOp "++" (EVar "props") (EVar "moreProps"))) (EBinOp "++" (EVar "tests") (EVar "moreTests"))))
(DData Private "WorkerScope" () ((variant "PropsAndTests" (ConPos)) (variant "PropsOnly" (ConPos))) ())
(DTypeSig false "workerScopeOf" (TyFun (TyCon "Bool") (TyCon "WorkerScope")))
(DFunDef false "workerScopeOf" ((PCon "True")) (EVar "PropsAndTests"))
(DFunDef false "workerScopeOf" ((PCon "False")) (EVar "PropsOnly"))
(DTypeSig false "evalWorkerFor" (TyFun (TyCon "WorkerScope") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))))))))
(DFunDef false "evalWorkerFor" (PWild PWild PWild (PCon "TestPairErr" PWild) PWild PWild PWild PWild PWild PWild PWild) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)))
(DFunDef false "evalWorkerFor" ((PVar "scope") (PVar "engines") (PVar "stdlibDir") (PCon "TestPair" PWild PWild PWild PWild (PVar "modsM") PWild) (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EVar "engines"))) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "superviseEvalWorker") (EApp (EVar "propWorkerCli") (EVar "stdlibDir"))) (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EVar "target")) (EVar "filterOpt")) (EApp (EApp (EVar "evalWorkerRequests") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "index")) (EVar "file")) (ELit (LString "eval"))) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (EMatch (EVar "scope") (arm (PCon "PropsAndTests") () (EApp (EApp (EApp (EApp (EVar "rootTestsOf") (EVar "filterOpt")) (EVar "tsrc")) (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "PropsOnly") () (EListLit))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DFunDef false "runEvalWorker" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "nonce") (EApp (EVar "startEvalPropWorker") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read the prelude: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "prelude")) () (EMatch (EApp (EVar "readSource") (EVar "target")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read worker target: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tsrc")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "tsrc")) (arm (PCon "Err" PWild) () (EApp (EVar "evalWorkerDie") (ELit (LString "could not parse worker target")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalWorkerSource") (EVar "target")) (EVar "nonce")) (EVar "filterOpt")) (EVar "requests")) (EVar "prelude")) (EVar "tsrc")) (EApp (EVar "targetDesugared") (EVar "tsrc"))))))))))))
(DTypeSig false "evalWorkerDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "evalWorkerDie" ((PVar "message")) (ELet false PWild (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EApp (EVar "stageExit") (ELit (LInt 1)))))
(DTypeSig false "runEvalWorkerSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runEvalWorkerSource" ((PVar "target") (PVar "nonce") (PVar "filterOpt") (PVar "requests") (PVar "prelude") (PVar "tsrc") (PVar "userDecls")) (EBlock (DoLet false false (PVar "runtimeSrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "coreSrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "False")) (EVar "prelude"))) (DoLet false false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (DoLet false false (PVar "coreDecls") (EApp (EVar "desugaredPrelude") (EVar "coreSrc"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "exempt") (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EVar "userDecls")) (EBlock (DoLet false false (PVar "prepared") (EApp (EVar "prepareMulti") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiRequestOf") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "roots")) (EVar "exempt")))) (DoExpr (EMatch (EVar "prepared") (arm (PTuple (PCon "Some" (PVar "refusal")) PWild PWild) () (EApp (EVar "evalWorkerDie") (EVar "refusal"))) (arm (PTuple (PCon "None") (PVar "work") PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "work") (ELit LUnit))) (EVar "None")) (EVar "runtimeDecls")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))))))) (EBlock (DoLet false false (PTuple (PVar "pair") (PVar "diags")) (EApp (EApp (EApp (EApp (EApp (EVar "prepareSingleDiags") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EVar "pair")) (EApp (EVar "Some") (EVar "diags"))) (EVar "runtimeDecls")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce"))))))))
(DTypeSig false "emitWorkerRuntimeRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitWorkerRuntimeRows" ((PVar "nonce") (PVar "requests") (PVar "detail")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "requests")) (EVar "detail"))))
(DTypeSig false "emitPlanErrorRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitPlanErrorRows" ((PVar "nonce") (PVar "err") (PVar "requests")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EVar "preparedResults") (EApp (EApp (EVar "map") (EApp (EApp (EVar "preparedPlanError") (ELit (LString "eval"))) (EVar "err"))) (EVar "requests")))))
(DTypeSig false "runEvalRequestRows" (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "runEvalRequestRows" ((PVar "nonce") (PVar "pair") (PVar "held") (PVar "runtimeDecls") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "props") (EApp (EVar "workerPropRequests") (EVar "requests"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "props")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPropRows") (EVar "nonce")) (EVar "pair")) (EVar "held")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "props")) (ELit LUnit))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalTestRows") (EVar "nonce")) (EVar "pair")) (EVar "runtimeDecls")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "requests")) (ELit LUnit)))))
(DTypeSig false "runEvalPropRows" (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "TestPairErr" (PVar "message")) PWild PWild PWild PWild (PVar "requests")) (EApp (EApp (EApp (EVar "emitWorkerRuntimeRows") (EVar "nonce")) (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker could not prepare properties: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "TestPair" (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) (PVar "held") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "requests")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "requests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "rows"))) () (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EApp (EVar "preparedPlans") (EVar "rows"))) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EListLit)) (EVar "rows")) (EVar "tsrc")) (EVar "coreM")) (EVar "modsM")) (EVar "factsM"))) (arm PWild () (EBlock (DoLet false false (PVar "baseline") (EMatch (EVar "held") (arm (PCon "Some" (PVar "diags")) () (EVar "diags")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "helperElabDiags") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedEvalRequests") (EVar "nonce")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EVar "baseline")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EApp (EVar "preparedPlans") (EVar "rows")))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "requests")))))))))))
(DTypeSig false "runValidatedEvalRequests" (TyFun (TyCon "String") (TyFun (TyCon "HelperValidation") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "runValidatedEvalRequests" ((PVar "nonce") (PCon "HelperValidation" (PVar "pair") (PVar "helpers") (PVar "rejected") (PVar "protocol")) (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "requests")) (EMatch (EVar "protocol") (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedEvalRequests") (EVar "nonce")) (EVar "pair")) (EListLit)) (ELam ((PVar "env") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "rejectPreparedProtocolCustom") (EVar "env")) (ELit (LString "eval"))) (EVar "message")) (EVar "rows")))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "requests"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedEvalRequests") (EVar "nonce")) (EVar "pair")) (EVar "helpers")) (ELam ((PVar "env") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "rejectPreparedHelpers") (EVar "env")) (ELit (LString "eval"))) (EVar "rejected")) (EVar "rows")))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "requests")))))
(DTypeSig false "runPlannedEvalRequests" (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "runPlannedEvalRequests" ((PVar "nonce") (PCon "TestPairErr" (PVar "message")) PWild PWild PWild PWild PWild (PVar "requests")) (EApp (EApp (EApp (EVar "emitWorkerRuntimeRows") (EVar "nonce")) (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property helpers could not prepare: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DFunDef false "runPlannedEvalRequests" ((PVar "nonce") (PCon "TestPair" (PVar "_runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) (PVar "helpers") (PVar "reject") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "requests")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "requests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "rows"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EVar "helpers")) (EApp (EApp (EVar "reject") (EVar "planEnv")) (EVar "rows"))) (EVar "tsrc")) (EVar "coreM")) (EVar "modsM")) (EVar "factsM")))))))
(DTypeSig false "runEvalPreparedRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "runEvalPreparedRows" ((PVar "nonce") (PVar "env") (PVar "helpers") (PVar "rows") (PVar "tsrc") (PVar "coreM") (PVar "modsM") (PVar "factsM")) (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EApp (EVar "emitEvalPropPrepared") (EVar "nonce"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "streamPreparedPropRequests") (EVar "env")) (EVar "helpers")) (EVar "rows")) (EApp (EVar "propLineTests") (EVar "tsrc"))) (EVar "evalEnv")) (EBinOp "++" (EVar "coreM") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modsM")))) (EApp (EVar "emitEvalPropRow") (EVar "nonce"))))))))
(DTypeSig false "withRootEvalEnv" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))))
(DFunDef false "withRootEvalEnv" ((PVar "facts") (PVar "coreM") (PVar "modsM") (PVar "consume")) (EApp (EVar "consume") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEvalEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreM")) (EVar "modsM"))))
(DTypeSig false "runEvalTestRows" (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "TestPairErr" (PVar "message")) PWild PWild PWild PWild PWild (PVar "requests")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker could not prepare tests: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "requests")))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "TestPair" PWild PWild (PVar "coreM") PWild (PVar "modsM") (PVar "factsM")) (PVar "runtimeDecls") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "requests")) (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EVar "seedTestDraws") (ELit LUnit))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EApp (EVar "rootTestsOf") (EVar "filterOpt")) (EVar "tsrc")) (EVar "modsM")) (EVar "userDecls"))) (DoLet false false (PVar "refused") (EApp (EApp (EApp (EVar "uncapableExternsEnv") (EBinOp "++" (EBinOp "++" (EVar "runtimeDecls") (EVar "coreM")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modsM")))) (EVar "evalEnv")) (EVar "tests"))) (DoExpr (EMatch (EVar "refused") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "runRequestedTests") (EVar "nonce")) (EVar "evalEnv")) (EVar "tests")) (EVar "requests"))) (arm (PVar "names") () (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EApp (EApp (EVar "uncapableExternsMsg") (EVar "target")) (EVar "names"))) (EVar "requests")))))))))
(DTypeSig false "markerOut" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyCon "Bool")))
(DFunDef false "markerOut" ((PVar "requests")) (EApp (EVar "isNonEmptyL") (EApp (EVar "workerPropRequests") (EVar "requests"))))
(DTypeSig false "seedTestDraws" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedTestDraws" (PWild) (EMatch (EApp (EApp (EVar "flatMap") (EVar "Int.parse")) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED")))) (arm (PCon "Some" (PVar "seed")) () (EApp (EVar "seedRunRng") (EVar "seed"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "runRequestedTests" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runRequestedTests" ((PVar "nonce") (PVar "env") (PVar "tests") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalPropRequest" PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "drop") (EVar "index")) (EVar "tests")) (arm (PCons (PTuple (PVar "selectedName") (PVar "selectedLine") (PVar "body")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "selectedName") (EVar "name")) (EBinOp "==" (EVar "selectedLine") (EVar "line"))))) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EApp (EVar "runOneTestEnv") (EVar "env")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EApp (EApp (EVar "withPrinted") (EApp (EVar "readOutput") (ELit LUnit))) (ELit (LString ""))) (EVar "result")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker selected different tests than its parent: no test ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "name")))) (ELit (LString " at index "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "index")))) (ELit (LString ", line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "emitTestRequestErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitTestRequestErrors" ((PVar "nonce") (PVar "message") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalPropRequest" PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "propsReportEnginesPlain" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))))))
(DFunDef false "propsReportEnginesPlain" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "propsReportEnginesPlain" ((PVar "leaf") (PCons (PCon "EngInterp") (PVar "rest")) (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runAllPlannedPropRequestsResults") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "index")) (EVar "file")) (ELit (LString "eval"))) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (EApp (EVar "propLineTests") (EVar "tsrc"))) (EVar "evalEnv")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesPlain") (EVar "leaf")) (EVar "rest")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))
(DFunDef false "propsReportEnginesPlain" ((PVar "leaf") (PCons (PVar "engine") (PVar "rest")) (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "leaf") (EVar "target")) (EVar "tsrc")) (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "index")) (EVar "file")) (EApp (EVar "engineName") (EVar "engine"))) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesPlain") (EVar "leaf")) (EVar "rest")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))
(DTypeSig false "preparedPlans" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "GenPlan"))))
(DFunDef false "preparedPlans" ((PVar "rows")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rows")) (EListLit)))
(DTypeSig false "preparedPlansGo" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "preparedPlansGo" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "preparedPlansGo" ((PCons (PCon "PreparedRun" PWild PWild (PVar "plans")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EApp (EApp (EVar "prependPlans") (EVar "plans")) (EVar "acc"))))
(DFunDef false "preparedPlansGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "prependPlans" (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "prependPlans" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependPlans" ((PCons (PVar "plan") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "prependPlans") (EVar "rest")) (EBinOp "::" (EVar "plan") (EVar "acc"))))
(DTypeSig false "validateHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "HelperValidation"))))))))
(DFunDef false "validateHelperPlans" ((PVar "planEnv") (PVar "baseline") (PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM") (PVar "plans")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "validateHelperPlansGo") (EVar "planEnv")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "plans")) (EApp (EVar "helperDiagIndex") (EVar "baseline"))) (EVar "omEmpty")))
(DTypeSig false "validateHelperPlansGo" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "HelperValidation")))))))))
(DFunDef false "validateHelperPlansGo" ((PVar "planEnv") (PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM") (PVar "plans") (PVar "baseline") (PVar "rejected")) (EBlock (DoLet false false (PCon "PropHelpers" (PVar "helpers") (PVar "decls")) (EApp (EApp (EVar "propHelpersForPlans") (EVar "planEnv")) (EVar "plans"))) (DoExpr (EMatch (EVar "helpers") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "HelperValidation") (EApp (EApp (EApp (EApp (EVar "helperPair") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EListLit))) (EListLit)) (EVar "rejected")) (EVar "None"))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "candidate") (PVar "diags")) (EApp (EApp (EApp (EApp (EVar "helperElaboration") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "decls"))) (DoLet false false (PVar "delta") (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "diags"))) (DoLet false false (PVar "helperFiles") (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "helpers")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "bad") (PVar "unexpected")) (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "helperFiles")) (EVar "delta")) (EVar "omEmpty")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EApp (EVar "omKeys") (EVar "bad"))) (EIf (EVar "unexpected") (EApp (EApp (EApp (EApp (EVar "HelperValidation") (EApp (EApp (EApp (EApp (EVar "helperPair") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EListLit))) (EListLit)) (EVar "rejected")) (EApp (EVar "Some") (ELit (LString "property helper elaboration produced an unattributed diagnostic")))) (EApp (EApp (EApp (EApp (EVar "HelperValidation") (EVar "candidate")) (EVar "helpers")) (EVar "rejected")) (EVar "None"))) (EBlock (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeHelperFailures") (EVar "rejected")) (EVar "bad"))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "filterHelperPlans") (EVar "planEnv")) (EVar "merged")) (EVar "plans"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "validateHelperPlansGo") (EVar "planEnv")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "kept")) (EVar "baseline")) (EVar "merged"))))))))))))
(DTypeSig false "helperPair" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TestPair"))))))
(DFunDef false "helperPair" ((PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM") (PVar "decls")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "helperElaboration") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "decls"))))
(DTypeSig false "helperElaboration" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "TestPair") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))))
(DFunDef false "helperElaboration" ((PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM") (PVar "decls")) (EBlock (DoLet false false (PVar "injected") (EApp (EApp (EVar "injectIntoLast") (EVar "decls")) (EVar "rawM"))) (DoLet false false (PTuple (PTuple (PVar "coreM") (PVar "modsM")) (PVar "factsM") (PVar "diags")) (EApp (EVar "elaborateModulesMangled") (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EVar "runtimeM")) (EVar "rawCoreM"))) (EVar "injected")))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TestPair") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "injected")) (EVar "modsM")) (EVar "factsM")) (EVar "diags")))))
(DTypeSig false "helperElabDiags" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "helperElabDiags" ((PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM")) (EBlock (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EVar "rawCoreM"))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EVar "runtimeM")) (EVar "rawCoreM"))) (EVar "rawM")))) (DoExpr (EMatch (EVar "elab") (arm (PRec "ElabResult" ((rf "erPerModule" (PVar "perModule")) (rf "erResidual" (PVar "residual"))) true) () (EBinOp "++" (EVar "residual") (EApp (EApp (EVar "perModuleErrors") (EVar "perModule")) (EListLit))))))))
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
(DTypeSig false "runValidatedPropEngines" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "HelperValidation") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))
(DFunDef false "runValidatedPropEngines" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "runValidatedPropEngines" ((PVar "leaf") (PVar "engines") (PCon "HelperValidation" (PVar "pair") (PVar "helpers") (PVar "rejected") (PVar "protocol")) (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EMatch (EVar "protocol") (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProtocolHelperEngines") (EVar "leaf")) (EVar "engines")) (EVar "pair")) (EVar "message")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (arm (PCon "None") () (EMatch (EVar "pair") (arm (PCon "TestPairErr" (PVar "message")) () (EApp (EApp (EApp (EApp (EApp (EVar "protocolPropResults") (EVar "engines")) (EVar "message")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (arm (PCon "TestPair" (PVar "_runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedPropEnginesGo") (EVar "leaf")) (EVar "engines")) (EVar "helpers")) (EVar "rejected")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))))))
(DTypeSig false "runProtocolHelperEngines" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))
(DFunDef false "runProtocolHelperEngines" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "runProtocolHelperEngines" (PWild (PVar "engines") (PCon "TestPairErr" (PVar "err")) PWild PWild PWild (PVar "userDecls") (PVar "cases") (PVar "filterOpt") PWild PWild) (EApp (EApp (EApp (EApp (EApp (EVar "protocolPropResults") (EVar "engines")) (EVar "err")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")))
(DFunDef false "runProtocolHelperEngines" ((PVar "leaf") (PVar "engines") (PCon "TestPair" (PVar "_runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) (PVar "message") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProtocolHelperEnginesGo") (EVar "leaf")) (EVar "engines")) (EVar "message")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))
(DTypeSig false "runProtocolHelperEnginesGo" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))))))
(DFunDef false "runProtocolHelperEnginesGo" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "runProtocolHelperEnginesGo" ((PVar "leaf") (PCons (PVar "engine") (PVar "rest")) (PVar "message") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoLet false false (PVar "requests") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "index")) (EVar "file")) (EVar "engineText")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProtocolHelperEnginesGo") (EVar "leaf")) (EVar "rest")) (EVar "message")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "requests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (EBinOp "++" (EApp (EVar "preparedResults") (EApp (EApp (EVar "map") (EApp (EApp (EVar "preparedPlanError") (EVar "engineText")) (EVar "err"))) (EVar "requests"))) (EVar "next"))) (arm (PCon "Ok" (PTuple (PVar "env") (PVar "prepared"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "rejectPreparedProtocolCustom") (EVar "env")) (EVar "engineText")) (EVar "message")) (EVar "prepared"))) (DoLet false false (PVar "here") (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedPropRequestsResults") (EVar "env")) (EListLit)) (EVar "rows")) (EApp (EVar "propLineTests") (EVar "tsrc"))) (EVar "evalEnv")) (EBinOp "++" (EVar "coreM") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modsM"))))))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedNativeRows") (EVar "engineText")) (EVar "leaf")) (EVar "rows")) (EVar "target")) (EVar "tsrc")) (EVar "modules"))))) (DoExpr (EBinOp "++" (EVar "here") (EVar "next")))))))))
(DTypeSig false "runValidatedPropEnginesGo" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))))))))
(DFunDef false "runValidatedPropEnginesGo" (PWild (PList) (PVar "_helpers") (PVar "_rejected") (PVar "_rawCoreM") (PVar "_coreM") (PVar "_rawM") (PVar "_modsM") (PVar "_factsM") (PVar "_target") (PVar "_tsrc") (PVar "_userDecls") (PVar "_cases") (PVar "_filterOpt") (PVar "_file") (PVar "_index")) (EListLit))
(DFunDef false "runValidatedPropEnginesGo" ((PVar "leaf") (PCons (PVar "engine") (PVar "rest")) (PVar "helpers") (PVar "rejected") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoLet false false (PVar "requests") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "index")) (EVar "file")) (EVar "engineText")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "requests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (EBinOp "++" (EApp (EVar "preparedResults") (EApp (EApp (EVar "map") (EApp (EApp (EVar "preparedPlanError") (EVar "engineText")) (EVar "err"))) (EVar "requests"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedPropEnginesGo") (EVar "leaf")) (EVar "rest")) (EVar "helpers")) (EVar "rejected")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))) (arm (PCon "Ok" (PTuple (PVar "env") (PVar "prepared"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "rejectPreparedHelpers") (EVar "env")) (EVar "engineText")) (EVar "rejected")) (EVar "prepared"))) (DoLet false false (PVar "here") (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedPropRequestsResults") (EVar "env")) (EVar "helpers")) (EVar "rows")) (EApp (EVar "propLineTests") (EVar "tsrc"))) (EVar "evalEnv")) (EBinOp "++" (EVar "coreM") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modsM"))))))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedNativeRows") (EVar "engineText")) (EVar "leaf")) (EVar "rows")) (EVar "target")) (EVar "tsrc")) (EVar "modules"))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedPropEnginesGo") (EVar "leaf")) (EVar "rest")) (EVar "helpers")) (EVar "rejected")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))))))))
(DTypeSig false "runPreparedNativeRows" (TyFun (TyCon "String") (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runPreparedNativeRows" ((PVar "engine") (PVar "leaf") (PVar "rows") (PVar "target") (PVar "tsrc") (PVar "modules")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rows")) (EApp (EApp (EApp (EApp (EVar "leaf") (EVar "target")) (EVar "tsrc")) (EVar "modules")) (EApp (EVar "preparedRequests") (EVar "rows")))))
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
(DTypeSig false "protocolPropResults" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PropResult"))))))))
(DFunDef false "protocolPropResults" ((PVar "xs0") (PVar "message") (PVar "userDecls") (PVar "cases") (PVar "filterOpt")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "protocolPropsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "message")) (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "userDecls")))) (EVar "cases")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "protocolPropsForEngine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PropResult")))))))
(DFunDef false "protocolPropsForEngine" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "protocolPropsForEngine" ((PVar "engine") (PVar "message") (PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest")) (PVar "cases")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EVar "message")) (EApp (EVar "propSeedValue") (ELit LUnit))) (EVar "cases")) (EApp (EApp (EApp (EApp (EVar "protocolPropsForEngine") (EVar "engine")) (EVar "message")) (EVar "rest")) (EVar "cases"))))
(DFunDef false "protocolPropsForEngine" ((PVar "engine") (PVar "message") (PCons PWild (PVar "rest")) (PVar "cases")) (EApp (EApp (EApp (EApp (EVar "protocolPropsForEngine") (EVar "engine")) (EVar "message")) (EVar "rest")) (EVar "cases")))
(DTypeSig false "planModules" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "PlanModule")))))))
(DFunDef false "planModules" ((PVar "rawCore") (PVar "coreM") (PVar "rawModules") (PVar "runtimeModules")) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (ELit (LString "core"))) (EVar "rawCore")) (EVar "coreM")) (EApp (EApp (EVar "planModulesGo") (EVar "rawModules")) (EVar "runtimeModules"))))
(DTypeSig false "planModulesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "PlanModule")))))
(DFunDef false "planModulesGo" ((PList) (PList)) (EListLit))
(DFunDef false "planModulesGo" ((PCons (PTuple (PVar "_rawId") (PVar "rawDecls")) (PVar "rawRest")) (PCons (PTuple (PVar "runtimeId") (PVar "runtimeDecls")) (PVar "runtimeRest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (EVar "runtimeId")) (EVar "rawDecls")) (EVar "runtimeDecls")) (EApp (EApp (EVar "planModulesGo") (EVar "rawRest")) (EVar "runtimeRest"))))
(DFunDef false "planModulesGo" (PWild PWild) (EListLit))
(DTypeSig false "rootPlanModuleId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rootPlanModuleId" ((PList) (PVar "fallback")) (EVar "fallback"))
(DFunDef false "rootPlanModuleId" ((PList (PTuple (PVar "moduleId") PWild)) PWild) (EVar "moduleId"))
(DFunDef false "rootPlanModuleId" ((PCons PWild (PVar "rest")) (PVar "fallback")) (EApp (EApp (EVar "rootPlanModuleId") (EVar "rest")) (EVar "fallback")))
(DTypeSig false "propRequestsFor" (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PropRequest")))))))))
(DFunDef false "propRequestsFor" ((PVar "index") (PVar "file") (PVar "engine") (PVar "userDecls") (PVar "cases") (PVar "filterOpt")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EVar "index")) (EVar "file")) (EVar "engine")) (EApp (EVar "propSeedValue") (ELit LUnit))) (EVar "cases")) (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "userDecls")))))
(DTypeSig false "propRequestsForGo" (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "PropRequest")))))))))
(DFunDef false "propRequestsForGo" (PWild PWild PWild PWild PWild (PList)) (EListLit))
(DFunDef false "propRequestsForGo" ((PVar "index") (PVar "file") (PVar "engine") (PVar "seed") (PVar "cases") (PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "request") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "pinFromIndex") (EVar "index")) (EVar "file")) (EVar "PropPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EApp (EApp (EVar "pinSeedOr") (EVar "seed")) (EVar "pin"))) (EApp (EApp (EVar "pinCasesOr") (EVar "cases")) (EVar "pin")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))))) (DoExpr (EBinOp "::" (EVar "request") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EVar "index")) (EVar "file")) (EVar "engine")) (EVar "seed")) (EVar "cases")) (EVar "rest"))))))
(DFunDef false "propRequestsForGo" ((PVar "index") (PVar "file") (PVar "engine") (PVar "seed") (PVar "cases") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EVar "index")) (EVar "file")) (EVar "engine")) (EVar "seed")) (EVar "cases")) (EVar "rest")))
(DTypeSig false "pinSeedOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinSeedOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinSeed")))
(DTypeSig false "pinCasesOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinCasesOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinCases")))
(DTypeSig false "testDeclsReportPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))))))))))
(DFunDef false "testDeclsReportPinned" ((PVar "engines") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasTests") (EVar "userDecls"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportEngines") (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EVar "index")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "testDeclsReportEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))))
(DFunDef false "testDeclsReportEngines" ((PList) PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "testDeclsReportEngines" ((PCons (PVar "e") (PVar "rest")) (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "tagWithEngine") (EVar "e")) (EVar "t")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportOn") (EVar "e")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportEngines") (EVar "rest")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EVar "index"))))
(DTypeSig false "tagWithEngine" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")) (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "tagWithEngine" ((PVar "e") (PTuple (PVar "name") (PVar "line") (PVar "result"))) (ETuple (EVar "e") (EVar "name") (EVar "line") (EVar "result")))
(DTypeSig false "testDeclsReportOn" (TyFun (TyCon "Engine") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))))
(DFunDef false "testDeclsReportOn" ((PVar "engine") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "filterOpt") (PVar "file") (PVar "index")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerTestRows") (EVar "worker"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledTestsReport") (EVar "engine")) (EVar "backend")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EVar "index")))))
(DTypeSig false "compiledTestsReport" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))))
(DFunDef false "compiledTestsReport" ((PVar "engine") (PVar "backend") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "tests") (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EVar "nativeRawTests") (EVar "tsrc")))) (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild PWild (PVar "ordinary") (PVar "pinned"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "index")) (EVar "file")) (EVar "tests")) (EVar "ordinary")) (EVar "pinned"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "ordinary") (PVar "pinned")) (EApp (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EVar "index")) (EVar "file")) (EVar "tests"))) (DoLet false false (PVar "ordinaryResults") (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "ordinary"))) (DoLet false false (PVar "pinnedResults") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EListLit (EVar "t"))))) (EVar "pinned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EVar "index")) (EVar "file")) (EVar "tests")) (EVar "ordinaryResults")) (EVar "pinnedResults")))))))))
(DTypeSig false "notExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")) (TyCon "Bool"))))))
(DFunDef false "notExpectedNativeError" ((PVar "engine") (PVar "index") (PVar "file") (PTuple (PVar "name") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "index")) (EVar "file")) (EVar "name"))))
(DTypeSig false "isExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "isExpectedNativeError" ((PVar "engine") (PVar "index") (PVar "file") (PVar "name")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "pinFromIndex") (EVar "index")) (EVar "file")) (EVar "TestPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EMatch (EFieldAccess (EVar "pin") "pinExpected") (arm (PCon "Some" (PCon "ExpectError" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "nativeTestArms" (TyFun (TyCon "Engine") (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))))))
(DFunDef false "nativeTestArms" ((PVar "engine") (PVar "index") (PVar "file") (PVar "tests")) (ETuple (EApp (EApp (EVar "filterList") (EApp (EApp (EApp (EVar "notExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "index")) (EVar "file"))) (EVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "isExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EVar "index")) (EVar "file")) (EApp (EVar "fst3") (EVar "t"))))) (EVar "tests"))))
(DTypeSig false "nativeTestsWithPinnedErrors" (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "ExResult")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))))))
(DFunDef false "nativeTestsWithPinnedErrors" (PWild PWild PWild (PList) PWild PWild) (EListLit))
(DFunDef false "nativeTestsWithPinnedErrors" ((PVar "engine") (PVar "index") (PVar "file") (PCons (PTuple (PVar "name") (PVar "line") PWild) (PVar "rest")) (PVar "ordinary") (PVar "pinned")) (EIf (EApp (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EVar "index")) (EVar "file")) (EVar "name")) (EMatch (EVar "pinned") (arm (PCons (PList (PVar "result")) (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EVar "index")) (EVar "file")) (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PCons PWild (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EVar "index")) (EVar "file")) (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EVar "index")) (EVar "file")) (EVar "rest")) (EVar "ordinary")) (EListLit))))) (EMatch (EVar "ordinary") (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EVar "index")) (EVar "file")) (EVar "rest")) (EListLit)) (EVar "pinned")))) (arm (PCons (PVar "result") (PVar "ordinaryRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EVar "index")) (EVar "file")) (EVar "rest")) (EVar "ordinaryRest")) (EVar "pinned")))))))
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
(DTypeSig true "runTestOne" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runTestOne" ((PVar "engines") (PVar "report") (PVar "cases") (PVar "filterOpt") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTest") (EVar "engines")) (EVar "report")) (EVar "rtPath")) (EVar "corePath")) (EVar "target")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt"))) (DoExpr (EIf (EApp (EVar "not") (EVar "ok")) (EApp (EVar "stageExit") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EVar "putStrLn") (EApp (EVar "walkAckLine") (EVar "target"))) (ELit LUnit))))))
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
(DTypeSig false "cliTypeErrorField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypeErrorField" ((PCon "None")) (EListLit))
(DFunDef false "cliTypeErrorField" ((PCon "Some" (PVar "errText"))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EVar "errText")))))
(DTypeSig false "cliTypecheckSkippedField" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypecheckSkippedField" ((PCon "False")) (EListLit))
(DFunDef false "cliTypecheckSkippedField" ((PCon "True")) (EListLit (ETuple (ELit (LString "typecheckSkipped")) (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "cliDoctestRunEngineNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "Engine"))))
(DFunDef false "cliDoctestRunEngineNames" ((PList)) (EListLit))
(DFunDef false "cliDoctestRunEngineNames" ((PCons (PTuple (PVar "e") PWild) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "cliDoctestRunEngineNames") (EVar "rest"))))
(DTypeSig false "cliPrimaryEngineName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "cliPrimaryEngineName" ((PList)) (ELit (LString "unknown")))
(DFunDef false "cliPrimaryEngineName" ((PCons (PVar "e") PWild)) (EApp (EVar "engineName") (EVar "e")))
(DTypeSig true "cliGradedTestReportOk" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool"))))))
(DFunDef false "cliGradedTestReportOk" ((PVar "reportError") (PVar "runs") (PVar "props") (PVar "tests")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EVar "reportError")) (EApp (EVar "cliAllDoctestRunsOk") (EVar "runs"))) (EApp (EVar "allGradedPropsPass") (EVar "props"))) (EApp (EVar "allGradedTestsPass") (EVar "tests"))))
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
(DTypeSig true "cliGradedTestReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyFun (TyCon "Bool") (TyCon "Json")))))))))
(DFunDef false "cliGradedTestReportJson" ((PVar "path") (PVar "reportError") (PVar "engines") (PVar "runs") (PVar "props") (PVar "tests") (PVar "typecheckSkipped")) (EBlock (DoLet false false (PVar "runEngines") (EIf (EApp (EVar "isNone") (EVar "reportError")) (EApp (EVar "cliDoctestRunEngineNames") (EVar "runs")) (EVar "engines"))) (DoLet false false (PVar "known") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests")))) (DoLet false false (PVar "merged") (EApp (EVar "cliMergedDoctestRun") (EVar "runs"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "runEngines"))))) (EApp (EVar "cliTypeErrorField") (EVar "reportError"))) (EApp (EVar "cliTypecheckSkippedField") (EVar "typecheckSkipped"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "cliDoctestsJson") (EVar "runs"))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "cliGradedPropJson")) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "cliGradedTestJson")) (EVar "tests")))) (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "merged")) (EApp (EVar "cliCountPassedGradedProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EVar "merged")) (EApp (EVar "runErrors") (EVar "merged"))) (EApp (EVar "cliCountFailedGradedProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EVar "known"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EApp (EApp (EApp (EVar "cliGradedTestReportOk") (EVar "reportError")) (EVar "runs")) (EVar "props")) (EVar "tests")))))))))))))
(DTypeSig true "cliSeedOnFailure" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json"))))))
(DFunDef false "cliSeedOnFailure" ((PVar "reportError") (PVar "ok") (PVar "report")) (EMatch (ETuple (EVar "reportError") (EVar "ok") (EVar "report") (EUnOp "!" (EVar "testSeedRef"))) (arm (PTuple (PCon "None") (PCon "False") (PCon "JObject" (PVar "pairs")) (PCon "Some" (PVar "n"))) () (EApp (EVar "jObject") (EBinOp "++" (EApp (EVar "toList") (EVar "pairs")) (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))))) (arm PWild () (EVar "report"))))
(DTypeSig true "checkTestMdkRoster" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "checkTestMdkRoster" ((PVar "root") (PVar "targets") (PVar "files")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EListLit (ELit (LString "ls-files")) (ELit (LString "--full-name")) (ELit (LString "--"))) (EVar "targets"))) (arm (PCon "Err" PWild) () (EVar "True")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "tracked") (EApp (EApp (EVar "filterList") (EApp (EVar "endsWith") (EVar "testFileSuffix"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "out"))))) (DoLet false false (PVar "relFiles") (EApp (EApp (EVar "map") (EApp (EVar "stripRootPrefix") (EVar "root"))) (EVar "files"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "t")) (EVar "relFiles"))))) (EVar "tracked"))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EVar "True")) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: git-tracked but not discovered: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "missing")))) (ELit (LString ""))))) (DoExpr (EVar "False")))))))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EVar "True"))))
(DTypeSig false "stripRootPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "stripRootPrefix" ((PVar "root") (PVar "p")) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "p")) (EVar "p")))))
(DTypeSig false "testChildArgs" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "testChildArgs" ((PVar "engines") (PVar "report") (PVar "cases") (PVar "filterOpt") (PVar "seedOpt") (PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "test")) (EVar "f") (ELit (LString "--engines")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "engineName")) (EVar "engines"))) (ELit (LString "--cases")) (EApp (EVar "intToString") (EVar "cases"))) (EMatch (EVar "report") (arm (PCon "EveryRow") () (EListLit)) (arm (PCon "OmitPlainPasses") () (EListLit (ELit (LString "--quiet")))))) (EMatch (EVar "filterOpt") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--filter")) (EVar "s"))) (arm (PCon "None") () (EListLit)))) (EMatch (EVar "seedOpt") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--seed")) (EApp (EVar "intToString") (EVar "s")))) (arm (PCon "None") () (EListLit)))) (EApp (EVar "policyFlagArgs") (ELit LUnit))))
(DTypeSig true "testFilesGo" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Bool") (TyCon "Bool")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))))))))))
(DFunDef false "testFilesGo" (PWild PWild PWild PWild PWild PWild PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "testFilesGo" ((PVar "engines") (PVar "report") PWild PWild (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "seedOpt") (PVar "files") (PVar "acc")) (EBlock (DoLet false false (PVar "medaka") (EApp (EVar "executablePath") (ELit LUnit))) (DoLet false false (PVar "childArgvs") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "testChildArgs") (EVar "engines")) (EVar "report")) (EVar "cases")) (EVar "filterOpt")) (EVar "seedOpt"))) (EVar "files"))) (DoLet false false (PVar "jobs") (EApp (EVar "testJobs") (ELit LUnit))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-group"))) (ELit (LString "build"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openGroupWalk") (EVar "medaka")) (EVar "engines")) (EVar "filterOpt")) (EVar "stdlibDir")) (EVar "jobs")) (EVar "files"))))) (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "childJobsPrefix") (EApp (EApp (EVar "min") (EVar "jobs")) (EApp (EVar "length") (EVar "files")))) (EVar "jobs")) (EApp (EApp (EVar "childGcMarkersPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_MARKERS"))) (ELit (LString "")))) (EVar "jobs"))) (EApp (EVar "groupWalkEnv") (EVar "groups")))) (DoLet false false (PVar "argvs") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "f") (PVar "argv")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "seedAssignments") (ELit LUnit)) (EVar "prefix")) (EApp (EVar "childAckPrefix") (EVar "f"))) (EListLit (EVar "medaka"))) (EVar "argv")))) (EVar "files")) (EVar "childArgvs"))) (DoLet false false (PTuple (PVar "failedSoFar") (PVar "seenSoFar")) (EVar "acc")) (DoLet false false (PCon "WalkOutcome" (PVar "failed") (PVar "seen") (PVar "notMissed")) (EIf (EBinOp "<=" (EVar "jobs") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (ELit (LString "env"))) (EVar "files")) (EVar "argvs")) (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "failedSoFar")) (EVar "seenSoFar")) (EVar "False"))) (EApp (EApp (EApp (EVar "testFilesReport") (EVar "files")) (EApp (EApp (EApp (EVar "runCommandBatch") (ELit (LString "env"))) (EVar "jobs")) (EVar "argvs"))) (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "failedSoFar")) (EVar "seenSoFar")) (EVar "False"))))) (DoExpr (EApp (EVar "closeGroupWalk") (EVar "groups"))) (DoExpr (ETuple (EBinOp "||" (EVar "failed") (EBinOp "&&" (EApp (EVar "isSome") (EVar "filterOpt")) (EApp (EVar "not") (EVar "notMissed")))) (EVar "seen")))))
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
(DData Private "WalkOutcome" () ((variant "WalkOutcome" (ConNamed (field "walkFailed" (TyCon "Bool")) (field "walkSeed" (TyCon "Bool")) (field "walkNotMissed" (TyCon "Bool"))))) ())
(DTypeSig false "walkJoin" (TyFun (TyCon "WalkOutcome") (TyFun (TyCon "WalkOutcome") (TyCon "WalkOutcome"))))
(DFunDef false "walkJoin" ((PCon "WalkOutcome" (PVar "f") (PVar "s") (PVar "n")) (PCon "WalkOutcome" (PVar "f2") (PVar "s2") (PVar "n2"))) (EApp (EApp (EApp (EVar "WalkOutcome") (EBinOp "||" (EVar "f") (EVar "f2"))) (EBinOp "||" (EVar "s") (EVar "s2"))) (EBinOp "||" (EVar "n") (EVar "n2"))))
(DTypeSig false "testFilesSerial" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome")))))))
(DFunDef false "testFilesSerial" ((PVar "medaka") (PCons (PVar "f") (PVar "rest")) (PCons (PVar "argv") (PVar "argvs")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EApp (EApp (EApp (EVar "testFilesReport") (EListLit (EVar "f"))) (EListLit (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EVar "argv")))) (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "False")) (EVar "False")) (EVar "False")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (EVar "medaka")) (EVar "rest")) (EVar "argvs")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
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
(DUse false (UseGroup ("tools" "target_parse") ((mem "parseTargetResult" false) (mem "targetRaw" false) (mem "targetDesugared" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResError" false) (mem "ResolvedProgram" false) (mem "TrustClasses" false) (mem "internalGuardFor" false) (mem "openWalk" false) (mem "ownClasses" false) (mem "resErrorLoc" false) (mem "resolveFile" false) (mem "ResolveWalk" false) (mem "resolveGraph" false) (mem "resolveLastAgain" false) (mem "resolveProgramG2" false) (mem "resolvedCore" false) (mem "resolvedErrorsByFile" false) (mem "resolvedErrorsByModule" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedCachedSourcesNotesE" false) (mem "stdlibOwnership" false) (mem "dropPathTriple" false) (mem "modIdToPath" false) (mem "loadErrorMessage" false) (mem "LoadError" true) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false) (mem "canonicalPathId" false) (mem "readDeps" false) (mem "findProjectRoot" false) (mem "findProjectRootOrSelf" false) (mem "readSource" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "EntryTrust" true) (mem "entryTrust" false) (mem "heldEntryTrust" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "readPreludeSources" false) (mem "defaultMedakaRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "loadPreludeElab" false) (mem "treesLoaded" false) (mem "seedStdlibTreeFiles" false) (mem "shippedModuleParser" false) (mem "shippedInputs" false) (mem "withHeldPrelude" false) (mem "FileVerdict" false) (mem "SideFile" true) (mem "PreludeInputs" true) (mem "staleLine" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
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
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "withPrinted" false) (mem "withoutPrinted" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "buildSynthResults" false) (mem "buildSynthDecls" false) (mem "withLineErrors" false) (mem "buildDetailsFrom" false) (mem "doctestFailSuffix" false) (mem "hasUseDecls" false) (mem "printDoctestDetails" false) (mem "runDetails" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "exampleExpected" false) (mem "exampleInput" false) (mem "exampleLabel" false) (mem "exampleLine" false) (mem "synthBinderName" false) (mem "exResultJsonFields" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "runNativeTests" false) (mem "testsHeldByGroup" false))))
(DUse false (UseGroup ("tools" "test_groups") ((mem "closeGroupWalk" false) (mem "groupWalkEnv" false) (mem "openGroupWalk" false))))
(DUse false (UseGroup ("tools" "native_props") ((mem "propLines" false) (mem "runNativePlannedPropRequests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "NativePropLeaf" false) (mem "runMergedNativeArms" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "probeBackendOf" false) (mem "probeBackendReady" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanModule" true) (mem "CustomPlan" true) (mem "GenPlan" false) (mem "PlanEnv" false) (mem "PlanError" true) (mem "PlanErrorReason" true) (mem "customPlansReachable" false) (mem "planErrorText" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false) (mem "runAllPlannedPropRequestsResults" false) (mem "preparePlannedPropRequests" false) (mem "runPreparedPropRequestsResults" false) (mem "streamPreparedPropRequests" false) (mem "PreparedPropRequest" true) (mem "PropHelper" true) (mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" true) (mem "filterProps" false) (mem "filterPropsByName" false) (mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false) (mem "propSeedValue" false))))
(DUse false (UseGroup ("tools" "prop_helpers") ((mem "PropHelpers" true) (mem "propHelpersForPlans" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRequest" true) (mem "EvalWorkerRows" true) (mem "emitEvalPropPrepared" false) (mem "emitEvalPropRow" false) (mem "emitEvalTestRow" false) (mem "emitEvalPropRows" false) (mem "emitEvalPropEnd" false) (mem "decodeEvalPropRows" false) (mem "decodeEvalPropPrefix" false) (mem "propFailureKindJson" false) (mem "startEvalPropWorker" false) (mem "takeEvalPropBootstrap" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "abortLine" false) (mem "testSeedRef" false) (mem "testPolicyRef" false) (mem "policyFlagArgs" false) (mem "seedAssignments" false) (mem "runUnderSeed" false))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "readPolicy" false))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "PinIndex" false) (mem "PinKind" true) (mem "TestExpectedFailure" true) (mem "TestPin" false) (mem "buildPinIndex" false) (mem "pinFromIndex" false) (mem "validatePinNames" false))))
(DUse false (UseGroup ("tools" "test_pins_io") ((mem "loadPinContext" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "GradedTest" false) (mem "gradeProps" false) (mem "gradeTests" false) (mem "gradedPropPassed" false) (mem "gradedTestPassed" false) (mem "gradedPropRaw" false) (mem "gradedTestRaw" false) (mem "knownRedCountProps" false) (mem "knownRedCountTests" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "gradedTestStatus" false) (mem "gradedTestRawStatus" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "test_record") ((mem "noteTestSources" false))))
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
(DTypeSig true "runTest" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))))
(DFunDef false "runTest" ((PVar "engines") (PVar "report") (PVar "runtimeP") (PVar "coreP") (PVar "target") (PVar "roots") (PVar "cases") (PVar "filterOpt")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "besideRuntime") (EVar "runtimeP")) (EVar "coreP"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "error: `core.mdk` must be the one beside `runtime.mdk`, got `")) (EApp (EVar "$core.display") (EVar "coreP"))) (ELit (LString "`"))))) (DoExpr (EVar "False"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EVar "engines")) (EApp (EVar "dirOf") (EVar "runtimeP"))) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "renderTestReportError") (EVar "failure")))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestUnderProfile") (EVar "engines")) (EVar "report")) (EVar "runtimeP")) (EVar "target")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "prepareTarget" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Unit")))))))
(DFunDef false "prepareTarget" ((PVar "engines") (PVar "stdlibDir") (PVar "target")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "target")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le")))) (arm (PCon "None") () (EMatch (EApp (EVar "enginesReady") (EVar "engines")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "TestSetupError") (EApp (EApp (EVar "engineNotReady") (EVar "target")) (EVar "m"))))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "target")))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))
(DTypeSig false "enginesReady" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "enginesReady" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "enginesReady" ((PCons (PVar "engine") (PVar "rest"))) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "probeBackendReady") (EVar "backend"))) (ELam (PWild) (EApp (EVar "enginesReady") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "enginesReady") (EVar "rest")))))
(DTypeSig false "engineNotReady" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "engineNotReady" ((PVar "target") (PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: medaka test ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))
(DTypeSig false "besideRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "besideRuntime" ((PVar "runtimeP") (PVar "coreP")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "coreP")) (ELit (LString "core.mdk"))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "coreP"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "runtimeP"))))))
(DTypeSig false "runTestUnderProfile" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))))
(DFunDef false "runTestUnderProfile" ((PVar "engines") (PVar "report") (PVar "runtimeP") (PVar "target") (PVar "roots") (PVar "cases") (PVar "filterOpt")) (EMatch (EApp (EVar "readPreludeSources") (EApp (EVar "dirOf") (EVar "runtimeP"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "prelude")) () (EMatch (EApp (EVar "readSource") (EVar "target")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "e"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "tsrc")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "tsrc")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "tsrc")) (EVar "target")) (EApp (EApp (EVar "parseErrDiag") (EVar "target")) (EVar "e"))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "userDecls") (EApp (EVar "targetDesugared") (EVar "tsrc"))) (DoLet false false (PVar "exempt") (EBinOp "&&" (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc")) (EApp (EVar "not") (EApp (EVar "typecheckFirst") (EVar "engines"))))) (DoExpr (EApp (EApp (EApp (EVar "exemptNotice") (EVar "exempt")) (EVar "target")) (EVar "userDecls"))) (DoExpr (EMatch (EApp (EApp (EVar "pinIndexForTarget") (EVar "target")) (EVar "userDecls")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PTuple (PVar "file") (PVar "index"))) () (EBlock (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "True")) (EVar "prelude"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveAll") (EVar "engines")) (EVar "report")) (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnRuntimeSrc"))) (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc"))) (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "userDecls")) (EVar "exempt")) (EVar "file")) (EMethodRef "index")))))))))))))))
(DTypeSig false "holdTestPrelude" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "holdTestPrelude" ((PVar "report") (PVar "inputs")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "inputs"))) (DoLet false false (PVar "first") (EApp (EVar "not") (EApp (EVar "treesLoaded") (ELit LUnit)))) (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeElab") (EVar "inputs"))) (DoExpr (EIf (EBinOp "&&" (EVar "report") (EVar "first")) (EBlock (DoExpr (EApp (EVar "reportTestTrees") (EVar "verdict"))) (DoExpr (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "inputs")))))) (ELit LUnit)))))
(DTypeSig false "reportTestTrees" (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestTrees" ((PVar "verdict")) (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EVar "verdict"))))
(DTypeSig false "reportTestLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestLine" () (EApp (EApp (EVar "reportStaleLine") (EVar "failWith")) (EVar "None")))
(DTypeSig false "testDriveInputs" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DriveInputs"))))
(DFunDef false "testDriveInputs" ((PVar "sibling") (PVar "coreDecls")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "withHeldPrelude") (EVar "coreDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)))) (DoExpr (ERecordUpdate (EVar "held") ((fa "diSibling" (EVar "sibling")))))))
(DTypeSig false "pinIndexForTarget" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "PinIndex")))))))
(DFunDef false "pinIndexForTarget" ((PVar "target") (PVar "userDecls")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadPinContext") (EVar "target"))) (ELam ((PVar "context")) (ELet false (PVar "names") (EApp (EApp (EApp (EApp (EVar "validatePinNames") (EFieldAccess (EVar "context") "contextPins")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "propNamesOf") (EVar "userDecls"))) (EApp (EVar "testNamesOf") (EVar "userDecls"))) (EApp (EApp (EVar "$core.andThen") (EVar "names")) (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PVar "index")) (ETuple (EFieldAccess (EVar "context") "contextFile") (EMethodRef "index")))) (EApp (EVar "buildPinIndex") (EFieldAccess (EVar "context") "contextPins")))))))))
(DTypeSig false "typecheckExempt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "typecheckExempt" ((PVar "target") (PVar "userDecls") (PVar "tsrc")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EVar "targetExamples") (EVar "tsrc"))) (EVar "False") (EIf (EApp (EVar "isNewVehiclePath") (EVar "target")) (EVar "False") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EVar "hasProps") (EVar "userDecls")) (EApp (EVar "hasTests") (EVar "userDecls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isNewVehiclePath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isNewVehiclePath" ((PVar "target")) (EIf (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "hasVehicleSegment") (EVar "canon")) (EApp (EVar "underProjectTestDir") (EVar "canon"))) (EApp (EVar "underMedakaRepoTestDir") (EVar "canon"))))) (EVar "False")))
(DTypeSig false "hasVehicleSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasVehicleSegment" ((PVar "path")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filterList") (ELam ((PVar "seg")) (EBinOp "||" (EBinOp "==" (EVar "seg") (ELit (LString "compiler"))) (EBinOp "==" (EVar "seg") (ELit (LString "stdlib")))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "path")))))
(DTypeSig false "underProjectTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underProjectTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "isSome") (EApp (EVar "findProjectRoot") (EVar "d"))) (EVar "False")))))
(DTypeSig false "underMedakaRepoTestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "underMedakaRepoTestDir" ((PVar "target")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "dirOf") (EVar "target"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "d")) (ELit (LString "test"))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "d"))) (ELit (LString "compiler/medaka.toml"))))))))
(DTypeSig false "exemptNotice" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "exemptNotice" ((PCon "False") PWild PWild) (ELit LUnit))
(DFunDef false "exemptNotice" ((PCon "True") (PVar "target") (PVar "userDecls")) (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "typecheckSkipNotice") (EVar "target")) (EVar "userDecls"))))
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
(DTypeSig false "singleFileGateParts" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "TestPair")))))))))))))))
(DFunDef false "singleFileGateParts" ((PCon "True") (PVar "runtimeDecls") (PVar "coreDecls") PWild PWild (PVar "stdlibDir") (PVar "target") (PVar "tsrc") PWild PWild) (EBlock (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "guard") (EApp (EApp (EVar "internalGuardFor") (EFieldAccess (EVar "trust") "etTrusted")) (EFieldAccess (EVar "trust") "etClass"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "resolveProgramG2") (EDictApp "guard")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EApp (EVar "targetDesugared") (EVar "tsrc"))) (arm (PList) () (ETuple (EVar "None") (EVar "None"))) (arm (PVar "errs") () (ETuple (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EVar "errs"))))))) (EVar "None")))))))
(DFunDef false "singleFileGateParts" ((PCon "False") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "userDecls")) (EBlock (DoLet false false (PVar "rootId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "target"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singlePairDrive") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EApp (EApp (EVar "frontUserDecls") (EVar "d")) (EVar "userDecls"))) (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EVar "coreDecls"))) (fa "fiAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "fiTrusted" (EListLit)) (fa "fiClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass"))) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontNamedFile") (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EVar "rootId")) (fa "fnStampedUnder" (ELit (LString "")))))) (ETuple (ELit (LString "")) (ELit (LString "")) (EApp (EVar "targetRaw") (EVar "tsrc"))))))))))) (DoLet false false (PVar "diags") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))) (ETuple (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EVar "diags"))))) (EVar "None")) (ETuple (EVar "None") (EFieldAccess (EVar "front") "foDriven"))))))
(DTypeSig false "singleFileGate" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "TestPair")))))))))))))))
(DFunDef false "singleFileGate" ((PVar "exempt") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "userDecls")) (EBlock (DoLet false false (PTuple (PVar "err") (PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleFileGateParts") (EVar "exempt")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "rsrc")) (EVar "csrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "userDecls"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "gateRefusal") (EVar "exempt")) (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc"))) (EVar "target"))) (EVar "err")) (EVar "held")))))
(DTypeSig false "livePreludeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "livePreludeOf" ((PVar "coreDecls") (PVar "userDecls")) (EIf (EApp (EVar "programIsCore") (EVar "userDecls")) (EListLit) (EVar "coreDecls")))
(DTypeSig false "resolveSingle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram"))))))
(DFunDef false "resolveSingle" ((PVar "runtimeDecls") (PVar "livePrelude") (PVar "rootId") (PVar "decls")) (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "livePrelude"))) (EVar "rootId")) (EVar "decls")))
(DTypeSig false "singleRootScope" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))))
(DFunDef false "singleRootScope" ((PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls")) (EBlock (DoLet false false (PVar "rootId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (EVar "rootId") (EVar "target"))))) (DoExpr (ETuple (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EVar "userDecls")) (EVar "rootId")))))
(DTypeSig false "frontUserDecls" (TyFun (TyCon "FrontDriveIn") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "frontUserDecls" ((PVar "d") (PVar "fallback")) (EMatch (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved")) (arm (PCons (PTuple PWild (PVar "decls")) PWild) () (EVar "decls")) (arm (PList) () (EVar "fallback"))))
(DTypeSig false "singlePairDrive" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "TestPair") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))))
(DFunDef false "singlePairDrive" ((PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EApp (EApp (EVar "singleRootScope") (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))) (DoLet false false (PVar "rawM") (EListLit (ETuple (EVar "rootId") (EVar "userDecls")))) (DoLet false false (PVar "driven") (EIf (EApp (EVar "programIsCore") (EVar "userDecls")) (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EVar "runtimeDecls")) (EVar "livePrelude")) (EVar "rootId")) (EVar "userDecls")) (EVar "resolved"))) (DoLet false false (PTuple (PTuple (PVar "coreM") (PVar "modsM")) (PVar "factsM") PWild (PVar "report") (PVar "outputs")) (EApp (EApp (EVar "elaborateModulesMangledReport") (EApp (EApp (EVar "valueMainCandidate") (EVar "coreDecls")) (EVar "rawM"))) (EVar "driven"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TestPair") (EVar "runtimeDecls")) (EVar "livePrelude")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "report") (EVar "outputs")))))
(DTypeSig false "singleDoctestPhase" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "singleDoctestPhase" ((PVar "phase")) (EBlock (DoLet false false (PVar "paths") (EUnOp "!" (EVar "modulePathMap"))) (DoLet false false (PVar "result") (EApp (EVar "phase") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "paths"))) (DoExpr (EVar "result"))))
(DTypeSig false "gatedDrive" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TrustClasses") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ElabResult"))))))))))))))))
(DFunDef false "gatedDrive" ((PVar "stdlibDir") (PVar "sibling") (PVar "trusted") (PVar "classes") (PVar "rsrc") (PVar "csrc") (PVar "chainKey") (PVar "sources") (PVar "mods") (PVar "written") (PVar "drive")) (EBlock (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (ELam ((PVar "d")) (EApp (EVar "drive") (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)) ((fa "diSibling" (EVar "sibling"))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EApp (EApp (EApp (EVar "DriveUnblockedOf") (EVar "chainKey")) (EVar "NoSteps")) (EVar "written"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (ETuple (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EFieldAccess (EVar "front") "foDiags")) (EFieldAccess (EVar "front") "foDriven")))))
(DTypeSig false "loadGate" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError")))))))
(DFunDef false "loadGate" ((PVar "stdlibDir") (PVar "target") (PVar "le")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "target")) (EVar "le"))))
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
(DTypeSig false "gateRefusal" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "TestReportError") (TyCon "String"))))))
(DFunDef false "gateRefusal" ((PVar "exempt") (PVar "exemptClass") (PVar "target") (PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "renderTestReportError") (EVar "err"))) (DoExpr (EIf (EBinOp "||" (EVar "exempt") (EBinOp "&&" (EVar "exemptClass") (EApp (EVar "namesAlone") (EVar "err")))) (EApp (EApp (EVar "nameGateFail") (EVar "target")) (EVar "text")) (EApp (EApp (EVar "typecheckGateFail") (EVar "target")) (EVar "text"))))))
(DTypeSig false "namesAlone" (TyFun (TyCon "TestReportError") (TyCon "Bool")))
(DFunDef false "namesAlone" ((PCon "TestSetupError" PWild)) (EVar "False"))
(DFunDef false "namesAlone" ((PCon "TestDiagnosticError" (PVar "triples"))) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples"))) (arm (PList) () (EVar "False")) (arm (PVar "errors") () (EApp (EApp (EDictApp "all") (EVar "isNameDiag")) (EVar "errors")))))
(DTypeSig false "isNameDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameDiag" ((PCon "Diag" PWild (PVar "ident") PWild PWild PWild PWild)) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "ident")) (ELit (LString "resolve"))))
(DTypeSig false "exemptResolveGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError"))))))))
(DFunDef false "exemptResolveGate" ((PVar "stdlibDir") (PVar "sources") (PVar "mods") (PVar "written")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EVar "errs"))))) (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "written"))))))
(DTypeSig false "examplesResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))))
(DFunDef false "examplesResolved" ((PVar "walk") (PVar "written") (PVar "stdlibDir") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EApp (EVar "examplesJudged") (EVar "stdlibDir")) (EVar "examples")) (EVar "synthResults")) (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written"))))
(DTypeSig false "injectedResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "injectedResolved" (PWild (PVar "written") (PList)) (EVar "written"))
(DFunDef false "injectedResolved" ((PVar "walk") (PVar "written") (PVar "synthDecls")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedModules") (EVar "written"))) (arm (PCons (PTuple PWild (PVar "entryDecls")) PWild) () (EApp (EApp (EApp (EVar "resolveLastAgain") (EVar "walk")) (EVar "written")) (EBinOp "++" (EVar "entryDecls") (EVar "synthDecls")))) (arm (PList) () (EVar "written"))))
(DTypeSig false "singleExamplesResolved" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))))))
(DFunDef false "singleExamplesResolved" ((PVar "runtimeDecls") (PVar "coreDecls") (PVar "stdlibDir") (PVar "target") (PVar "roots") (PVar "userDecls") (PVar "examples")) (EBlock (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EVar "userDecls"))) (DoLet false false (PVar "synthResults") (EApp (EApp (EVar "buildSynthResults") (EVar "userDecls")) (EVar "examples"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "walk") (ERecordUpdate (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "livePrelude")) ((fa "rwAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "rwClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "examplesJudged") (EVar "stdlibDir")) (EVar "examples")) (EVar "synthResults")) (ELam ((PVar "synthDecls")) (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "target"))) (EBinOp "++" (EVar "userDecls") (EVar "synthDecls"))))))))
(DTypeSig false "examplesJudged" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "ResolvedProgram"))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyCon "ResolvedProgram")))))))))
(DFunDef false "examplesJudged" ((PVar "stdlibDir") (PVar "examples") (PVar "synthResults") (PVar "resolve")) (EMatch (EApp (EVar "buildSynthDecls") (EVar "synthResults")) (arm (PList) () (ETuple (EVar "synthResults") (EVar "None"))) (arm (PVar "synthDecls") () (EBlock (DoLet false false (PVar "resolved") (EApp (EVar "resolve") (EVar "synthDecls"))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EVar "withLineErrors") (EApp (EApp (EVar "resErrorLines") (EVar "examples")) (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "stdlibDir"))) (EApp (EVar "entryResErrors") (EVar "resolved"))))) (EVar "examples")) (EVar "synthResults"))) (DoLet false false (PVar "whole") (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "isOk")) (EVar "judged")) (EApp (EApp (EMethodRef "map") (EVar "isOk")) (EVar "synthResults")))) (DoExpr (ETuple (EVar "judged") (EIf (EVar "whole") (EApp (EVar "Some") (EVar "resolved")) (EVar "None"))))))))
(DTypeSig false "entryResErrors" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "entryResErrors" ((PVar "resolved")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedErrorsByModule") (EVar "resolved"))) (arm (PCons (PTuple PWild (PVar "errs")) PWild) () (EVar "errs")) (arm (PList) () (EListLit))))
(DTypeSig false "resErrorLines" (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "resErrorLines" ((PVar "examples") (PVar "errs")) (EBlock (DoLet false false (PVar "located") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EListLit (ETuple (EVar "line") (EApp (EVar "resErrorText") (EVar "e"))))) (arm (PCon "None") () (EListLit))))) (EVar "errs"))) (DoLet false false (PVar "unlocated") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "ex")) (ETuple (EApp (EVar "exampleLine") (EVar "ex")) (EApp (EVar "resErrorText") (EVar "e"))))) (EVar "examples")))))) (EVar "errs"))) (DoExpr (EApp (EVar "firstMessagePerLine") (EBinOp "++" (EVar "located") (EVar "unlocated"))))))
(DTypeSig false "resErrorText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorText" ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error: ")) (EApp (EVar "$core.display") (EApp (EVar "resDiagText") (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "typecheckSkipNotice" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "typecheckSkipNotice" ((PVar "target") (PVar "userDecls")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: typechecking was skipped for ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": it declares "))) (EApp (EVar "$core.display") (EApp (EVar "skipReasonDecls") (EVar "userDecls")))) (ELit (LString " and no doctests, so an unresolved name is still refused as a name error, but `medaka test` runs it untyped and a runtime error below may be an uncaught type error; to type-check it, run `medaka check "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "`"))))
(DTypeSig false "compiledBuildName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyApp (TyCon "Option") (TyCon "Engine"))))
(DFunDef false "compiledBuildName" ((PVar "engines")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "NativeProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngNative")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "WasmProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngWasm")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "e")) (EApp (EVar "Some") (EVar "VmProbe"))))) (EVar "engines")) (EApp (EVar "Some") (EVar "EngVm")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "skipReasonDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "skipReasonDecls" ((PVar "userDecls")) (EIf (EBinOp "&&" (EApp (EVar "hasTests") (EVar "userDecls")) (EApp (EVar "hasProps") (EVar "userDecls"))) (ELit (LString "`test \"…\"` and `prop \"…\"` decls")) (EIf (EApp (EVar "hasTests") (EVar "userDecls")) (ELit (LString "`test \"…\"` decls")) (EIf (EVar "otherwise") (ELit (LString "`prop \"…\"` decls")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "filterMatchedNothing" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))))
(DFunDef false "filterMatchedNothing" ((PCon "None") PWild PWild) (EVar "False"))
(DFunDef false "filterMatchedNothing" ((PVar "filterOpt") (PVar "tsrc") (PVar "userDecls")) (EBinOp "==" (EApp (EApp (EApp (EVar "selectedCounts") (EVar "filterOpt")) (EVar "tsrc")) (EVar "userDecls")) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))))
(DTypeSig true "selectedCounts" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "selectedCounts" ((PVar "filterOpt") (PVar "tsrc") (PVar "userDecls")) (ETuple (EApp (EVar "listLen") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EVar "tsrc")))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "userDecls")))) (EApp (EVar "listLen") (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EVar "nativeRawTests") (EVar "tsrc"))))))
(DData Private "TestPair" () ((variant "TestPair" (ConPos (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ProgramFacts"))) (variant "TestPairErr" (ConPos (TyCon "String")))) ())
(DData Private "HelperValidation" () ((variant "HelperValidation" (ConPos (TyCon "TestPair") (TyApp (TyCon "List") (TyCon "PropHelper")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DData Private "DoctestTrees" () ((variant "DtPair" (ConPos (TyCon "TestPair"))) (variant "DtSingle" (ConPos (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))) ())
(DTypeAlias false "Prepared" () (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "TestPair"))))
(DData Private "MultiRequest" () ((variant "MultiRequest" (ConNamed (field "mrStdlibDir" (TyCon "String")) (field "mrShipped" (TyApp (TyCon "Option") (TyCon "PreludeInputs"))) (field "mrRuntimeSrc" (TyCon "String")) (field "mrCoreSrc" (TyCon "String")) (field "mrTarget" (TyCon "String")) (field "mrRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "mrExempt" (TyCon "Bool")) (field "mrExemptClass" (TyCon "Bool")) (field "mrTreesUnread" (TyCon "Bool")) (field "mrInjectDoctests" (TyCon "Bool")) (field "mrExamples" (TyApp (TyCon "List") (TyCon "Example"))) (field "mrSynthResults" (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))) (field "mrHeld" (TyCon "Bool"))))) ())
(DTypeSig false "multiRequestOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyCon "MultiRequest"))))))))
(DFunDef false "multiRequestOf" ((PVar "stdlibDir") (PVar "rsrc") (PVar "csrc") (PVar "target") (PVar "roots") (PVar "exempt")) (ERecordCreate "MultiRequest" ((fa "mrStdlibDir" (EVar "stdlibDir")) (fa "mrShipped" (EVar "None")) (fa "mrRuntimeSrc" (EVar "rsrc")) (fa "mrCoreSrc" (EVar "csrc")) (fa "mrTarget" (EVar "target")) (fa "mrRoots" (EVar "roots")) (fa "mrExempt" (EVar "exempt")) (fa "mrExemptClass" (EVar "exempt")) (fa "mrTreesUnread" (EVar "False")) (fa "mrInjectDoctests" (EVar "False")) (fa "mrExamples" (EListLit)) (fa "mrSynthResults" (EListLit)) (fa "mrHeld" (EVar "False")))))
(DTypeSig false "heldByGroup" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "heldByGroup" ((PList (PVar "engine")) (PCon "None") (PVar "target") (PVar "tsrc")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EBinOp "&&" (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EApp (EApp (EApp (EApp (EVar "testsHeldByGroup") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EApp (EVar "nativeRawTests") (EVar "tsrc"))))) (arm (PCon "None") () (EVar "False"))))
(DFunDef false "heldByGroup" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "prepareMultiParts" (TyFun (TyCon "MultiRequest") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyCon "Prepared") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "prepareMultiParts" ((PVar "request")) (EBlock (DoLet false false (PVar "target") (EFieldAccess (EVar "request") "mrTarget")) (DoLet false false (PVar "roots") (EFieldAccess (EVar "request") "mrRoots")) (DoLet false false (PVar "exempt") (EFieldAccess (EVar "request") "mrExempt")) (DoLet false false (PVar "injectDoctests") (EFieldAccess (EVar "request") "mrInjectDoctests")) (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "request") "mrRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "request") "mrCoreSrc")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "request") "mrStdlibDir")) (DoLet false false (PTuple (PVar "loaded") (PVar "sources")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-load"))) (EVar "target")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesNotesE") (EApp (EApp (EVar "shippedModuleParser") (ELam ((PVar "msg")) (EApp (EVar "reportTestLine") (EApp (EVar "Some") (EVar "msg"))))) (EFieldAccess (EVar "request") "mrShipped"))) (EApp (EVar "Ref") (EVar "omEmpty"))) (ELam (PWild) (EVar "None"))) (EVar "target")) (EVar "roots"))))) (DoExpr (EApp (EVar "noteTestSources") (EVar "sources"))) (DoExpr (EMatch (EVar "loaded") (arm (PCon "Err" (PVar "le")) () (ETuple (EApp (EApp (EApp (EVar "loadGate") (EVar "stdlibDir")) (EVar "target")) (EVar "le")) (EApp (EVar "preparedPair") (EApp (EVar "TestPairErr") (EApp (EVar "loadErrorMessage") (EVar "le")))) (EFieldAccess (EVar "request") "mrSynthResults"))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods")))) (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "graphTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "False")) (EVar "trusted")) (EVar "classes")) (EVar "sibling")) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PTuple (PVar "resolved") (PVar "injectedProgram")) (EApp (EApp (EApp (EApp (EApp (EVar "examplesResolved") (EVar "walk")) (EVar "written")) (EVar "stdlibDir")) (EFieldAccess (EVar "request") "mrExamples")) (EFieldAccess (EVar "request") "mrSynthResults"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EVar "exempt") (EFieldAccess (EVar "request") "mrHeld")) (EFieldAccess (EVar "request") "mrTreesUnread")) (EApp (EVar "not") (EVar "injectDoctests"))) (ETuple (EApp (EApp (EApp (EApp (EVar "exemptResolveGate") (EVar "stdlibDir")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EApp (EVar "preparedPair") (EVar "unreadTrees")) (EVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "gate") (PVar "prepared")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (EIf (EVar "injectDoctests") (ELit (LString "check")) (ELit (LString "elaborate")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateFor") (EVar "request")) (EVar "walk")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EApp (EVar "buildSynthDecls") (EVar "resolved"))) (EVar "injectedProgram"))))) (DoExpr (ETuple (EVar "gate") (EVar "prepared") (EVar "resolved"))))))))))))
(DTypeSig false "prepareMulti" (TyFun (TyCon "MultiRequest") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Prepared") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "prepareMulti" ((PVar "request")) (EBlock (DoLet false false (PTuple (PVar "gate") (PVar "prepared") (PVar "resolved")) (EApp (EVar "prepareMultiParts") (EVar "request"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "gateRefusal") (EFieldAccess (EVar "request") "mrExempt")) (EFieldAccess (EVar "request") "mrExemptClass")) (EFieldAccess (EVar "request") "mrTarget"))) (EVar "gate")) (EVar "prepared") (EVar "resolved")))))
(DTypeSig false "elaborateFor" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyCon "Prepared")))))))))))
(DFunDef false "elaborateFor" ((PVar "request") (PVar "walk") (PVar "sources") (PVar "mods") (PVar "written") (PVar "synthDecls") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "request") "mrStdlibDir")) (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "request") "mrRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "request") "mrCoreSrc")) (DoLet false false (PVar "target") (EFieldAccess (EVar "request") "mrTarget")) (DoLet false false (PVar "roots") (EFieldAccess (EVar "request") "mrRoots")) (DoLet false false (PVar "exempt") (EFieldAccess (EVar "request") "mrExempt")) (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoExpr (EIf (EFieldAccess (EVar "request") "mrInjectDoctests") (EBlock (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (DoLet false false (PVar "drive") (EApp (EApp (EApp (EApp (EVar "recordingTestDrive") (EVar "request")) (EVar "sibling")) (EVar "chainKey")) (EVar "mods"))) (DoLet false false (PVar "gate") (EIf (EVar "exempt") (EVar "None") (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "stdlibDir")) (EVar "sibling")) (EFieldAccess (EVar "walk") "rwTrusted")) (EFieldAccess (EVar "walk") "rwClasses")) (EVar "rsrc")) (EVar "csrc")) (EVar "chainKey")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EApp (EVar "drive") (EApp (EApp (EVar "valueMainCandidate") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoExpr (ETuple (EVar "gate") (ELam (PWild) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "injected"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "forceInjected") (EVar "walk")) (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) (EVar "drive")) (EVar "mods")) (EVar "synthDecls")) (EVar "written")) (EVar "injectedProgram")))))))) (EBlock (DoLet false false (PVar "rawModules") (EApp (EVar "desugaredModPairs") (EVar "mods"))) (DoLet false false (PVar "drive") (EApp (EApp (EApp (EVar "oneShotElab") (EVar "request")) (EVar "mods")) (EVar "sibling"))) (DoExpr (EIf (EVar "exempt") (EMatch (EApp (EApp (EApp (EApp (EVar "exemptResolveGate") (EVar "stdlibDir")) (EVar "sources")) (EVar "mods")) (EVar "written")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "elaborated") PWild PWild) (EApp (EVar "drive") (EVar "written"))) (DoExpr (ETuple (EVar "None") (EApp (EVar "preparedPair") (EApp (EApp (EApp (EApp (EApp (EVar "pairOfElab") (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) (EVar "rawModules")) (EVar "elaborated"))))))) (arm (PVar "refused") () (ETuple (EVar "refused") (EApp (EVar "preparedPair") (EVar "unelaboratedTrees"))))) (EBlock (DoLet false false (PTuple (PVar "gate") (PVar "elaborated")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "stdlibDir")) (EVar "sibling")) (EFieldAccess (EVar "walk") "rwTrusted")) (EFieldAccess (EVar "walk") "rwClasses")) (EVar "rsrc")) (EVar "csrc")) (EApp (EApp (EVar "chainKeyOf") (EVar "target")) (EVar "roots"))) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "drive"))) (DoExpr (ETuple (EVar "gate") (EApp (EVar "preparedPair") (EApp (EApp (EApp (EVar "option") (EVar "unelaboratedTrees")) (EApp (EApp (EApp (EApp (EVar "pairOfElab") (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) (EVar "rawModules"))) (EVar "elaborated")))))))))))))
(DTypeSig false "oneShotElab" (TyFun (TyCon "MultiRequest") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "oneShotElab" ((PVar "request") (PVar "mods") (PVar "sibling") (PVar "resolved")) (EBlock (DoLet false false (PVar "coreDecls") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "decls") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PVar "valueMain") (EApp (EApp (EVar "valueMainCandidate") (EVar "coreDecls")) (EVar "decls"))) (DoLet false false (PVar "inputs") (EApp (EApp (EVar "testDriveInputs") (EVar "sibling")) (EVar "coreDecls"))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "mods")) (EVar "resolved"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "savedTreeKeys") (EApp (EVar "omKeys") (EVar "seeded"))) (EVar "mods")) (EVar "resolved")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "inputs")) (EVar "valueMain")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved")))))))
(DTypeSig false "seedTestTrees" (TyFun (TyCon "MultiRequest") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "seedTestTrees" ((PVar "request") (PVar "mods") (PVar "resolved")) (EMatch (EFieldAccess (EVar "request") "mrShipped") (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "prelude")) () (EBlock (DoLet false false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EFieldAccess (EVar "request") "mrTarget")) (EFieldAccess (EVar "request") "mrRoots")) (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "seedStdlibTreeFiles") (EVar "failWith")) (EVar "prelude")) (EVar "owned")) (EVar "mods")) (EApp (EVar "resolvedModules") (EVar "resolved"))))))))
(DTypeSig false "pairOfElab" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ElabResult") (TyCon "TestPair")))))))
(DFunDef false "pairOfElab" ((PVar "sibling") (PVar "rsrc") (PVar "csrc") (PVar "modules") (PVar "elaborated")) (EMatch (EVar "elaborated") (arm (PRec "ElabResult" ((rf "erCore" (PVar "coreE")) (rf "erModules" (PVar "modulesE"))) true) () (EApp (EApp (EApp (EApp (EApp (EVar "uncurryPair") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (EVar "modules")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EVar "sibling")) (ETuple (EVar "coreE") (EVar "modulesE")))) (EApp (EApp (EVar "withSibling") (EVar "sibling")) (EApp (EVar "factsOfElab") (EVar "elaborated")))))))
(DTypeSig false "unelaboratedTrees" (TyCon "TestPair"))
(DFunDef false "unelaboratedTrees" () (EApp (EVar "TestPairErr") (ELit (LString "medaka test: internal error: a graph resolve rejected has no elaborated trees"))))
(DTypeAlias false "TestTreeDrive" () (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DTypeSig false "recordingTestDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "TestTreeDrive"))))))
(DFunDef false "recordingTestDrive" ((PVar "request") (PVar "sibling") (PVar "chainKey") (PVar "mods")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PVar "keys") (EMatch (EFieldAccess (EVar "held") "value") (arm (PCon "Some" (PVar "before")) () (EVar "before")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "mods")) (EVar "resolved"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "RecordingWithTrees") (EFieldAccess (EApp (EVar "graphIdOf") (EVar "mods")) "giSteps")) (EVar "seeded"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "held")) (EApp (EVar "Some") (EVar "first")))) (DoExpr (EVar "first")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EApp (EApp (EVar "testDriveInputs") (EVar "sibling")) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EVar "valueMain")) (EVar "chainKey")) (EVar "keys")) (EVar "resolved"))))))))
(DTypeSig false "preparedPair" (TyFun (TyCon "TestPair") (TyCon "Prepared")))
(DFunDef false "preparedPair" ((PVar "pair")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EVar "omEmpty"))) (DoExpr (EVar "pair")))))
(DTypeSig false "injectedExampleDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "injectedExampleDiags" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "exampleDiagLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "exampleDiagLines" ((PVar "perMod")) (EMatch (EApp (EVar "reverseL") (EVar "perMod")) (arm (PCons (PTuple PWild (PTuple (PVar "errs") PWild)) PWild) () (EApp (EVar "firstMessagePerLine") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "TcDiag" PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (PVar "msg") PWild PWild) () (EListLit (ETuple (EVar "line") (EVar "msg")))) (arm PWild () (EListLit))))) (EVar "errs")))) (arm (PList) () (EVar "omEmpty"))))
(DTypeSig false "firstMessagePerLine" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "firstMessagePerLine" ((PVar "lineMsgs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "line") (PVar "msg"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "line"))) (EVar "msg")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "lineMsgs")))
(DTypeSig false "forceInjected" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TestTreeDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyCon "TestPair"))))))))))))
(DFunDef false "forceInjected" ((PVar "walk") (PVar "sibling") (PVar "rsrc") (PVar "csrc") (PVar "drive") (PVar "mods") (PVar "synthDecls") (PVar "written") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "injected") (EApp (EApp (EVar "injectIntoLast") (EVar "synthDecls")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PVar "resolved") (EMatch (EVar "injectedProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written")) (EVar "synthDecls"))))) (DoLet false false (PTuple (PVar "elab") PWild PWild) (EApp (EApp (EVar "drive") (EVar "False")) (EVar "resolved"))) (DoExpr (EMatch (EVar "elab") (arm (PRec "ElabResult" ((rf "erPerModule" (PVar "perModule"))) true) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EApp (EVar "exampleDiagLines") (EVar "perModule")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pairOfElab") (EVar "sibling")) (EVar "rsrc")) (EVar "csrc")) (EVar "injected")) (EVar "elab")))))))))
(DTypeSig false "phaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Prepared") (TyEffect ("IO") None (TyCon "TestPair"))))))
(DFunDef false "phaseTrees" ((PVar "engines") (PVar "userDecls") (PVar "prepared")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EVar "userDecls")) (EVar "unreadTrees") (EApp (EVar "prepared") (ELit LUnit))))
(DTypeSig false "treesUnread" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "treesUnread" ((PVar "engines") (PVar "userDecls")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EVar "engines"))) (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls")))))
(DTypeSig false "hasInterpEngine" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "hasInterpEngine" ((PList)) (EVar "False"))
(DFunDef false "hasInterpEngine" ((PCons (PCon "EngInterp") PWild)) (EVar "True"))
(DFunDef false "hasInterpEngine" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasInterpEngine") (EVar "rest")))
(DTypeSig false "unreadTrees" (TyCon "TestPair"))
(DFunDef false "unreadTrees" () (EApp (EVar "TestPairErr") (ELit (LString "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"))))
(DTypeSig false "uncurryPair" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyCon "ProgramFacts") (TyCon "TestPair")))))))
(DFunDef false "uncurryPair" ((PVar "runtimeDecls") (PVar "rawCore") (PVar "rawModules") (PTuple (PVar "core") (PVar "mods")) (PVar "facts")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TestPair") (EVar "runtimeDecls")) (EVar "rawCore")) (EVar "core")) (EVar "rawModules")) (EVar "mods")) (EVar "facts")))
(DTypeSig false "prepareSingle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "TestPair"))))))))
(DFunDef false "prepareSingle" ((PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "prepareSingleDiags") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))))
(DTypeSig false "prepareSingleDiags" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyCon "TestPair") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))))))
(DFunDef false "prepareSingleDiags" ((PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EApp (EApp (EVar "singleRootScope") (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))) (DoExpr (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "helperElaboration") (EVar "runtimeDecls")) (EVar "livePrelude")) (EListLit (ETuple (EVar "rootId") (EVar "userDecls")))) (EListLit)))))))
(DTypeSig false "perfRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))))
(DFunDef false "perfRow" ((PVar "label") (PVar "ops") (PVar "work")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EApp (EVar "perfEnabled") (ELit LUnit))) (EVar "label")) (EBinOp "-" (EApp (EVar "now") (ELit LUnit)) (EVar "t0"))) (EVar "ops"))) (DoExpr (EVar "result"))))
(DTypeSig false "planPropRequestsTimed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyTuple (TyCon "PlanEnv") (TyApp (TyCon "List") (TyCon "PreparedPropRequest"))))))))))
(DFunDef false "planPropRequestsTimed" ((PVar "root") (PVar "modules") (PVar "requests") (PVar "rootProps")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "prop-plan"))) (EVar "root")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "preparePlannedPropRequests") (EVar "root")) (EVar "modules")) (EVar "requests")) (EVar "rootProps")))))
(DTypeSig false "driveAll" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyCon "Bool")))))))))))))))))))
(DFunDef false "driveAll" ((PVar "engines") (PVar "report") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "userDecls") (PVar "exempt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "hasUseDecls") (EVar "userDecls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveMulti") (EVar "engines")) (EVar "report")) (EVar "rsrc")) (EVar "csrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "userDecls")) (EVar "exempt")) (EVar "file")) (EMethodRef "index")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "gate") (PVar "held")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleFileGate") (EVar "exempt")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "rsrc")) (EVar "csrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "userDecls"))) (DoExpr (EMatch (EVar "gate") (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "False")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "driveSingle") (EVar "engines")) (EVar "report")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "userDecls")) (EVar "held")) (EVar "file")) (EMethodRef "index")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "driveMulti" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyCon "Bool")))))))))))))))))
(DFunDef false "driveMulti" ((PVar "engines") (PVar "report") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "userDecls") (PVar "exempt") (PVar "file") (PVar "index")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoLet false false (PVar "allExamples") (EApp (EVar "targetExamples") (EVar "tsrc"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EVar "allExamples"))) (DoLet false false (PVar "gated") (EApp (EVar "prepareMulti") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiRequestOf") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "roots")) (EVar "exempt")) ((fa "mrExemptClass" (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc"))) (fa "mrShipped" (EApp (EVar "Some") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")))) (fa "mrTreesUnread" (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EVar "userDecls"))) (fa "mrInjectDoctests" (EBinOp "&&" (EApp (EVar "hasInterpEngine") (EVar "engines")) (EApp (EVar "isNonEmptyL") (EVar "allExamples")))) (fa "mrExamples" (EVar "examples")) (fa "mrSynthResults" (EApp (EApp (EVar "buildSynthResults") (EVar "userDecls")) (EVar "examples"))) (fa "mrHeld" (EApp (EApp (EApp (EApp (EVar "heldByGroup") (EVar "engines")) (EVar "filterOpt")) (EVar "target")) (EVar "tsrc"))))))) (DoExpr (EMatch (EVar "gated") (arm (PTuple (PCon "Some" (PVar "refusal")) PWild PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "False")))) (arm (PTuple (PCon "None") (PVar "prepared") (PVar "synthResults")) () (EIf (EApp (EApp (EApp (EVar "filterMatchedNothing") (EVar "filterOpt")) (EVar "tsrc")) (EVar "userDecls")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EVar "target"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PVar "pair") (EApp (EApp (EApp (EVar "phaseTrees") (EVar "engines")) (EVar "userDecls")) (EVar "prepared"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "engines")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "True")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (EApp (EVar "armAbortReport") (EVar "engines"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctestsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "engines")) (EVar "report")) (EApp (EVar "DtPair") (EVar "pair"))) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "PropsAndTests")) (EVar "engines")) (EVar "stdlibDir")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoLet false false (PTuple (PVar "propsOk") (PVar "propsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "engines")) (EVar "report")) (EVar "pair")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "testsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "engines")) (EVar "report")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EVar "engines")) (EVar "target")) (EListLit (EVar "doctestsTally") (EVar "propsTally") (EVar "testsTally")))) (DoExpr (EApp (EVar "seedHintUnless") (EBinOp "&&" (EBinOp "&&" (EVar "doctestsOk") (EVar "propsOk")) (EVar "testsOk")))))))))))
(DTypeSig false "driveSingle" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "TestPair")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyCon "Bool")))))))))))))))))
(DFunDef false "driveSingle" ((PVar "engines") (PVar "report") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "userDecls") (PVar "held") (PVar "file") (PVar "index")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EVar "tsrc")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "filterMatchedNothing") (EVar "filterOpt")) (EVar "tsrc")) (EVar "userDecls")) (EBlock (DoExpr (EApp (EVar "filterMatchedNothingNotice") (EVar "target"))) (DoExpr (EVar "False"))) (EBlock (DoLet false false (PTuple (PVar "synthResults") (PVar "examplesProgram")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "stdlibDir")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "examples"))) (DoLet false false (PVar "laterPhases") (EBinOp "||" (EApp (EVar "hasProps") (EVar "userDecls")) (EApp (EVar "hasTests") (EVar "userDecls")))) (DoLet false false (PVar "trees") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EVar "engines")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "native")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "engines")) (EVar "trees")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "laterPhases")) (EVar "True")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (EApp (EVar "armAbortReport") (EVar "engines"))) (DoLet false false (PTuple (PVar "doctestsOk") (PVar "doctestsTally")) (EApp (EVar "singleDoctestPhase") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runDoctests") (EVar "engines")) (EVar "report")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DtSingle") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "examplesProgram"))) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))))) (DoExpr (EIf (EVar "laterPhases") (EBlock (DoLet false false (PVar "pair") (EMatch (EVar "early") (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EVar "trees") (ELit LUnit))))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EVar "PropsAndTests")) (EVar "engines")) (EVar "stdlibDir")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoLet false false (PTuple (PVar "propsOk") (PVar "propsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropsPinned") (EVar "engines")) (EVar "report")) (EVar "pair")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoLet false false (PTuple (PVar "testsOk") (PVar "testsTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestDeclsPinned") (EVar "engines")) (EVar "report")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EVar "engines")) (EVar "target")) (EListLit (EVar "doctestsTally") (EVar "propsTally") (EVar "testsTally")))) (DoExpr (EApp (EVar "seedHintUnless") (EBinOp "&&" (EBinOp "&&" (EVar "doctestsOk") (EVar "propsOk")) (EVar "testsOk"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "printTotalLine") (EVar "engines")) (EVar "target")) (EListLit (EVar "doctestsTally")))) (DoExpr (EApp (EVar "seedHintUnless") (EVar "doctestsOk")))))))))))
(DTypeSig false "singlePhaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "TestPair")) (TyEffect ("IO") None (TyCon "TestPair"))))))))))
(DFunDef false "singlePhaseTrees" ((PVar "engines") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls") (PVar "held")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EVar "userDecls")) (EVar "unreadTrees") (EMatch (EVar "held") (arm (PCon "Some" (PVar "pair")) () (EVar "pair")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "prepareSingle") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))))))
(DTypeSig false "mergesNativeArms" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyCon "Bool")))))))))))
(DFunDef false "mergesNativeArms" ((PList (PVar "engine")) (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "includeTests") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "probeBackendOf") (EVar "engine"))) (EApp (EVar "not") (EApp (EVar "programIsCore") (EVar "userDecls")))) (EBinOp "/=" (EApp (EVar "baseOf") (EVar "target")) (ELit (LString "core.mdk")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "isNone") (EApp (EVar "exampleExpected") (EVar "e"))))) (EVar "examples")))) (EBinOp ">=" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeProbeCount") (EVar "engine")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "includeTests")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")) (ELit (LInt 2)))))
(DFunDef false "mergesNativeArms" (PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "nativeProbeCount" (TyFun (TyCon "Engine") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyCon "Int"))))))))))
(DFunDef false "nativeProbeCount" ((PVar "engine") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "includeTests") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "doctests") (EIf (EApp (EVar "isNonEmptyL") (EVar "examples")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoLet false false (PVar "tests") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "engine")) (EVar "includeTests")) (EVar "userDecls")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")) (arm (PCon "Some" (PTuple PWild (PVar "pinned"))) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "pinned")))) (arm (PCon "None") () (ELit (LInt 0))))) (DoLet false false (PVar "props") (EIf (EApp (EVar "hasProps") (EVar "userDecls")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "+" (EBinOp "+" (EVar "doctests") (EVar "tests")) (EVar "props")))))
(DTypeSig false "nativeTestArmsOf" (TyFun (TyCon "Engine") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))))))))))
(DFunDef false "nativeTestArmsOf" ((PVar "engine") (PVar "includeTests") (PVar "userDecls") (PVar "tsrc") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EBinOp "&&" (EVar "includeTests") (EApp (EVar "hasTests") (EVar "userDecls"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EVar "nativeRawTests") (EVar "tsrc"))))) (EVar "None")))
(DTypeSig false "multiNativeRuns" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))))))))
(DFunDef false "multiNativeRuns" ((PVar "engines") (PVar "pair") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults") (PVar "includeTests") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergesNativeArms") (EVar "engines")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "includeTests")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (EVar "engines")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "includeTests")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))
(DTypeSig false "singleNativeRuns" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "TestPair"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestPair")) (TyApp (TyCon "Option") (TyCon "NativeArmResults"))))))))))))))))))
(DFunDef false "singleNativeRuns" ((PVar "engines") (PVar "trees") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults") (PVar "laterPhases") (PVar "includeTests") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "merges") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergesNativeArms") (EVar "engines")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "includeTests")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoLet false false (PVar "early") (EIf (EBinOp "&&" (EVar "merges") (EVar "laterPhases")) (EApp (EVar "Some") (EApp (EVar "trees") (ELit LUnit))) (EVar "None"))) (DoExpr (ETuple (EVar "early") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeRunsFor") (EVar "merges")) (EVar "engines")) (EApp (EApp (EVar "optionOr") (EVar "unreadTrees")) (EVar "early"))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "includeTests")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))))
(DTypeSig false "nativeRunsFor" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))))))))))))))
(DFunDef false "nativeRunsFor" ((PCon "True") (PList (PVar "engine")) (PVar "pair") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults") (PVar "includeTests") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "backend")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runMergedNativeArms") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EIf (EApp (EVar "isNonEmptyL") (EVar "examples")) (EApp (EVar "Some") (ETuple (EVar "examples") (EVar "synthResults"))) (EVar "None"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestArmsOf") (EVar "engine")) (EVar "includeTests")) (EVar "userDecls")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativePropPhase") (EVar "engine")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))) (EApp (EVar "probeBackendOf") (EVar "engine"))))
(DFunDef false "nativeRunsFor" (PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "nativePropPhase" (TyFun (TyCon "Engine") (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyFun (TyCon "NativePropLeaf") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))
(DFunDef false "nativePropPhase" ((PVar "engine") (PVar "pair") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index") (PVar "leaf")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "pair") (arm (PCon "TestPairErr" PWild) () (EListLit)) (arm (PCon "TestPair" (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesInProcess") (EVar "leaf")) (EListLit (EVar "engine"))) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nativePropRowsOr" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))
(DFunDef false "nativePropRowsOr" ((PList (PVar "engine")) (PVar "native") (PVar "run")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild (PVar "rows") PWild PWild)) () (EVar "rows")) (arm (PCon "None") () (EApp (EVar "run") (ELit LUnit)))))
(DFunDef false "nativePropRowsOr" (PWild PWild (PVar "run")) (EApp (EVar "run") (ELit LUnit)))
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
(DTypeSig false "runDoctests" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))))))
(DFunDef false "runDoctests" ((PVar "engines") (PVar "report") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "running doctests in ")) (EVar "target")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (EMatch (EVar "examples") (arm (PList) () (EBlock (DoExpr (EMatch (EVar "report") (arm (PCon "EveryRow") () (EApp (EVar "putStrLn") (ELit (LString "  (no doctests found)")))) (arm (PCon "OmitPlainPasses") () (ELit LUnit)))) (DoExpr (ETuple (EVar "True") (EVar "noTally"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEngines") (EVar "engines")) (EVar "report")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))))))
(DTypeSig false "runEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))))))
(DFunDef false "runEngines" ((PList (PVar "e")) (PVar "report") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "target")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "e")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))))
(DFunDef false "runEngines" ((PVar "engines") (PVar "report") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "engines")) (EVar "report")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))
(DTypeSig false "runEnginesTagged" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally")))))))))))))
(DFunDef false "runEnginesTagged" ((PList) PWild PWild PWild PWild PWild PWild PWild PWild) (ETuple (EVar "True") (EVar "noTally")))
(DFunDef false "runEnginesTagged" ((PCons (PVar "e") (PVar "rest")) (PVar "report") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "-- ")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "e")))) (ELit (LString " --"))))) (DoLet false false (PTuple (PVar "ok") (PVar "tally")) (EApp (EApp (EApp (EVar "reportDoctests") (EVar "report")) (EVar "target")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "e")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))) (DoLet false false (PTuple (PVar "restOk") (PVar "restTally")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEnginesTagged") (EVar "rest")) (EVar "report")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (DoExpr (ETuple (EBinOp "&&" (EVar "ok") (EVar "restOk")) (EApp (EApp (EVar "tallyAdd") (EVar "tally")) (EVar "restTally"))))))
(DTypeSig true "runChosenOn" (TyFun (TyCon "Engine") (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "RunResult")))))))))))
(DFunDef false "runChosenOn" ((PVar "engine") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "runChosen") (EVar "trees")) (EVar "examples")) (EVar "synthResults"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledDoctests") (EVar "engine")) (EVar "backend")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))))
(DTypeSig false "compiledDoctests" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "RunResult")))))))))))
(DFunDef false "compiledDoctests" ((PVar "engine") (PVar "backend") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild (PVar "result") PWild PWild PWild)) () (EVar "result")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runNativeDoctests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))))
(DTypeSig false "runChosen" (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "RunResult"))))))
(DFunDef false "runChosen" ((PCon "DtPair" (PCon "TestPairErr" (PVar "e"))) (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Err") (EVar "e"))) (EVar "synthResults")) (EVar "examples")))
(DFunDef false "runChosen" ((PCon "DtPair" (PCon "TestPair" (PVar "_runtimeM") (PVar "_rawCoreM") (PVar "coreM") (PVar "_rawM") (PVar "modsM") (PVar "facts"))) (PVar "examples") (PVar "synthResults")) (EBlock (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreM")) (EVar "modsM"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EFieldAccess (EVar "injectedExampleDiags") "value")) (EVar "synthResults")) (EVar "examples"))))) (DoExpr (EApp (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "synthResults")) (EVar "examples")))))
(DFunDef false "runChosen" ((PCon "DtSingle" (PVar "runtimeDecls") (PVar "coreDecls") (PVar "target") (PVar "roots") (PVar "userDecls") (PVar "examplesProgram")) (PVar "examples") (PVar "synthResults")) (EBlock (DoLet false false (PVar "allUser") (EBinOp "++" (EVar "userDecls") (EApp (EVar "buildSynthDecls") (EVar "synthResults")))) (DoLet false false (PVar "isCore") (EApp (EVar "programIsCore") (EVar "userDecls"))) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EVar "userDecls"))) (DoLet false false (PVar "resolved") (EMatch (EVar "examplesProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EVar "runtimeDecls")) (EVar "livePrelude")) (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "target"))) (EVar "allUser"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (ELit (LString "__main__")) (EVar "target"))))) (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EVar "livePrelude"))) (EVar "resolved"))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "perModule") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "rendered") (EBlock (DoLet false false (PVar "env") (EIf (EVar "isCore") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EListLit)) (ETuple (ELit (LString "__main__")) (EBinOp "++" (EVar "coreE") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE"))))) (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreE")) (ETuple (ELit (LString "__main__")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesE")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "renderExamples") (EVar "env")) (EApp (EVar "exampleDiagLines") (EVar "perModule"))) (EVar "synthResults")) (EVar "examples"))))) (DoExpr (EApp (EApp (EApp (EVar "buildDetailsFrom") (EApp (EVar "Ok") (EVar "rendered"))) (EVar "synthResults")) (EVar "examples")))))
(DTypeSig false "renderExamples" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "renderExamples" ((PVar "env") (PVar "diags") (PVar "synthResults") (PVar "examples")) (EApp (EApp (EApp (EApp (EApp (EVar "renderExamplesGo") (EVar "env")) (EVar "diags")) (EVar "synthResults")) (ELit (LInt 0))) (EVar "examples")))
(DTypeSig false "renderExamplesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "renderExamplesGo" (PWild PWild PWild PWild (PList)) (EListLit))
(DFunDef false "renderExamplesGo" (PWild PWild (PList) PWild (PCons PWild PWild)) (EListLit))
(DFunDef false "renderExamplesGo" ((PVar "env") (PVar "diags") (PCons (PVar "sr") (PVar "srRest")) (PVar "i") (PCons (PVar "ex") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "renderOneExample") (EVar "env")) (EVar "diags")) (EVar "sr")) (EVar "i")) (EVar "ex")) (EApp (EApp (EApp (EApp (EApp (EVar "renderExamplesGo") (EVar "env")) (EVar "diags")) (EVar "srRest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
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
(DTypeSig false "runPropsPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))))))))
(DFunDef false "runPropsPinned" ((PVar "engines") (PVar "report") (PVar "pair") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EMatch (EVar "pair") (arm (PCon "TestPairErr" (PVar "err")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "err"))) (DoExpr (ETuple (EVar "False") (EVar "noTally"))))) (arm (PCon "TestPair" (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "gradeProps") (EMethodRef "index")) (EVar "file")) (EApp (EApp (EApp (EVar "nativePropRowsOr") (EVar "engines")) (EVar "native")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "engines")) (EVar "worker")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))))) (DoLet false false (PVar "ok") (EApp (EApp (EVar "printGradedPropRows") (EVar "None")) (EApp (EApp (EVar "quietPropRows") (EVar "report")) (EVar "rows")))) (DoExpr (EApp (EApp (EVar "printPropSummary") (EVar "target")) (EVar "rows"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedProps") (EVar "rows"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedProps") (EVar "rows"))) (fa "tallyErrors" (ELit (LInt 0))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountProps") (EVar "rows")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DTypeSig false "runTestDeclsPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Tally"))))))))))))))
(DFunDef false "runTestDeclsPinned" ((PVar "engines") (PVar "report") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasTests") (EVar "userDecls"))) (ETuple (EVar "True") (EVar "noTally")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "gradeTests") (EMethodRef "index")) (EVar "file")) (EApp (EVar "testRowsForPins") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EVar "printGradedTestRows") (EVar "engines")) (EVar "report")) (EVar "target")) (EVar "rows"))) (DoExpr (ETuple (EVar "ok") (ERecordCreate "Tally" ((fa "tallyPassed" (EApp (EVar "cliCountPassedGradedTests") (EVar "rows"))) (fa "tallyFailed" (EApp (EVar "cliCountFailedGradedTests") (EVar "rows"))) (fa "tallyErrors" (EApp (EVar "snd") (EApp (EVar "gradedTestHumanFailureCounts") (EVar "rows")))) (fa "tallyKnownRed" (EApp (EVar "knownRedCountTests") (EVar "rows")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DTypeSig false "rootTestsOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))))
(DFunDef false "rootTestsOf" ((PVar "filterOpt") (PVar "tsrc") (PVar "modsM") (PVar "userDecls")) (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EApp (EVar "attachRawLines") (EApp (EVar "testLineTests") (EVar "tsrc"))) (EApp (EVar "collectTests") (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))))))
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
(DTypeSig true "runTestReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyCon "Bool")))))))))))))
(DFunDef false "runTestReport" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls")) (EBlock (DoLet false false (PTuple (PVar "err") (PVar "runs") (PVar "props") (PVar "tests") (PVar "skipped")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestReportPinned") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "tsrc")) (EApp (EVar "targetDesugared") (EVar "tsrc"))) (EVar "stdlibDir")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")) (ELit (LString ""))) (EVar "omEmpty"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "renderTestReportError")) (EVar "err")) (EVar "runs") (EVar "props") (EVar "tests") (EVar "skipped")))))
(DTypeSig false "runTestReportPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyCon "Bool"))))))))))))))))
(DFunDef false "runTestReportPinned" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (DoLet false false (PVar "coreDecls") (EApp (EVar "desugaredPrelude") (EVar "coreSrc"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "exempt") (EBinOp "&&" (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc")) (EApp (EVar "not") (EApp (EVar "typecheckFirst") (EVar "engines"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EVar "userDecls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportMulti") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")) (EVar "userDecls")) (EVar "exempt")) (EVar "file")) (EMethodRef "index")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleFileGateParts") (EVar "exempt")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "userDecls")) (arm (PTuple (PCon "Some" (PVar "errText")) PWild) () (ETuple (EApp (EVar "Some") (EVar "errText")) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PTuple (PCon "None") (PVar "held")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportSingle") (EVar "engines")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "stdlibDir")) (EVar "target")) (EVar "tsrc")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")) (EVar "userDecls")) (EVar "exempt")) (EVar "held")) (EVar "file")) (EMethodRef "index"))))))))
(DTypeSig true "runTestGradedReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool"))))))))))))))
(DFunDef false "runTestGradedReport" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls")) (EBlock (DoLet false false (PTuple (PVar "err") (PVar "runs") (PVar "props") (PVar "tests") (PVar "skipped")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestGradedReportParts") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "stdlibDir")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "renderTestReportError")) (EVar "err")) (EVar "runs") (EVar "props") (EVar "tests") (EVar "skipped")))))
(DTypeSig true "runTestGradedReportParts" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool"))))))))))))))
(DFunDef false "runTestGradedReportParts" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls")) (EMatch (EApp (EApp (EApp (EVar "prepareTarget") (EVar "engines")) (EVar "stdlibDir")) (EVar "target")) (arm (PCon "Err" (PVar "failure")) () (ETuple (EApp (EVar "Some") (EVar "failure")) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gradedReportUnderProfile") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "stdlibDir")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")))))
(DTypeSig false "gradedReportUnderProfile" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "GradedProp")) (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool"))))))))))))))
(DFunDef false "gradedReportUnderProfile" ((PVar "engines") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls")) (EMatch (EApp (EVar "loadPinContext") (EVar "target")) (arm (PCon "Err" (PVar "err")) () (ETuple (EApp (EVar "Some") (EApp (EVar "TestSetupError") (EVar "err"))) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PCon "Ok" (PVar "context")) () (EMatch (EApp (EApp (EApp (EApp (EVar "validatePinNames") (EFieldAccess (EVar "context") "contextPins")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "propNamesOf") (EVar "userDecls"))) (EApp (EVar "testNamesOf") (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (ETuple (EApp (EVar "Some") (EApp (EVar "TestSetupError") (EVar "err"))) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "buildPinIndex") (EFieldAccess (EVar "context") "contextPins")) (arm (PCon "Err" (PVar "err")) () (ETuple (EApp (EVar "Some") (EApp (EVar "TestSetupError") (EVar "err"))) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PCon "Ok" (PVar "index")) () (EBlock (DoLet false false (PTuple (PVar "reportError") (PVar "runs") (PVar "props") (PVar "tests") (PVar "skipped")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestReportPinned") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "stdlibDir")) (EVar "cases")) (EVar "filterOpt")) (EVar "includeTestDecls")) (EFieldAccess (EVar "context") "contextFile")) (EMethodRef "index"))) (DoExpr (ETuple (EVar "reportError") (EVar "runs") (EApp (EApp (EApp (EVar "gradeProps") (EMethodRef "index")) (EFieldAccess (EVar "context") "contextFile")) (EVar "props")) (EApp (EApp (EApp (EVar "gradeTests") (EMethodRef "index")) (EFieldAccess (EVar "context") "contextFile")) (EApp (EVar "testRowsForPins") (EVar "tests"))) (EVar "skipped")))))))))))
(DTypeSig false "propNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propNamesOf" ((PList)) (EListLit))
(DFunDef false "propNamesOf" ((PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "propNamesOf") (EVar "rest"))))
(DFunDef false "propNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "propNamesOf") (EVar "rest")))
(DTypeSig false "testNamesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testNamesOf" ((PList)) (EListLit))
(DFunDef false "testNamesOf" ((PCons (PCon "DTest" PWild (PVar "name") PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "testNamesOf") (EVar "rest"))))
(DFunDef false "testNamesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "testNamesOf") (EVar "rest")))
(DTypeSig false "reportMulti" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyCon "Bool"))))))))))))))))))
(DFunDef false "reportMulti" ((PVar "engines") (PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls") (PVar "userDecls") (PVar "exempt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "allExamples") (EApp (EVar "targetExamples") (EVar "tsrc"))) (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EVar "allExamples"))) (DoLet false false (PVar "prepared") (EApp (EVar "prepareMultiParts") (ERecordUpdate (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiRequestOf") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc")) (EVar "target")) (EVar "roots")) (EVar "exempt")) ((fa "mrTreesUnread" (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EVar "userDecls"))) (fa "mrInjectDoctests" (EBinOp "&&" (EApp (EVar "hasInterpEngine") (EVar "engines")) (EApp (EVar "isNonEmptyL") (EVar "allExamples")))) (fa "mrExamples" (EVar "examples")) (fa "mrSynthResults" (EApp (EApp (EVar "buildSynthResults") (EVar "userDecls")) (EVar "examples"))))))) (DoExpr (EMatch (EVar "prepared") (arm (PTuple (PCon "Some" (PVar "errText")) PWild PWild) () (ETuple (EApp (EVar "Some") (EVar "errText")) (EListLit) (EListLit) (EListLit) (EVar "False"))) (arm (PTuple (PCon "None") (PVar "prepared") (PVar "synthResults")) () (EBlock (DoLet false false (PVar "pair") (EApp (EApp (EApp (EVar "phaseTrees") (EVar "engines")) (EVar "userDecls")) (EVar "prepared"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiNativeRuns") (EVar "engines")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "includeTestDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (EApp (EVar "armAbortReport") (EVar "engines"))) (DoLet false false (PVar "doctestRuns") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "engines")) (EApp (EVar "DtPair") (EVar "pair"))) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EApp (EVar "workerScopeOf") (EVar "includeTestDecls"))) (EVar "engines")) (EVar "stdlibDir")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (ETuple (EVar "None") (EVar "doctestRuns") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "engines")) (EVar "pair")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportTestDecls") (EVar "includeTestDecls")) (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")) (EVar "exempt")))))))))
(DTypeSig false "reportSingle" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "TestPair")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))) (TyCon "Bool")))))))))))))))))))
(DFunDef false "reportSingle" ((PVar "engines") (PVar "runtimeDecls") (PVar "coreDecls") (PVar "stdlibDir") (PVar "target") (PVar "tsrc") (PVar "roots") (PVar "cases") (PVar "filterOpt") (PVar "includeTestDecls") (PVar "userDecls") (PVar "exempt") (PVar "held") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EVar "filterExamplesByName") (EVar "filterOpt")) (EApp (EVar "targetExamples") (EVar "tsrc")))) (DoLet false false (PTuple (PVar "synthResults") (PVar "examplesProgram")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleExamplesResolved") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "stdlibDir")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "examples"))) (DoLet false false (PVar "laterPhases") (EBinOp "||" (EApp (EVar "hasProps") (EVar "userDecls")) (EBinOp "&&" (EVar "includeTestDecls") (EApp (EVar "hasTests") (EVar "userDecls"))))) (DoLet false false (PVar "trees") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singlePhaseTrees") (EVar "engines")) (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "held")))) (DoLet false false (PTuple (PVar "early") (PVar "native")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "singleNativeRuns") (EVar "engines")) (EVar "trees")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")) (EVar "laterPhases")) (EVar "includeTestDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (EApp (EVar "armAbortReport") (EVar "engines"))) (DoLet false false (PVar "doctestRuns") (EApp (EVar "singleDoctestPhase") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestReport") (EVar "engines")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DtSingle") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls")) (EVar "examplesProgram"))) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))))) (DoExpr (EIf (EVar "laterPhases") (EBlock (DoLet false false (PVar "pair") (EMatch (EVar "early") (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EVar "trees") (ELit LUnit))))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalWorkerFor") (EApp (EVar "workerScopeOf") (EVar "includeTestDecls"))) (EVar "engines")) (EVar "stdlibDir")) (EVar "pair")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (ETuple (EVar "None") (EVar "doctestRuns") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportPinned") (EVar "engines")) (EVar "pair")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportTestDecls") (EVar "includeTestDecls")) (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")) (EVar "exempt")))) (ETuple (EVar "None") (EVar "doctestRuns") (EListLit) (EListLit) (EVar "exempt"))))))
(DTypeSig false "reportTestDecls" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))))))
(DFunDef false "reportTestDecls" ((PCon "False") PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "reportTestDecls" ((PCon "True") (PVar "engines") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "file") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportPinned") (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))
(DTypeSig false "doctestReport" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))))))))))))
(DFunDef false "doctestReport" ((PVar "engines") (PVar "_trees") (PVar "_native") (PVar "_target") (PVar "_tsrc") (PVar "_userDecls") (PList) (PVar "_synthResults")) (EApp (EVar "emptyDoctestRuns") (EVar "engines")))
(DFunDef false "doctestReport" ((PVar "engines") (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestReportGo") (EVar "engines")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults")))
(DTypeSig false "emptyDoctestRuns" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))))
(DFunDef false "emptyDoctestRuns" ((PList)) (EListLit))
(DFunDef false "emptyDoctestRuns" ((PCons (PVar "e") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "e") (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))) (EApp (EVar "emptyDoctestRuns") (EVar "rest"))))
(DTypeSig false "doctestReportGo" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "DoctestTrees") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult")))))))))))))
(DFunDef false "doctestReportGo" ((PList) PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "doctestReportGo" ((PCons (PVar "e") (PVar "rest")) (PVar "trees") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "examples") (PVar "synthResults")) (EBinOp "::" (ETuple (EVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runChosenOn") (EVar "e")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestReportGo") (EVar "rest")) (EVar "trees")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "examples")) (EVar "synthResults"))))
(DTypeSig false "propsReportPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))
(DFunDef false "propsReportPinned" ((PVar "engines") (PVar "pair") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "pair") (arm (PCon "TestPairErr" PWild) () (EListLit)) (arm (PCon "TestPair" (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) () (EApp (EApp (EApp (EVar "nativePropRowsOr") (EVar "engines")) (EVar "native")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "engines")) (EVar "worker")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "propsReportEnginesInProcess" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))))))
(DFunDef false "propsReportEnginesInProcess" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "propsReportEnginesInProcess" ((PVar "leaf") (PVar "engines") (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "planningRequests") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EMethodRef "index")) (EVar "file")) (ELit (LString "eval"))) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "planningRequests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesPlain") (EVar "leaf")) (EVar "engines")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planningRows"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "planningRows"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesPlain") (EVar "leaf")) (EVar "engines")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (arm PWild () (EBlock (DoLet false false (PVar "validation") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EApp (EApp (EApp (EVar "helperElabDiags") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM"))) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "plans"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedPropEngines") (EVar "leaf")) (EVar "engines")) (EVar "validation")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))))))))))))
(DTypeSig false "propsReportEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))))))
(DFunDef false "propsReportEngines" ((PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "propsReportEngines" ((PCons (PVar "engine") (PVar "rest")) (PVar "worker") (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerPropRows") (EVar "worker"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesInProcess") (EApp (EVar "runNativePlannedPropRequests") (EVar "backend"))) (EListLit (EVar "engine"))) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "rest")) (EVar "worker")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))))
(DTypeSig false "propWorkerCli" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "propWorkerCli" ((PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testSeedRef")) (arm (PCon "Some" PWild) () (EApp (EVar "executablePath") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (ELit (LString "medaka"))))))
(DTypeSig false "workerPropRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "workerPropRows" ((PCon "EvalWorkerRows" (PVar "props") PWild)) (EVar "props"))
(DTypeSig false "workerTestRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "workerTestRows" ((PCon "EvalWorkerRows" PWild (PVar "tests"))) (EVar "tests"))
(DTypeSig false "appendWorkerRows" (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "EvalWorkerRows") (TyCon "EvalWorkerRows"))))
(DFunDef false "appendWorkerRows" ((PCon "EvalWorkerRows" (PVar "props") (PVar "tests")) (PCon "EvalWorkerRows" (PVar "moreProps") (PVar "moreTests"))) (EApp (EApp (EVar "EvalWorkerRows") (EBinOp "++" (EVar "props") (EVar "moreProps"))) (EBinOp "++" (EVar "tests") (EVar "moreTests"))))
(DData Private "WorkerScope" () ((variant "PropsAndTests" (ConPos)) (variant "PropsOnly" (ConPos))) ())
(DTypeSig false "workerScopeOf" (TyFun (TyCon "Bool") (TyCon "WorkerScope")))
(DFunDef false "workerScopeOf" ((PCon "True")) (EVar "PropsAndTests"))
(DFunDef false "workerScopeOf" ((PCon "False")) (EVar "PropsOnly"))
(DTypeSig false "evalWorkerFor" (TyFun (TyCon "WorkerScope") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyCon "EvalWorkerRows"))))))))))))))
(DFunDef false "evalWorkerFor" (PWild PWild PWild (PCon "TestPairErr" PWild) PWild PWild PWild PWild PWild PWild PWild) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)))
(DFunDef false "evalWorkerFor" ((PVar "scope") (PVar "engines") (PVar "stdlibDir") (PCon "TestPair" PWild PWild PWild PWild (PVar "modsM") PWild) (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EVar "engines"))) (EApp (EApp (EVar "EvalWorkerRows") (EListLit)) (EListLit)) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "superviseEvalWorker") (EApp (EVar "propWorkerCli") (EVar "stdlibDir"))) (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EVar "target")) (EVar "filterOpt")) (EApp (EApp (EVar "evalWorkerRequests") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EMethodRef "index")) (EVar "file")) (ELit (LString "eval"))) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (EMatch (EVar "scope") (arm (PCon "PropsAndTests") () (EApp (EApp (EApp (EApp (EVar "rootTestsOf") (EVar "filterOpt")) (EVar "tsrc")) (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "PropsOnly") () (EListLit))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DFunDef false "runEvalWorker" ((PVar "target") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "nonce") (EApp (EVar "startEvalPropWorker") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read the prelude: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "prelude")) () (EMatch (EApp (EVar "readSource") (EVar "target")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "evalWorkerDie") (EBinOp "++" (EBinOp "++" (ELit (LString "could not read worker target: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tsrc")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "tsrc")) (arm (PCon "Err" PWild) () (EApp (EVar "evalWorkerDie") (ELit (LString "could not parse worker target")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalWorkerSource") (EVar "target")) (EVar "nonce")) (EVar "filterOpt")) (EVar "requests")) (EVar "prelude")) (EVar "tsrc")) (EApp (EVar "targetDesugared") (EVar "tsrc"))))))))))))
(DTypeSig false "evalWorkerDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "evalWorkerDie" ((PVar "message")) (ELet false PWild (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test --eval-worker: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EApp (EVar "stageExit") (ELit (LInt 1)))))
(DTypeSig false "runEvalWorkerSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runEvalWorkerSource" ((PVar "target") (PVar "nonce") (PVar "filterOpt") (PVar "requests") (PVar "prelude") (PVar "tsrc") (PVar "userDecls")) (EBlock (DoLet false false (PVar "runtimeSrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "coreSrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (DoExpr (EApp (EApp (EVar "holdTestPrelude") (EVar "False")) (EVar "prelude"))) (DoLet false false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (DoLet false false (PVar "coreDecls") (EApp (EVar "desugaredPrelude") (EVar "coreSrc"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "exempt") (EApp (EApp (EApp (EVar "typecheckExempt") (EVar "target")) (EVar "userDecls")) (EVar "tsrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EIf (EApp (EVar "hasUseDecls") (EVar "userDecls")) (EBlock (DoLet false false (PVar "prepared") (EApp (EVar "prepareMulti") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "multiRequestOf") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "target")) (EVar "roots")) (EVar "exempt")))) (DoExpr (EMatch (EVar "prepared") (arm (PTuple (PCon "Some" (PVar "refusal")) PWild PWild) () (EApp (EVar "evalWorkerDie") (EVar "refusal"))) (arm (PTuple (PCon "None") (PVar "work") PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EApp (EVar "work") (ELit LUnit))) (EVar "None")) (EVar "runtimeDecls")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce")))))))) (EBlock (DoLet false false (PTuple (PVar "pair") (PVar "diags")) (EApp (EApp (EApp (EApp (EApp (EVar "prepareSingleDiags") (EVar "runtimeDecls")) (EVar "coreDecls")) (EVar "target")) (EVar "roots")) (EVar "userDecls"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalRequestRows") (EVar "nonce")) (EVar "pair")) (EApp (EVar "Some") (EVar "diags"))) (EVar "runtimeDecls")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "requests"))) (DoExpr (EApp (EVar "emitEvalPropEnd") (EVar "nonce"))))))))
(DTypeSig false "emitWorkerRuntimeRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitWorkerRuntimeRows" ((PVar "nonce") (PVar "requests") (PVar "detail")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EApp (EVar "workerRuntimeRows") (EVar "requests")) (EVar "detail"))))
(DTypeSig false "emitPlanErrorRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitPlanErrorRows" ((PVar "nonce") (PVar "err") (PVar "requests")) (EApp (EApp (EVar "emitEvalPropRows") (EVar "nonce")) (EApp (EVar "preparedResults") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preparedPlanError") (ELit (LString "eval"))) (EVar "err"))) (EVar "requests")))))
(DTypeSig false "runEvalRequestRows" (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "runEvalRequestRows" ((PVar "nonce") (PVar "pair") (PVar "held") (PVar "runtimeDecls") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "requests")) (EBlock (DoLet false false (PVar "props") (EApp (EVar "workerPropRequests") (EVar "requests"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "props")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPropRows") (EVar "nonce")) (EVar "pair")) (EVar "held")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "props")) (ELit LUnit))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isTestRequest")) (EVar "requests")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalTestRows") (EVar "nonce")) (EVar "pair")) (EVar "runtimeDecls")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "filterOpt")) (EVar "requests")) (ELit LUnit)))))
(DTypeSig false "runEvalPropRows" (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "TestPairErr" (PVar "message")) PWild PWild PWild PWild (PVar "requests")) (EApp (EApp (EApp (EVar "emitWorkerRuntimeRows") (EVar "nonce")) (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property worker could not prepare properties: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DFunDef false "runEvalPropRows" ((PVar "nonce") (PCon "TestPair" (PVar "runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) (PVar "held") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "requests")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "requests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "rows"))) () (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EApp (EVar "preparedPlans") (EVar "rows"))) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EListLit)) (EVar "rows")) (EVar "tsrc")) (EVar "coreM")) (EVar "modsM")) (EVar "factsM"))) (arm PWild () (EBlock (DoLet false false (PVar "baseline") (EMatch (EVar "held") (arm (PCon "Some" (PVar "diags")) () (EVar "diags")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "helperElabDiags") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedEvalRequests") (EVar "nonce")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EVar "baseline")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EApp (EVar "preparedPlans") (EVar "rows")))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "requests")))))))))))
(DTypeSig false "runValidatedEvalRequests" (TyFun (TyCon "String") (TyFun (TyCon "HelperValidation") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "runValidatedEvalRequests" ((PVar "nonce") (PCon "HelperValidation" (PVar "pair") (PVar "helpers") (PVar "rejected") (PVar "protocol")) (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "requests")) (EMatch (EVar "protocol") (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedEvalRequests") (EVar "nonce")) (EVar "pair")) (EListLit)) (ELam ((PVar "env") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "rejectPreparedProtocolCustom") (EVar "env")) (ELit (LString "eval"))) (EVar "message")) (EVar "rows")))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "requests"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedEvalRequests") (EVar "nonce")) (EVar "pair")) (EVar "helpers")) (ELam ((PVar "env") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "rejectPreparedHelpers") (EVar "env")) (ELit (LString "eval"))) (EVar "rejected")) (EVar "rows")))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "requests")))))
(DTypeSig false "runPlannedEvalRequests" (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "runPlannedEvalRequests" ((PVar "nonce") (PCon "TestPairErr" (PVar "message")) PWild PWild PWild PWild PWild (PVar "requests")) (EApp (EApp (EApp (EVar "emitWorkerRuntimeRows") (EVar "nonce")) (EVar "requests")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter property helpers could not prepare: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DFunDef false "runPlannedEvalRequests" ((PVar "nonce") (PCon "TestPair" (PVar "_runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) (PVar "helpers") (PVar "reject") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "requests")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "requests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EApp (EVar "emitPlanErrorRows") (EVar "nonce")) (EVar "err")) (EVar "requests"))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "rows"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEvalPreparedRows") (EVar "nonce")) (EVar "planEnv")) (EVar "helpers")) (EApp (EApp (EVar "reject") (EVar "planEnv")) (EVar "rows"))) (EVar "tsrc")) (EVar "coreM")) (EVar "modsM")) (EVar "factsM")))))))
(DTypeSig false "runEvalPreparedRows" (TyFun (TyCon "String") (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "runEvalPreparedRows" ((PVar "nonce") (PVar "env") (PVar "helpers") (PVar "rows") (PVar "tsrc") (PVar "coreM") (PVar "modsM") (PVar "factsM")) (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EApp (EVar "emitEvalPropPrepared") (EVar "nonce"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "streamPreparedPropRequests") (EVar "env")) (EVar "helpers")) (EVar "rows")) (EApp (EVar "propLineTests") (EVar "tsrc"))) (EVar "evalEnv")) (EBinOp "++" (EVar "coreM") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modsM")))) (EApp (EVar "emitEvalPropRow") (EVar "nonce"))))))))
(DTypeSig false "withRootEvalEnv" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a")))))))
(DFunDef false "withRootEvalEnv" ((PVar "facts") (PVar "coreM") (PVar "modsM") (PVar "consume")) (EApp (EVar "consume") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEvalEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreM")) (EVar "modsM"))))
(DTypeSig false "runEvalTestRows" (TyFun (TyCon "String") (TyFun (TyCon "TestPair") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "TestPairErr" (PVar "message")) PWild PWild PWild PWild PWild (PVar "requests")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker could not prepare tests: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "requests")))))
(DFunDef false "runEvalTestRows" ((PVar "nonce") (PCon "TestPair" PWild PWild (PVar "coreM") PWild (PVar "modsM") (PVar "factsM")) (PVar "runtimeDecls") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "requests")) (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EBlock (DoExpr (EIf (EApp (EVar "markerOut") (EVar "requests")) (ELit LUnit) (EApp (EVar "emitEvalPropPrepared") (EVar "nonce")))) (DoExpr (EApp (EVar "seedTestDraws") (ELit LUnit))) (DoLet false false (PVar "tests") (EApp (EApp (EApp (EApp (EVar "rootTestsOf") (EVar "filterOpt")) (EVar "tsrc")) (EVar "modsM")) (EVar "userDecls"))) (DoLet false false (PVar "refused") (EApp (EApp (EApp (EVar "uncapableExternsEnv") (EBinOp "++" (EBinOp "++" (EVar "runtimeDecls") (EVar "coreM")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modsM")))) (EVar "evalEnv")) (EVar "tests"))) (DoExpr (EMatch (EVar "refused") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "runRequestedTests") (EVar "nonce")) (EVar "evalEnv")) (EVar "tests")) (EVar "requests"))) (arm (PVar "names") () (EApp (EApp (EApp (EVar "emitTestRequestErrors") (EVar "nonce")) (EApp (EApp (EVar "uncapableExternsMsg") (EVar "target")) (EVar "names"))) (EVar "requests")))))))))
(DTypeSig false "markerOut" (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyCon "Bool")))
(DFunDef false "markerOut" ((PVar "requests")) (EApp (EVar "isNonEmptyL") (EApp (EVar "workerPropRequests") (EVar "requests"))))
(DTypeSig false "seedTestDraws" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedTestDraws" (PWild) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "Int.parse")) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED")))) (arm (PCon "Some" (PVar "seed")) () (EApp (EVar "seedRunRng") (EVar "seed"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "runRequestedTests" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyRow ("IO") None))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runRequestedTests" ((PVar "nonce") (PVar "env") (PVar "tests") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalPropRequest" PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" (PVar "index") (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "drop") (EMethodRef "index")) (EVar "tests")) (arm (PCons (PTuple (PVar "selectedName") (PVar "selectedLine") (PVar "body")) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "selectedName") (EVar "name")) (EBinOp "==" (EVar "selectedLine") (EVar "line"))))) (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EApp (EVar "runOneTestEnv") (EVar "env")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EApp (EApp (EVar "withPrinted") (EApp (EVar "readOutput") (ELit LUnit))) (ELit (LString ""))) (EVar "result")))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interpreter test worker selected different tests than its parent: no test ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "name")))) (ELit (LString " at index "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EMethodRef "index")))) (ELit (LString ", line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString "")))))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "emitTestRequestErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "EvalWorkerRequest")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitTestRequestErrors" ((PVar "nonce") (PVar "message") (PVar "requests0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit LUnit)) (clause ((PVar "tag") (PCons (PCon "EvalPropRequest" PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "tag") (PCons (PCon "EvalTestRequest" PWild (PVar "name") (PVar "line")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitEvalTestRow") (EVar "nonce")) (EVar "tag")) (EVar "name")) (EVar "line")) (EApp (EVar "Errored") (EVar "message")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "tag") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "requests0"))))
(DTypeSig false "propsReportEnginesPlain" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))))))
(DFunDef false "propsReportEnginesPlain" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "propsReportEnginesPlain" ((PVar "leaf") (PCons (PCon "EngInterp") (PVar "rest")) (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runAllPlannedPropRequestsResults") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EMethodRef "index")) (EVar "file")) (ELit (LString "eval"))) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (EApp (EVar "propLineTests") (EVar "tsrc"))) (EVar "evalEnv")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesPlain") (EVar "leaf")) (EVar "rest")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))
(DFunDef false "propsReportEnginesPlain" ((PVar "leaf") (PCons (PVar "engine") (PVar "rest")) (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "leaf") (EVar "target")) (EVar "tsrc")) (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EMethodRef "index")) (EVar "file")) (EApp (EVar "engineName") (EVar "engine"))) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEnginesPlain") (EVar "leaf")) (EVar "rest")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))
(DTypeSig false "preparedPlans" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "GenPlan"))))
(DFunDef false "preparedPlans" ((PVar "rows")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rows")) (EListLit)))
(DTypeSig false "preparedPlansGo" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "preparedPlansGo" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "preparedPlansGo" ((PCons (PCon "PreparedRun" PWild PWild (PVar "plans")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EApp (EApp (EVar "prependPlans") (EVar "plans")) (EVar "acc"))))
(DFunDef false "preparedPlansGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "prependPlans" (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "prependPlans" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependPlans" ((PCons (PVar "plan") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "prependPlans") (EVar "rest")) (EBinOp "::" (EVar "plan") (EVar "acc"))))
(DTypeSig false "validateHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "HelperValidation"))))))))
(DFunDef false "validateHelperPlans" ((PVar "planEnv") (PVar "baseline") (PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM") (PVar "plans")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "validateHelperPlansGo") (EVar "planEnv")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "plans")) (EApp (EVar "helperDiagIndex") (EVar "baseline"))) (EVar "omEmpty")))
(DTypeSig false "validateHelperPlansGo" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "HelperValidation")))))))))
(DFunDef false "validateHelperPlansGo" ((PVar "planEnv") (PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM") (PVar "plans") (PVar "baseline") (PVar "rejected")) (EBlock (DoLet false false (PCon "PropHelpers" (PVar "helpers") (PVar "decls")) (EApp (EApp (EVar "propHelpersForPlans") (EVar "planEnv")) (EVar "plans"))) (DoExpr (EMatch (EVar "helpers") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "HelperValidation") (EApp (EApp (EApp (EApp (EVar "helperPair") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EListLit))) (EListLit)) (EVar "rejected")) (EVar "None"))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "candidate") (PVar "diags")) (EApp (EApp (EApp (EApp (EVar "helperElaboration") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "decls"))) (DoLet false false (PVar "delta") (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "diags"))) (DoLet false false (PVar "helperFiles") (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "helpers")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "bad") (PVar "unexpected")) (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "helperFiles")) (EVar "delta")) (EVar "omEmpty")) (EVar "False"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "omKeys") (EVar "bad"))) (EIf (EVar "unexpected") (EApp (EApp (EApp (EApp (EVar "HelperValidation") (EApp (EApp (EApp (EApp (EVar "helperPair") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EListLit))) (EListLit)) (EVar "rejected")) (EApp (EVar "Some") (ELit (LString "property helper elaboration produced an unattributed diagnostic")))) (EApp (EApp (EApp (EApp (EVar "HelperValidation") (EVar "candidate")) (EVar "helpers")) (EVar "rejected")) (EVar "None"))) (EBlock (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeHelperFailures") (EVar "rejected")) (EVar "bad"))) (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "filterHelperPlans") (EVar "planEnv")) (EVar "merged")) (EVar "plans"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "validateHelperPlansGo") (EVar "planEnv")) (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "kept")) (EVar "baseline")) (EVar "merged"))))))))))))
(DTypeSig false "helperPair" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TestPair"))))))
(DFunDef false "helperPair" ((PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM") (PVar "decls")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "helperElaboration") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "rawM")) (EVar "decls"))))
(DTypeSig false "helperElaboration" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "TestPair") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))))
(DFunDef false "helperElaboration" ((PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM") (PVar "decls")) (EBlock (DoLet false false (PVar "injected") (EApp (EApp (EVar "injectIntoLast") (EVar "decls")) (EVar "rawM"))) (DoLet false false (PTuple (PTuple (PVar "coreM") (PVar "modsM")) (PVar "factsM") (PVar "diags")) (EApp (EVar "elaborateModulesMangled") (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EVar "runtimeM")) (EVar "rawCoreM"))) (EVar "injected")))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TestPair") (EVar "runtimeM")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "injected")) (EVar "modsM")) (EVar "factsM")) (EVar "diags")))))
(DTypeSig false "helperElabDiags" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "helperElabDiags" ((PVar "runtimeM") (PVar "rawCoreM") (PVar "rawM")) (EBlock (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EVar "testDriveInputs") (EListLit)) (EVar "rawCoreM"))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EVar "runtimeM")) (EVar "rawCoreM"))) (EVar "rawM")))) (DoExpr (EMatch (EVar "elab") (arm (PRec "ElabResult" ((rf "erPerModule" (PVar "perModule")) (rf "erResidual" (PVar "residual"))) true) () (EBinOp "++" (EVar "residual") (EApp (EApp (EVar "perModuleErrors") (EVar "perModule")) (EListLit))))))))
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
(DTypeSig false "runValidatedPropEngines" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "HelperValidation") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))
(DFunDef false "runValidatedPropEngines" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "runValidatedPropEngines" ((PVar "leaf") (PVar "engines") (PCon "HelperValidation" (PVar "pair") (PVar "helpers") (PVar "rejected") (PVar "protocol")) (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EMatch (EVar "protocol") (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProtocolHelperEngines") (EVar "leaf")) (EVar "engines")) (EVar "pair")) (EVar "message")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (arm (PCon "None") () (EMatch (EVar "pair") (arm (PCon "TestPairErr" (PVar "message")) () (EApp (EApp (EApp (EApp (EApp (EVar "protocolPropResults") (EVar "engines")) (EVar "message")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (arm (PCon "TestPair" (PVar "_runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedPropEnginesGo") (EVar "leaf")) (EVar "engines")) (EVar "helpers")) (EVar "rejected")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))))))
(DTypeSig false "runProtocolHelperEngines" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPair") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))
(DFunDef false "runProtocolHelperEngines" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "runProtocolHelperEngines" (PWild (PVar "engines") (PCon "TestPairErr" (PVar "err")) PWild PWild PWild (PVar "userDecls") (PVar "cases") (PVar "filterOpt") PWild PWild) (EApp (EApp (EApp (EApp (EApp (EVar "protocolPropResults") (EVar "engines")) (EVar "err")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")))
(DFunDef false "runProtocolHelperEngines" ((PVar "leaf") (PVar "engines") (PCon "TestPair" (PVar "_runtimeM") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM")) (PVar "message") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProtocolHelperEnginesGo") (EVar "leaf")) (EVar "engines")) (EVar "message")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))
(DTypeSig false "runProtocolHelperEnginesGo" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))))))))))))
(DFunDef false "runProtocolHelperEnginesGo" (PWild (PList) PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "runProtocolHelperEnginesGo" ((PVar "leaf") (PCons (PVar "engine") (PVar "rest")) (PVar "message") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoLet false false (PVar "requests") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EMethodRef "index")) (EVar "file")) (EVar "engineText")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProtocolHelperEnginesGo") (EVar "leaf")) (EVar "rest")) (EVar "message")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "requests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (EBinOp "++" (EApp (EVar "preparedResults") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preparedPlanError") (EVar "engineText")) (EVar "err"))) (EVar "requests"))) (EVar "next"))) (arm (PCon "Ok" (PTuple (PVar "env") (PVar "prepared"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "rejectPreparedProtocolCustom") (EVar "env")) (EVar "engineText")) (EVar "message")) (EVar "prepared"))) (DoLet false false (PVar "here") (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedPropRequestsResults") (EVar "env")) (EListLit)) (EVar "rows")) (EApp (EVar "propLineTests") (EVar "tsrc"))) (EVar "evalEnv")) (EBinOp "++" (EVar "coreM") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modsM"))))))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedNativeRows") (EVar "engineText")) (EVar "leaf")) (EVar "rows")) (EVar "target")) (EVar "tsrc")) (EVar "modules"))))) (DoExpr (EBinOp "++" (EVar "here") (EVar "next")))))))))
(DTypeSig false "runValidatedPropEnginesGo" (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))))))))
(DFunDef false "runValidatedPropEnginesGo" (PWild (PList) (PVar "_helpers") (PVar "_rejected") (PVar "_rawCoreM") (PVar "_coreM") (PVar "_rawM") (PVar "_modsM") (PVar "_factsM") (PVar "_target") (PVar "_tsrc") (PVar "_userDecls") (PVar "_cases") (PVar "_filterOpt") (PVar "_file") (PVar "_index")) (EListLit))
(DFunDef false "runValidatedPropEnginesGo" ((PVar "leaf") (PCons (PVar "engine") (PVar "rest")) (PVar "helpers") (PVar "rejected") (PVar "rawCoreM") (PVar "coreM") (PVar "rawM") (PVar "modsM") (PVar "factsM") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "cases") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoLet false false (PVar "requests") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EMethodRef "index")) (EVar "file")) (EVar "engineText")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt"))) (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EVar "rawM")) (EVar "target"))) (DoLet false false (PVar "modules") (EApp (EApp (EApp (EApp (EVar "planModules") (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "planPropRequestsTimed") (EVar "root")) (EVar "modules")) (EVar "requests")) (EApp (EApp (EVar "elaboratedRootProps") (EVar "modsM")) (EVar "userDecls"))) (arm (PCon "Err" (PVar "err")) () (EBinOp "++" (EApp (EVar "preparedResults") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preparedPlanError") (EVar "engineText")) (EVar "err"))) (EVar "requests"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedPropEnginesGo") (EVar "leaf")) (EVar "rest")) (EVar "helpers")) (EVar "rejected")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))) (arm (PCon "Ok" (PTuple (PVar "env") (PVar "prepared"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "rejectPreparedHelpers") (EVar "env")) (EVar "engineText")) (EVar "rejected")) (EVar "prepared"))) (DoLet false false (PVar "here") (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "withRootEvalEnv") (EVar "factsM")) (EVar "coreM")) (EVar "modsM")) (ELam ((PVar "evalEnv")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedPropRequestsResults") (EVar "env")) (EVar "helpers")) (EVar "rows")) (EApp (EVar "propLineTests") (EVar "tsrc"))) (EVar "evalEnv")) (EBinOp "++" (EVar "coreM") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modsM"))))))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedNativeRows") (EVar "engineText")) (EVar "leaf")) (EVar "rows")) (EVar "target")) (EVar "tsrc")) (EVar "modules"))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runValidatedPropEnginesGo") (EVar "leaf")) (EVar "rest")) (EVar "helpers")) (EVar "rejected")) (EVar "rawCoreM")) (EVar "coreM")) (EVar "rawM")) (EVar "modsM")) (EVar "factsM")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "cases")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))))))))
(DTypeSig false "runPreparedNativeRows" (TyFun (TyCon "String") (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runPreparedNativeRows" ((PVar "engine") (PVar "leaf") (PVar "rows") (PVar "target") (PVar "tsrc") (PVar "modules")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rows")) (EApp (EApp (EApp (EApp (EVar "leaf") (EVar "target")) (EVar "tsrc")) (EVar "modules")) (EApp (EVar "preparedRequests") (EVar "rows")))))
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
(DTypeSig false "protocolPropResults" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PropResult"))))))))
(DFunDef false "protocolPropResults" ((PVar "xs0") (PVar "message") (PVar "userDecls") (PVar "cases") (PVar "filterOpt")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "engine") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "protocolPropsForEngine") (EApp (EVar "engineName") (EVar "engine"))) (EVar "message")) (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "userDecls")))) (EVar "cases")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "protocolPropsForEngine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PropResult")))))))
(DFunDef false "protocolPropsForEngine" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "protocolPropsForEngine" ((PVar "engine") (PVar "message") (PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest")) (PVar "cases")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EVar "message")) (EApp (EVar "propSeedValue") (ELit LUnit))) (EVar "cases")) (EApp (EApp (EApp (EApp (EVar "protocolPropsForEngine") (EVar "engine")) (EVar "message")) (EVar "rest")) (EVar "cases"))))
(DFunDef false "protocolPropsForEngine" ((PVar "engine") (PVar "message") (PCons PWild (PVar "rest")) (PVar "cases")) (EApp (EApp (EApp (EApp (EVar "protocolPropsForEngine") (EVar "engine")) (EVar "message")) (EVar "rest")) (EVar "cases")))
(DTypeSig false "planModules" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "PlanModule")))))))
(DFunDef false "planModules" ((PVar "rawCore") (PVar "coreM") (PVar "rawModules") (PVar "runtimeModules")) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (ELit (LString "core"))) (EVar "rawCore")) (EVar "coreM")) (EApp (EApp (EVar "planModulesGo") (EVar "rawModules")) (EVar "runtimeModules"))))
(DTypeSig false "planModulesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "PlanModule")))))
(DFunDef false "planModulesGo" ((PList) (PList)) (EListLit))
(DFunDef false "planModulesGo" ((PCons (PTuple (PVar "_rawId") (PVar "rawDecls")) (PVar "rawRest")) (PCons (PTuple (PVar "runtimeId") (PVar "runtimeDecls")) (PVar "runtimeRest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (EVar "runtimeId")) (EVar "rawDecls")) (EVar "runtimeDecls")) (EApp (EApp (EVar "planModulesGo") (EVar "rawRest")) (EVar "runtimeRest"))))
(DFunDef false "planModulesGo" (PWild PWild) (EListLit))
(DTypeSig false "rootPlanModuleId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rootPlanModuleId" ((PList) (PVar "fallback")) (EVar "fallback"))
(DFunDef false "rootPlanModuleId" ((PList (PTuple (PVar "moduleId") PWild)) PWild) (EVar "moduleId"))
(DFunDef false "rootPlanModuleId" ((PCons PWild (PVar "rest")) (PVar "fallback")) (EApp (EApp (EVar "rootPlanModuleId") (EVar "rest")) (EVar "fallback")))
(DTypeSig false "propRequestsFor" (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "PropRequest")))))))))
(DFunDef false "propRequestsFor" ((PVar "index") (PVar "file") (PVar "engine") (PVar "userDecls") (PVar "cases") (PVar "filterOpt")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EMethodRef "index")) (EVar "file")) (EVar "engine")) (EApp (EVar "propSeedValue") (ELit LUnit))) (EVar "cases")) (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "userDecls")))))
(DTypeSig false "propRequestsForGo" (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "PropRequest")))))))))
(DFunDef false "propRequestsForGo" (PWild PWild PWild PWild PWild (PList)) (EListLit))
(DFunDef false "propRequestsForGo" ((PVar "index") (PVar "file") (PVar "engine") (PVar "seed") (PVar "cases") (PCons (PCon "DProp" PWild (PVar "name") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "request") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "pinFromIndex") (EMethodRef "index")) (EVar "file")) (EVar "PropPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EApp (EApp (EVar "pinSeedOr") (EVar "seed")) (EVar "pin"))) (EApp (EApp (EVar "pinCasesOr") (EVar "cases")) (EVar "pin")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "PropRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))))) (DoExpr (EBinOp "::" (EVar "request") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EMethodRef "index")) (EVar "file")) (EVar "engine")) (EVar "seed")) (EVar "cases")) (EVar "rest"))))))
(DFunDef false "propRequestsForGo" ((PVar "index") (PVar "file") (PVar "engine") (PVar "seed") (PVar "cases") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propRequestsForGo") (EMethodRef "index")) (EVar "file")) (EVar "engine")) (EVar "seed")) (EVar "cases")) (EVar "rest")))
(DTypeSig false "pinSeedOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinSeedOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinSeed")))
(DTypeSig false "pinCasesOr" (TyFun (TyCon "Int") (TyFun (TyCon "TestPin") (TyCon "Int"))))
(DFunDef false "pinCasesOr" ((PVar "fallback") (PVar "pin")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EFieldAccess (EVar "pin") "pinCases")))
(DTypeSig false "testDeclsReportPinned" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))))))))))
(DFunDef false "testDeclsReportPinned" ((PVar "engines") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "filterOpt") (PVar "file") (PVar "index")) (EIf (EApp (EVar "not") (EApp (EVar "hasTests") (EVar "userDecls"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportEngines") (EVar "engines")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "testDeclsReportEngines" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))))
(DFunDef false "testDeclsReportEngines" ((PList) PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "testDeclsReportEngines" ((PCons (PVar "e") (PVar "rest")) (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "tagWithEngine") (EVar "e")) (EVar "t")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportOn") (EVar "e")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testDeclsReportEngines") (EVar "rest")) (EVar "native")) (EVar "worker")) (EVar "target")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index"))))
(DTypeSig false "tagWithEngine" (TyFun (TyCon "Engine") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")) (TyTuple (TyCon "Engine") (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))
(DFunDef false "tagWithEngine" ((PVar "e") (PTuple (PVar "name") (PVar "line") (PVar "result"))) (ETuple (EVar "e") (EVar "name") (EVar "line") (EVar "result")))
(DTypeSig false "testDeclsReportOn" (TyFun (TyCon "Engine") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "EvalWorkerRows") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))))
(DFunDef false "testDeclsReportOn" ((PVar "engine") (PVar "native") (PVar "worker") (PVar "target") (PVar "tsrc") (PVar "filterOpt") (PVar "file") (PVar "index")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerTestRows") (EVar "worker"))) (arm (PCon "Some" (PVar "backend")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledTestsReport") (EVar "engine")) (EVar "backend")) (EVar "native")) (EVar "target")) (EVar "tsrc")) (EVar "filterOpt")) (EVar "file")) (EMethodRef "index")))))
(DTypeSig false "compiledTestsReport" (TyFun (TyCon "Engine") (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult")))))))))))))
(DFunDef false "compiledTestsReport" ((PVar "engine") (PVar "backend") (PVar "native") (PVar "target") (PVar "tsrc") (PVar "filterOpt") (PVar "file") (PVar "index")) (EBlock (DoLet false false (PVar "tests") (EApp (EApp (EVar "filterTestsByName") (EVar "filterOpt")) (EApp (EVar "nativeRawTests") (EVar "tsrc")))) (DoLet false false (PVar "engineText") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild PWild (PVar "ordinary") (PVar "pinned"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EMethodRef "index")) (EVar "file")) (EVar "tests")) (EVar "ordinary")) (EVar "pinned"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "ordinary") (PVar "pinned")) (EApp (EApp (EApp (EApp (EVar "nativeTestArms") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EVar "tests"))) (DoLet false false (PVar "ordinaryResults") (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "ordinary"))) (DoLet false false (PVar "pinnedResults") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EListLit (EVar "t"))))) (EVar "pinned"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engineText")) (EMethodRef "index")) (EVar "file")) (EVar "tests")) (EVar "ordinaryResults")) (EVar "pinnedResults")))))))))
(DTypeSig false "notExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")) (TyCon "Bool"))))))
(DFunDef false "notExpectedNativeError" ((PVar "engine") (PVar "index") (PVar "file") (PTuple (PVar "name") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EVar "name"))))
(DTypeSig false "isExpectedNativeError" (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "isExpectedNativeError" ((PVar "engine") (PVar "index") (PVar "file") (PVar "name")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "pinFromIndex") (EMethodRef "index")) (EVar "file")) (EVar "TestPin")) (EVar "name")) (EVar "engine")) (arm (PCon "Some" (PVar "pin")) () (EMatch (EFieldAccess (EVar "pin") "pinExpected") (arm (PCon "Some" (PCon "ExpectError" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "nativeTestArms" (TyFun (TyCon "Engine") (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr")))))))))
(DFunDef false "nativeTestArms" ((PVar "engine") (PVar "index") (PVar "file") (PVar "tests")) (ETuple (EApp (EApp (EVar "filterList") (EApp (EApp (EApp (EVar "notExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EMethodRef "index")) (EVar "file"))) (EVar "tests")) (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "isExpectedNativeError") (EApp (EVar "engineName") (EVar "engine"))) (EMethodRef "index")) (EVar "file")) (EApp (EVar "fst3") (EVar "t"))))) (EVar "tests"))))
(DTypeSig false "nativeTestsWithPinnedErrors" (TyFun (TyCon "String") (TyFun (TyCon "PinIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "ExResult")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "ExResult"))))))))))
(DFunDef false "nativeTestsWithPinnedErrors" (PWild PWild PWild (PList) PWild PWild) (EListLit))
(DFunDef false "nativeTestsWithPinnedErrors" ((PVar "engine") (PVar "index") (PVar "file") (PCons (PTuple (PVar "name") (PVar "line") PWild) (PVar "rest")) (PVar "ordinary") (PVar "pinned")) (EIf (EApp (EApp (EApp (EApp (EVar "isExpectedNativeError") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EVar "name")) (EMatch (EVar "pinned") (arm (PCons (PList (PVar "result")) (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PCons PWild (PVar "pinnedRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EVar "rest")) (EVar "ordinary")) (EVar "pinnedRest")))) (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EVar "rest")) (EVar "ordinary")) (EListLit))))) (EMatch (EVar "ordinary") (arm (PList) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EApp (EVar "noSelectedResult") (EVar "engine"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EVar "rest")) (EListLit)) (EVar "pinned")))) (arm (PCons (PVar "result") (PVar "ordinaryRest")) () (EBinOp "::" (ETuple (EVar "name") (EVar "line") (EVar "result")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "nativeTestsWithPinnedErrors") (EVar "engine")) (EMethodRef "index")) (EVar "file")) (EVar "rest")) (EVar "ordinaryRest")) (EVar "pinned")))))))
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
(DTypeSig true "runTestOne" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runTestOne" ((PVar "engines") (PVar "report") (PVar "cases") (PVar "filterOpt") (PVar "target")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit)))) (DoLet false false (PVar "rtPath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/runtime.mdk")))) (DoLet false false (PVar "corePath") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib/core.mdk")))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTest") (EVar "engines")) (EVar "report")) (EVar "rtPath")) (EVar "corePath")) (EVar "target")) (EVar "roots")) (EVar "cases")) (EVar "filterOpt"))) (DoExpr (EIf (EApp (EVar "not") (EVar "ok")) (EApp (EVar "stageExit") (ELit (LInt 1))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "walkAckEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EVar "putStrLn") (EApp (EVar "walkAckLine") (EVar "target"))) (ELit LUnit))))))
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
(DTypeSig false "cliTypeErrorField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypeErrorField" ((PCon "None")) (EListLit))
(DFunDef false "cliTypeErrorField" ((PCon "Some" (PVar "errText"))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EVar "errText")))))
(DTypeSig false "cliTypecheckSkippedField" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "cliTypecheckSkippedField" ((PCon "False")) (EListLit))
(DFunDef false "cliTypecheckSkippedField" ((PCon "True")) (EListLit (ETuple (ELit (LString "typecheckSkipped")) (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "cliDoctestRunEngineNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "Engine"))))
(DFunDef false "cliDoctestRunEngineNames" ((PList)) (EListLit))
(DFunDef false "cliDoctestRunEngineNames" ((PCons (PTuple (PVar "e") PWild) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "cliDoctestRunEngineNames") (EVar "rest"))))
(DTypeSig false "cliPrimaryEngineName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "cliPrimaryEngineName" ((PList)) (ELit (LString "unknown")))
(DFunDef false "cliPrimaryEngineName" ((PCons (PVar "e") PWild)) (EApp (EVar "engineName") (EVar "e")))
(DTypeSig true "cliGradedTestReportOk" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyCon "Bool"))))))
(DFunDef false "cliGradedTestReportOk" ((PVar "reportError") (PVar "runs") (PVar "props") (PVar "tests")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EVar "reportError")) (EApp (EVar "cliAllDoctestRunsOk") (EVar "runs"))) (EApp (EVar "allGradedPropsPass") (EVar "props"))) (EApp (EVar "allGradedTestsPass") (EVar "tests"))))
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
(DTypeSig true "cliGradedTestReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyFun (TyApp (TyCon "List") (TyCon "GradedTest")) (TyFun (TyCon "Bool") (TyCon "Json")))))))))
(DFunDef false "cliGradedTestReportJson" ((PVar "path") (PVar "reportError") (PVar "engines") (PVar "runs") (PVar "props") (PVar "tests") (PVar "typecheckSkipped")) (EBlock (DoLet false false (PVar "runEngines") (EIf (EApp (EVar "isNone") (EVar "reportError")) (EApp (EVar "cliDoctestRunEngineNames") (EVar "runs")) (EVar "engines"))) (DoLet false false (PVar "known") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests")))) (DoLet false false (PVar "merged") (EApp (EVar "cliMergedDoctestRun") (EVar "runs"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "runEngines"))))) (EApp (EVar "cliTypeErrorField") (EVar "reportError"))) (EApp (EVar "cliTypecheckSkippedField") (EVar "typecheckSkipped"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "cliDoctestsJson") (EVar "runs"))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "cliGradedPropJson")) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "cliGradedTestJson")) (EVar "tests")))) (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "merged")) (EApp (EVar "cliCountPassedGradedProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EVar "merged")) (EApp (EVar "runErrors") (EVar "merged"))) (EApp (EVar "cliCountFailedGradedProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EVar "known"))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EApp (EApp (EApp (EVar "cliGradedTestReportOk") (EVar "reportError")) (EVar "runs")) (EVar "props")) (EVar "tests")))))))))))))
(DTypeSig true "cliSeedOnFailure" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json"))))))
(DFunDef false "cliSeedOnFailure" ((PVar "reportError") (PVar "ok") (PVar "report")) (EMatch (ETuple (EVar "reportError") (EVar "ok") (EVar "report") (EUnOp "!" (EVar "testSeedRef"))) (arm (PTuple (PCon "None") (PCon "False") (PCon "JObject" (PVar "pairs")) (PCon "Some" (PVar "n"))) () (EApp (EVar "jObject") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "pairs")) (EListLit (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EVar "n"))))))) (arm PWild () (EVar "report"))))
(DTypeSig true "checkTestMdkRoster" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "checkTestMdkRoster" ((PVar "root") (PVar "targets") (PVar "files")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EListLit (ELit (LString "ls-files")) (ELit (LString "--full-name")) (ELit (LString "--"))) (EVar "targets"))) (arm (PCon "Err" PWild) () (EVar "True")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "tracked") (EApp (EApp (EVar "filterList") (EApp (EVar "endsWith") (EVar "testFileSuffix"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "out"))))) (DoLet false false (PVar "relFiles") (EApp (EApp (EMethodRef "map") (EApp (EVar "stripRootPrefix") (EVar "root"))) (EVar "files"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "filterList") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "t")) (EVar "relFiles"))))) (EVar "tracked"))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EVar "True")) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: git-tracked but not discovered: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "missing")))) (ELit (LString ""))))) (DoExpr (EVar "False")))))))) (arm (PCon "Ok" (PTuple PWild PWild PWild)) () (EVar "True"))))
(DTypeSig false "stripRootPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "stripRootPrefix" ((PVar "root") (PVar "p")) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "p")) (EVar "p")))))
(DTypeSig false "testChildArgs" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "testChildArgs" ((PVar "engines") (PVar "report") (PVar "cases") (PVar "filterOpt") (PVar "seedOpt") (PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "test")) (EVar "f") (ELit (LString "--engines")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "engineName")) (EVar "engines"))) (ELit (LString "--cases")) (EApp (EVar "intToString") (EVar "cases"))) (EMatch (EVar "report") (arm (PCon "EveryRow") () (EListLit)) (arm (PCon "OmitPlainPasses") () (EListLit (ELit (LString "--quiet")))))) (EMatch (EVar "filterOpt") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--filter")) (EVar "s"))) (arm (PCon "None") () (EListLit)))) (EMatch (EVar "seedOpt") (arm (PCon "Some" (PVar "s")) () (EListLit (ELit (LString "--seed")) (EApp (EVar "intToString") (EVar "s")))) (arm (PCon "None") () (EListLit)))) (EApp (EVar "policyFlagArgs") (ELit LUnit))))
(DTypeSig true "testFilesGo" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "Report") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Bool") (TyCon "Bool")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))))))))))
(DFunDef false "testFilesGo" (PWild PWild PWild PWild PWild PWild PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "testFilesGo" ((PVar "engines") (PVar "report") PWild PWild (PVar "stdlibDir") (PVar "cases") (PVar "filterOpt") (PVar "seedOpt") (PVar "files") (PVar "acc")) (EBlock (DoLet false false (PVar "medaka") (EApp (EVar "executablePath") (ELit LUnit))) (DoLet false false (PVar "childArgvs") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "testChildArgs") (EVar "engines")) (EVar "report")) (EVar "cases")) (EVar "filterOpt")) (EVar "seedOpt"))) (EVar "files"))) (DoLet false false (PVar "jobs") (EApp (EVar "testJobs") (ELit LUnit))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-group"))) (ELit (LString "build"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openGroupWalk") (EVar "medaka")) (EVar "engines")) (EVar "filterOpt")) (EVar "stdlibDir")) (EVar "jobs")) (EVar "files"))))) (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "childJobsPrefix") (EApp (EApp (EMethodRef "min") (EVar "jobs")) (EApp (EMethodRef "length") (EVar "files")))) (EVar "jobs")) (EApp (EApp (EVar "childGcMarkersPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_MARKERS"))) (ELit (LString "")))) (EVar "jobs"))) (EApp (EVar "groupWalkEnv") (EVar "groups")))) (DoLet false false (PVar "argvs") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "f") (PVar "argv")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "seedAssignments") (ELit LUnit)) (EVar "prefix")) (EApp (EVar "childAckPrefix") (EVar "f"))) (EListLit (EVar "medaka"))) (EVar "argv")))) (EVar "files")) (EVar "childArgvs"))) (DoLet false false (PTuple (PVar "failedSoFar") (PVar "seenSoFar")) (EVar "acc")) (DoLet false false (PCon "WalkOutcome" (PVar "failed") (PVar "seen") (PVar "notMissed")) (EIf (EBinOp "<=" (EVar "jobs") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (ELit (LString "env"))) (EVar "files")) (EVar "argvs")) (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "failedSoFar")) (EVar "seenSoFar")) (EVar "False"))) (EApp (EApp (EApp (EVar "testFilesReport") (EVar "files")) (EApp (EApp (EApp (EVar "runCommandBatch") (ELit (LString "env"))) (EVar "jobs")) (EVar "argvs"))) (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "failedSoFar")) (EVar "seenSoFar")) (EVar "False"))))) (DoExpr (EApp (EVar "closeGroupWalk") (EVar "groups"))) (DoExpr (ETuple (EBinOp "||" (EVar "failed") (EBinOp "&&" (EApp (EVar "isSome") (EVar "filterOpt")) (EApp (EVar "not") (EVar "notMissed")))) (EVar "seen")))))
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
(DData Private "WalkOutcome" () ((variant "WalkOutcome" (ConNamed (field "walkFailed" (TyCon "Bool")) (field "walkSeed" (TyCon "Bool")) (field "walkNotMissed" (TyCon "Bool"))))) ())
(DTypeSig false "walkJoin" (TyFun (TyCon "WalkOutcome") (TyFun (TyCon "WalkOutcome") (TyCon "WalkOutcome"))))
(DFunDef false "walkJoin" ((PCon "WalkOutcome" (PVar "f") (PVar "s") (PVar "n")) (PCon "WalkOutcome" (PVar "f2") (PVar "s2") (PVar "n2"))) (EApp (EApp (EApp (EVar "WalkOutcome") (EBinOp "||" (EVar "f") (EVar "f2"))) (EBinOp "||" (EVar "s") (EVar "s2"))) (EBinOp "||" (EVar "n") (EVar "n2"))))
(DTypeSig false "testFilesSerial" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "WalkOutcome") (TyEffect ("IO") None (TyCon "WalkOutcome")))))))
(DFunDef false "testFilesSerial" ((PVar "medaka") (PCons (PVar "f") (PVar "rest")) (PCons (PVar "argv") (PVar "argvs")) (PVar "acc")) (EBlock (DoLet false false (PVar "one") (EApp (EApp (EApp (EVar "testFilesReport") (EListLit (EVar "f"))) (EListLit (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EVar "argv")))) (EApp (EApp (EApp (EVar "WalkOutcome") (EVar "False")) (EVar "False")) (EVar "False")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "testFilesSerial") (EVar "medaka")) (EVar "rest")) (EVar "argvs")) (EApp (EApp (EVar "walkJoin") (EVar "acc")) (EVar "one"))))))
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
