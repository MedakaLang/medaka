# META
source_lines=1063
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_trees.mdk — the prelude, graph and elaborated trees one
-- `medaka test` run of a file prepares before its phases read them, and the gate
-- verdict read off the same elaboration.
--
-- A file with no imports is elaborated as a one-module graph beside the prelude;
-- a file with imports loads its real sibling graph, so instances and values of
-- other modules resolve.  An import-bearing target loads its graph once
-- (`prepareMulti`), with the located loader, and the property and `test "…"`
-- phases share one elaboration of it.  The located loader is not optional: a
-- diagnostic raised while a phase evaluates (a doctest panic, an ambiguous
-- dispatch) carries the span of the tree it was evaluating, so the
-- placeholder-loc `loadProgram` renders those as `:0:0:`.
--
-- The examples' synth bindings are ordinary top-level `DFunDef`s, and the
-- property and `test "…"` phases select their bodies by declaration shape out of
-- the elaborated root module, so sharing the injected trees with them is inert;
-- the injection is empty for a module with no doctests.

import frontend.ast.{Decl, Loc(..), SiblingPair, injectIntoLast}
import tools.target_parse.{TestTarget(..), targetRaw}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.resolve_error.{ResError, resErrorLoc}
import frontend.resolve.{
  ResolvedProgram, openWalk, resolveFile, ResolveWalk, resolveGraph,
  resolveLastAgain, resolvedCore, resolvedErrorsByModule, resolvedModules
}
import frontend.resolve_trust.{ownClasses}
import driver.loader.{
  JudgedLoad(..), entryFileOf, loadProgramFilesLocatedCachedSourcesJudgedE,
  stdlibOwnership, fileOwnership, dropPathTriple, modIdToPath
}
import driver.interface_files.{
  loadPreludeInterface, loadPreludeElab, treesLoaded, seedStdlibTreeFiles,
  shippedModuleParser, withHeldPrelude, FileVerdict, SideFile(..),
  PreludeInputs(..), staleLine, preludeDeclsVerdict, reportStaleLine
}
import types.typecheck.{
  TcDiag(..), driveInputsFor, elaborateModules, elaborateModulesChainReport,
  elaborateModulesWithReport
}
import types.tc_types.{DriveInputs, DriveOutputs, ElabResult(..), StepKeys(..)}
import types.publish.{TcReport, eachReport}
import types.module_interface.{retainModuleInterfaces}
import types.target_profile.{selectedProfile}
import driver.main_autoprint.{valueMainCandidate}
import driver.module_store.{checkStoreOfEnv}
import io.{runCommandOk}
import types.private_mangle.{mangleCtorCollisionsPair}
import types.program_facts.{ProgramFacts, factsOfElab, withSibling}
import eval.eval.{modulePathMap}
import tools.doctest.{
  Example, Engine, DoctestBatch, doctestBatch, buildSynthDecls, withLineErrors,
  exampleLine
}
import tools.native_test_decls.{testsHeldByGroup}
import tools.test_record.{noteTestSources}
import tools.native_probe.{NativeArmResults}
import tools.probe_backend.{probeBackendOf}
import tools.prop_plan.{declaresArbitrary}
import tools.prop_runner.{hasProps}
import tools.eval_props.{EvalWorkerRows}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omKeys}
import driver.diagnostics.{
  frontEnd, FrontInput(..), FrontDriveIn, FrontPolicy(..), FrontProgram(..),
  FrontNaming(..), ChainSteps(..), siblingPairsOf, chainKeyOf, graphIdOf,
  savedTreeKeys, desugaredModPairs, diagIsError, guardedFrontWalk, checkDriveOf,
  judgedInputs
}
import driver.stdlib_exports.{hintResErrors, stdlibExportsReader}
import driver.stage_diags.{resDiagText}
import support.util.{isNonEmptyL, preludeModuleId, reverseL}
import list.{last}
import support.stage_count.{failWith}
import support.timer.{perfEnabled, now, emitPhase}
import tools.test_gate.{
  TestReportError(..), diagnosticGate, graphTrust, loadFailure, resolveGate,
  targetTrust
}
import tools.test_options.{TestOptions, hasInterpEngine}
import tools.target_gate.{withTargetRefusal}
import tools.test_selection.{nativeRawTests}

-- A program as written: desugared, not yet elaborated.  [ownership] is its
-- stdlib ownership, as `stdlibOwnership` states it.
public export data WrittenProgram = WrittenProgram {
  runtime : List Decl,
  core : List Decl,
  modules : List (String, List Decl),
  ownership : (Bool, List String),
}

-- A program as written beside its elaboration: the constructor-mangled trees
-- every phase evaluates, and the facts of the elaboration that produced them.
public export data ProgramTrees = ProgramTrees {
  written : WrittenProgram,
  core : List Decl,
  modules : List (String, List Decl),
  facts : ProgramFacts,
  helperDrive : HelperDrive,
}

-- How a program is elaborated again for its property bridges: [own] is the
-- diagnostics of the program as written, and [bridged] the trees and the
-- diagnostics of the program as written with declarations appended to its last
-- module.  Both are one configuration's, so a diagnostic of [bridged] that
-- [own] lacks is a bridge's.  The trees [bridged] returns carry this drive.
public export data HelperDrive = HelperDrive {
  own : Unit -> <IO> List (String, TcDiag),
  bridged : List Decl -> <IO> (ProgramTrees, List (String, TcDiag)),
}

-- The prelude a run is checked and evaluated against: its sources, and both
-- halves desugared.  Desugaring draws binder ids at first demand, so a verb
-- builds this once, where it first needs either half (`testPrelude`).
public export data TestPrelude = TestPrelude {
  inputs : PreludeInputs,
  runtimeDecls : List Decl,
  coreDecls : List Decl,
}

export
testPrelude : PreludeInputs -> TestPrelude
testPrelude inputs =
  let runtimeDecls = desugaredPrelude inputs.pnRuntimeSrc
  let coreDecls = desugaredPrelude inputs.pnCoreSrc
  TestPrelude { inputs, runtimeDecls, coreDecls }

-- Hold the prelude's interface and elaborated trees for this process, so the
-- drives built by `testDriveInputs` skip core's pass.  [report] is the verb's
-- own process: it prints the trees' and the declarations' verdicts once, a stop
-- under MEDAKA_STRICT; a props worker, spawned by that process, prints nothing.
export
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
-- The first argument is the program's stdlib ownership.
export
testDriveInputs : (Bool, List String) ->
  List SiblingPair ->
  List Decl ->
  DriveInputs
testDriveInputs (flat, owned) sibling coreDecls =
  let held =
    withHeldPrelude coreDecls (driveInputsFor !selectedProfile flat owned)
  { held | diSibling = sibling }

-- The stdlib ownership of [target] elaborated alone, under its own id.
export
singleOwnership : TestPrelude -> TestTarget -> <IO> (Bool, List String)
singleOwnership prelude target =
  fileOwnership prelude.inputs.pnStdlibDir target.path target.moduleId

-- The prelude a single-file elaboration runs against: none when the file under
-- test is the prelude.
export
livePreludeOf : List Decl -> TestTarget -> List Decl
livePreludeOf coreDecls target =
  if target.moduleId == preludeModuleId then [] else coreDecls

-- [decls] as the single file [rootId], resolved against [runtimeDecls] and
-- [livePrelude] with no module guarded.
export
resolveSingle : List Decl -> List Decl -> String -> List Decl -> ResolvedProgram
resolveSingle runtimeDecls livePrelude rootId decls =
  resolveFile (openWalk runtimeDecls livePrelude) rootId decls

-- The prelude a single-file elaboration runs against and the module id it is
-- elaborated under, which is also pointed at `target`.
singleRootScope : List Decl -> TestTarget -> <IO> (List Decl, String)
singleRootScope coreDecls target =
  modulePathMap := [(target.moduleId, target.path)]
  (livePreludeOf coreDecls target, target.moduleId)

-- The tree the front end desugared from the located parse of the target: the
-- drive must read it, because a caller's own `userDecls` may come from an
-- unlocated parse, and a diagnostic raised against that tree has no range.
frontUserDecls : FrontDriveIn -> List Decl -> List Decl
frontUserDecls d fallback = match resolvedModules d.fdResolved
  (_, decls) :: _ => decls
  [] => fallback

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
export
singleFileGate : TestPrelude ->
  TestTarget ->
  <IO> Result TestReportError (Option ProgramTrees)
singleFileGate prelude target =
  let stdlibDir = prelude.inputs.pnStdlibDir
  let rootId = target.moduleId
  let trust = targetTrust target.path stdlibDir
  let front = perfRow "test-gate" "single" (_ =>
    frontEnd
      (stdlibExportsReader target.roots)
      (d =>
        let (trees, report, outputs) =
          singlePairDrive
            prelude
            { target | decls = frontUserDecls d target.decls }
            d.fdResolved
        (
          (
            trees,
            checkDriveOf
              (omKeys d.fdInputs.diStdlibOwned)
              []
              d.fdResolved
              report
              outputs,
          ),
          report,
          outputs,
        ))
      FrontInput {
        fiInputs =
          testDriveInputs (singleOwnership prelude target) [] prelude.coreDecls,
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
  let judged =
    withTargetRefusal
      prelude.inputs
      target.path
      (map snd front.foDriven)
      front.foDiags
  let diags = flatMap snd judged
  if isNonEmptyL (filter diagIsError diags) then
    let file = entryFileOf target.roots target.path
    Err (TestDiagnosticError [(file, target.source, diags)])
  else
    Ok (map fst front.foDriven)

-- `prepareSingle`'s elaboration as the gate's one drive: it poses the
-- value-main obligation the check drive poses, asks for what the target verdict
-- reads, and keeps the pair the phases go on to read.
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
    if rootId == preludeModuleId then
      resolveSingle prelude.runtimeDecls livePrelude rootId target.decls
    else
      resolved
  let ownership = singleOwnership prelude target
  let ((core, modules), facts, _, report, outputs) =
    elaborateModulesMangledReport
      ownership
      (valueMainCandidate prelude.coreDecls rawM)
      driven
  let written = WrittenProgram {
    runtime = prelude.runtimeDecls,
    core = livePrelude,
    modules = rawM,
    ownership = ownership,
  }
  let helperDrive = wholeHelperDrive written
  (ProgramTrees { written, core, modules, facts, helperDrive }, report, outputs)

-- One import-bearing target as `prepareMulti` is asked to prepare it.
public export data MultiRequest = MultiRequest {
  prelude : TestPrelude,
  target : TestTarget,
  treeUse : TreeUse,
  -- the doctest examples to judge beside the graph
  examples : List Example,
  stdlibTrees : StdlibTrees,
  -- a group probe already compiled the target (`heldByGroup`)
  held : Bool,
}

-- Which elaborated trees the phases of a run read: none, the graph as written,
-- or the graph with the examples' synth bindings in its entry.
public export data TreeUse =
  | TreesUnread
  | TreesAsWritten
  | TreesWithExamples
  deriving (Eq)

-- The verb's own process evaluates no example: the interpreter's run in a child,
-- which prepares the injected graph (`test_worker.exampleTrees`), and a compiled
-- engine's in its probe.
export
treeUseOf : List Engine -> TestTarget -> TreeUse
treeUseOf engines target =
  if treesUnread engines target.decls then TreesUnread else TreesAsWritten

-- Where the trees of an imported stdlib module come from: the files the
-- toolchain ships, or an elaboration of its source.
public export data StdlibTrees = FromShippedFiles | FromSource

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
export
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

-- The gate judges the graph as written. Only a phase that runs can force
-- its prepared trees. Interpreter doctests elaborate their injected entry then;
-- every other phase receives the pair already computed by the gate.
type Prepared = Unit -> <IO> Result String ProgramTrees

-- Load + elaborate, once, for an import-bearing target: the gate text (None when
-- the module type-checks) beside the trees the three phases share.
--
-- The gate must not read the doctest-injected tree.  A doctest expression is not
-- part of what `medaka check` accepts: an example need not type-check, and
-- `stdlib/async.mdk`'s `async.run (sleep …)` examples perform `<Clock>` inside
-- the synthesized `example () = debug (…)` functions.  Reading the injected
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
-- On either arm a graph resolve rejects is never elaborated (`gatedDrive`).
--
-- A target a group probe already compiled (`heldByGroup`) whose trees no phase
-- reads is not elaborated; only its resolve gate runs, after the load has set
-- `modulePathMap`.
export
prepareMulti : MultiRequest ->
  <IO> Result TestReportError (Prepared, DoctestBatch)
prepareMulti request =
  let TestTarget { path, roots, ... } = request.target
  let PreludeInputs { pnStdlibDir = stdlibDir, pnRuntimeSrc, pnCoreSrc, ... } =
    request.prelude.inputs
  let load = perfRow "test-load" path (_ =>
    loadProgramFilesLocatedCachedSourcesJudgedE
      (shippedModuleParser
        (msg => reportTestLine (Some msg))
        (shippedTrees request))
      (Ref omEmpty)
      (_ => None)
      path
      roots)
  noteTestSources load.jlSources
  match load.jlResult
    Err le => Err (loadFailure stdlibDir path le)
    Ok (mods, _) =>
      modulePathMap := map modIdToPath mods
      let sibling = siblingPairsOf roots mods
      -- The graph as written is resolved once, and every reader of it (the gate,
      -- the held gate, the examples, the injected drive) reads this value.
      -- Internal externs are judged as `medaka check` judges them.
      let (trusted, classes) =
        graphTrust path roots stdlibDir (map dropPathTriple mods)
      let walk =
        guardedFrontWalk False trusted classes sibling pnRuntimeSrc pnCoreSrc
      let written = resolveGraph walk (desugaredModPairs mods)
      let (batch, injectedProgram) =
        examplesResolved walk written roots request.examples
      let prepared =
        if request.held && request.treeUse == TreesUnread then
          unlessRefused
            (preparedPair unreadTrees)
            (resolveGate roots load.jlSources mods written)
        else if request.treeUse == TreesUnread && checkedClean path then
          Ok (preparedPair unreadTrees)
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
                GraphScope {
                  walk = walk,
                  ownership =
                    stdlibOwnership
                      path
                      roots
                      stdlibDir
                      (map dropPathTriple mods),
                }
                load.jlSources
                mods
                written
                (buildSynthDecls batch.bindings)
                injectedProgram)
      map (work => (work, batch)) prepared

-- Whether `medaka check` of the file at [path], run by this binary as a child,
-- reports nothing.  The child reads the check store, which holds what an
-- earlier check judged of each module, so a graph it knows is judged without
-- being elaborated in this process.  A child that reports anything settles
-- nothing here: the caller's own gate then says it in the test verb's words.
-- False with no store to read, where the child would elaborate what this
-- process can, and under a target profile, which a check keeps no store for.
-- A compiled probe is built from a program its emitter checks without the
-- store, so a verdict the store got wrong still fails that build.
checkedClean : String -> <IO> Bool
checkedClean path = match checkStoreOfEnv ()
  Ok (Some _) if isNone !selectedProfile =>
    isOk (runCommandOk (executablePath ()) ["check", path])
  _ => False

-- [value], or a gate's refusal when it has one.
unlessRefused : a -> Option TestReportError -> Result TestReportError a
unlessRefused _ (Some err) = Err err
unlessRefused value None = Ok value

-- The gate is the verbs' shared front end (`frontEnd`) over the graph as
-- loaded, with [drive] as its typecheck, so resolve runs before any drive.  A
-- graph resolve rejects is judged as `check --json` judges it: its resolve
-- errors, then a check drive of the modules the rejection does not block
-- (`DriveUnblocked`).  [drive] never sees such a graph, because its resolve
-- errors already are the verdict and a drive would add nothing to them.  An
-- admitted graph is driven by [drive], and its per-module diagnostics are
-- bucketed by the fold `check` uses, and the selected profile judges a graph
-- they accept.  The elaboration is `None` exactly when
-- resolve rejected the graph, and the gate is then an error.  An unbound name
-- a module under [stdlibDir] exports carries `check`'s import remedy.  The verdict is
-- read off [written], the graph as `prepareMulti` resolved it once, with
-- the internal-extern guard lifted for the modules [trusted] names.
gatedDrive : MultiRequest ->
  GraphScope ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  (ResolvedProgram -> <IO> (ElabResult, TcReport, DriveOutputs)) ->
  <IO> Result TestReportError (Option ElabResult)
gatedDrive request scope sources mods written drive =
  let TestTarget { path, roots, ... } = request.target
  let inputs = request.prelude.inputs
  let GraphScope { walk, ownership = (flat, owned) } = scope
  let front =
    frontEnd
      (stdlibExportsReader roots)
      (d => drive d.fdResolved)
      FrontInput {
        fiInputs = { driveInputsFor !selectedProfile flat owned |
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
  let judged =
    withTargetRefusal
      inputs
      path
      (map
        (_ => checkDriveOf owned mods written front.foReport front.foOutputs)
        front.foDriven)
      front.foDiags
  unlessRefused front.foDriven (diagnosticGate sources judged)

-- The doctest examples of a loaded graph, each resolved in its module's own
-- scope: the synth bindings, under names no module can declare
-- (`buildSynthResults`), are appended to the entry of [written], the graph as
-- resolved under [walk], and the entry alone is resolved again
-- (`injectedResolved`).  A graph with no example to run is not resolved again.
-- The program is the injected drive's (`forceInjected`) when it is handed on.
examplesResolved : ResolveWalk ->
  ResolvedProgram ->
  List String ->
  List Example ->
  <IO> (DoctestBatch, Option ResolvedProgram)
examplesResolved walk written roots examples =
  let (entryId, entryDecls) = entryOf written
  examplesJudged
    roots
    (doctestBatch entryId entryDecls examples)
    (injectedResolved walk written)

-- The entry of [resolved], its last module.  Its imports name the modules the
-- load found, so the qualifiers they derive are the ones the module's own code
-- writes: read from the file alone, `import a.b` would be the name `b` of `a`.
entryOf : ResolvedProgram -> (String, List Decl)
entryOf resolved = optionOr ("", []) (last (resolvedModules resolved))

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
-- resolved under the module id `exampleEnv` elaborates it as.  The prelude under
-- test resolves against its own declarations alone, as `exampleEnv` elaborates
-- it.  An example runs the module's code, so its internal externs are judged by
-- the module's trust, as the module's body is, though `medaka check` reads no
-- example.
export
singleExamplesResolved : TestPrelude ->
  TestTarget ->
  List Example ->
  <IO> (DoctestBatch, Option ResolvedProgram)
singleExamplesResolved prelude target examples =
  let stdlibDir = prelude.inputs.pnStdlibDir
  let livePrelude = livePreludeOf prelude.coreDecls target
  let batch = doctestBatch target.moduleId target.decls examples
  let trust = targetTrust target.path stdlibDir
  let walk = { openWalk prelude.runtimeDecls livePrelude |
    rwAllowInternal = trust.etTrusted,
    rwClasses = ownClasses trust.etClass,
  }
  examplesJudged target.roots batch (synthDecls =>
    resolveFile walk target.moduleId (target.decls ++ synthDecls))

-- [batch] with resolve's verdict on the examples folded in, beside the program
-- [resolve] made when the examples' drive runs that same tree.
-- [resolve] judges the program the synth bindings are appended to, by the
-- errors of its entry, the module they are appended to.  An example resolve
-- rejects carries resolve's message, with `check`'s import remedy, from here
-- on, so no engine runs it; its binding is then not in the tree the drive runs,
-- so the program is not handed on.  With no binding to judge, resolve is not
-- run.
examplesJudged : List String ->
  DoctestBatch ->
  (List Decl -> <IO> ResolvedProgram) ->
  <IO> (DoctestBatch, Option ResolvedProgram)
examplesJudged roots batch resolve = match buildSynthDecls batch.bindings
  [] => (batch, None)
  synthDecls =>
    let resolved = resolve synthDecls
    let errors =
      hintResErrors (stdlibExportsReader roots) (entryResErrors resolved)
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

-- What every drive of one loaded graph is made under: the walk it is resolved
-- by and its stdlib ownership.
data GraphScope = GraphScope {
  walk : ResolveWalk,
  ownership : (Bool, List String),
}

elaborateFor : MultiRequest ->
  GraphScope ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  List Decl ->
  Option ResolvedProgram ->
  <IO> Result TestReportError Prepared
elaborateFor request scope sources mods written synthDecls injectedProgram =
  let prelude = request.prelude
  let rawModules = desugaredModPairs mods
  if request.treeUse == TreesWithExamples then
    let drive = recordingTestDrive request scope mods
    let verbatim = drive (valueMainCandidate prelude.coreDecls rawModules)
    let injected =
      _ => perfRow "test-elab" "injected" (_ =>
        forceInjected
          prelude
          scope
          drive
          mods
          synthDecls
          written
          injectedProgram)
    map (_ => injected) (gatedDrive request scope sources mods written verbatim)
  else
    -- A bridge is of an `Arbitrary` impl, so the graph of a target with
    -- properties is recorded for its bridges only when a module declares one.
    let recorded =
      hasProps request.target.decls
        && any (m => declaresArbitrary (snd m)) rawModules
    let drive =
      if recorded then
        recordingTestDrive
          request
          scope
          mods
          (valueMainCandidate prelude.coreDecls rawModules)
      else
        oneShotElab request scope mods
    let trees = gatedTrees prelude scope drive rawModules written
    map
      (elaborated =>
        preparedPair (option unelaboratedTrees (e => Ok (trees e)) elaborated))
      (gatedDrive request scope sources mods written drive)

-- The graph as written supplies both the gate and the test phases. Its subject
-- remains a fresh check so a test sibling sees the subject's private bindings.
oneShotElab : MultiRequest ->
  GraphScope ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <IO> (ElabResult, TcReport, DriveOutputs)
oneShotElab request scope mods resolved =
  let coreDecls = resolvedCore resolved
  let decls = resolvedModules resolved
  let valueMain = valueMainCandidate coreDecls decls
  let inputs =
    judgedInputs
      (testDriveInputs scope.ownership scope.walk.rwSibling coreDecls)
      decls
  let seeded = seedTestTrees request scope mods resolved
  match savedTreeKeys (omKeys seeded) mods resolved
    None => elaborateModulesWithReport inputs valueMain None resolved
    Some keys => elaborateModulesChainReport inputs valueMain "" keys resolved

seedTestTrees : MultiRequest ->
  GraphScope ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <IO> OrdMap String
seedTestTrees request scope mods resolved = match shippedTrees request
  None => omEmpty
  Some inputs =>
    seedStdlibTreeFiles
      failWith
      inputs
      (snd scope.ownership)
      mods
      (resolvedModules resolved)

-- The phases' trees: [modules] beside their elaboration.
treesOfElab : TestPrelude ->
  GraphScope ->
  List (String, List Decl) ->
  ElabResult ->
  ProgramTrees
treesOfElab prelude scope rawModules elaborated =
  let sibling = scope.walk.rwSibling
  let written = WrittenProgram {
    runtime = prelude.runtimeDecls,
    core = prelude.coreDecls,
    modules = rawModules,
    ownership = scope.ownership,
  }
  let (core, modules) =
    mangleCtorCollisionsPair sibling (elaborated.erCore, elaborated.erModules)
  let facts = withSibling sibling (factsOfElab elaborated)
  let helperDrive = wholeHelperDrive written
  ProgramTrees { written, core, modules, facts, helperDrive }

-- The trees of [elaborated], the gate's elaboration of [written] by [drive].
-- Its bridges are elaborated by [drive] too, over the entry resolved again
-- with them in it (`injectedResolved`), so under the walk and the inputs of
-- the gate: a drive that recorded the modules before the entry serves them,
-- and any other elaborates the graph again.
gatedTrees : TestPrelude ->
  GraphScope ->
  (ResolvedProgram -> <IO> (ElabResult, TcReport, DriveOutputs)) ->
  List (String, List Decl) ->
  ResolvedProgram ->
  ElabResult ->
  ProgramTrees
gatedTrees prelude scope drive rawModules written elaborated =
  let trees = treesOfElab prelude scope rawModules elaborated
  { trees | helperDrive = gated () }
  where
    gated _ = HelperDrive {
      own = _ => elabErrors elaborated,
      bridged =
        decls =>
          let (elab, _, _) = drive (injectedResolved scope.walk written decls)
          let trees =
            treesOfElab prelude scope (injectIntoLast decls rawModules) elab
          ({ trees | helperDrive = gated () }, elabErrors elab),
    }

-- The errors of an elaboration, each under its module.
elabErrors : ElabResult -> List (String, TcDiag)
elabErrors elab = elab.erResidual ++ perModuleErrors elab.erPerModule []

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
  GraphScope ->
  List (String, String, List Decl) ->
  TestTreeDrive
recordingTestDrive request scope mods =
  let chainKey = chainKeyOf request.target.path request.target.roots
  let held = Ref None
  valueMain resolved =>
    let keys = match held.value
      Some before => before
      None =>
        retainModuleInterfaces (map ((mid, _, _) => mid) mods)
        let seeded = seedTestTrees request scope mods resolved
        let first = RecordingWithTrees (graphIdOf mods).giSteps seeded
        held := Some first
        first
    elaborateModulesChainReport
      (judgedInputs
        (testDriveInputs
          scope.ownership
          scope.walk.rwSibling
          (resolvedCore resolved))
        (resolvedModules resolved))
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
export
injectedExampleDiags : Ref (OrdMap String)
injectedExampleDiags = Ref omEmpty

-- Each error of [perMod]'s last module (the one the examples are injected into)
-- under its line.  An example's binding is parsed on its own doctest line
-- (`tools.doctest`'s `synthOne`), a comment line no declaration of the module
-- starts on.
export
exampleDiagLines : List (String, (List TcDiag, List TcDiag)) -> OrdMap String
exampleDiagLines perMod = match reverseL perMod
  (_, (errs, _)) :: _ =>
    firstMessagePerLine
      (flatMap
        (d => match d
          TcDiag _ _ (Some (Loc _ line _ _ _)) msg _ _ _ => [(line, msg)]
          _ => [])
        (flatMap eachReport errs))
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
  GraphScope ->
  TestTreeDrive ->
  List (String, String, List Decl) ->
  List Decl ->
  ResolvedProgram ->
  Option ResolvedProgram ->
  <IO> Result String ProgramTrees
forceInjected prelude scope drive mods synthDecls written injectedProgram =
  let injected = injectIntoLast synthDecls (desugaredModPairs mods)
  let resolved = match injectedProgram
    Some program => program
    None => injectedResolved scope.walk written synthDecls
  let (elab, _, _) = drive False resolved
  injectedExampleDiags := exampleDiagLines elab.erPerModule
  Ok (treesOfElab prelude scope injected elab)

-- The phases' trees, or `unreadTrees` when no phase under `engines` reads
-- them.  The gate is decided before this and does not depend on it.
export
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

-- Stands in for the trees whenever `treesUnread` holds.
export
unreadTrees : Result String ProgramTrees
unreadTrees =
  Err
    "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"

-- The single-file prop/`test "…"` arm's elaboration: the degenerate 1-module
-- list over the whole prelude (`livePreludeOf`, so `medaka test
-- stdlib/core.mdk` does not double-prepend it).  Built once and shared by the
-- two phases, rather than elaborated once in each.  Nothing is injected, so its
-- diagnostics are the `helperElabDiags` of the program, and its drive holds them.
export
prepareSingle : TestPrelude -> TestTarget -> <IO> ProgramTrees
prepareSingle prelude target =
  let (livePrelude, rootId) = singleRootScope prelude.coreDecls target
  let written = WrittenProgram {
    runtime = prelude.runtimeDecls,
    core = livePrelude,
    modules = [(rootId, target.decls)],
    ownership = singleOwnership prelude target,
  }
  let (trees, diags) =
    perfRow "test-elab" "single" (_ => helperElaboration written [])
  { trees | helperDrive = { trees.helperDrive | own = _ => diags } }

-- The prelude-only arm's prop/`test "…"` pair, or `unreadTrees` when no phase
-- under `engines` reads it.  [held] is the gate's pair, or `None` when its
-- drive made none.
export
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
    None => Ok (prepareSingle prelude target)

-- The elaboration of [resolved] with constructors that collide across units
-- renamed.
--
-- `eval.evalModulesRootEnvFacts` / `evalModulesWith` apply this rename themselves,
-- but applying it only there is not enough for `medaka test`: the `test "…"` and
-- prop phases pull their BODIES out of the SAME elaborated module list they hand
-- the driver (`elaboratedRootProps`, `collectTests`) and evaluate them in the
-- driver's env.  A body left with bare constructor references would look for a
-- cell the rename has moved.  Applying it here renames env and bodies together;
-- the driver's own call is then an idempotent no-op.  The elaboration's facts and
-- its error diagnostics, each keyed by its module, come back beside the trees.
elaborateModulesMangled : (Bool, List String) ->
  ResolvedProgram ->
  ((List Decl, List (String, List Decl)), ProgramFacts, List (String, TcDiag))
elaborateModulesMangled ownership resolved =
  let (trees, facts, diags, _, _) =
    elaborateModulesMangledReport ownership False resolved
  (trees, facts, diags)

-- `elaborateModulesMangled` beside its drive's report and outputs, with the
-- value-main obligation [valueMain] posed.
elaborateModulesMangledReport : (Bool, List String) ->
  Bool ->
  ResolvedProgram ->
  ((List Decl, List (String, List Decl)), ProgramFacts, List (String, TcDiag), TcReport, DriveOutputs)
elaborateModulesMangledReport ownership valueMain resolved =
  let (elab, report, outputs) =
    elaborateModulesWithReport
      (judgedInputs
        (testDriveInputs ownership [] (resolvedCore resolved))
        (resolvedModules resolved))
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

-- The root module's elaborated decls — the prop and `test "…"` bodies both come
-- from here.  The root module is the LAST in the list (the loader returns
-- modules dependency-first, so the entry is last), and the degenerate 1-module
-- single-file list is its own root.  Falls back to the raw `userDecls` for an
-- empty list, which no caller produces.
export
elaboratedRootProps : List (String, List Decl) -> List Decl -> List Decl
elaboratedRootProps modules userDecls = optionOr userDecls (lastModule modules)

lastModule : List (String, List Decl) -> Option (List Decl)
lastModule [] = None
lastModule [(_, decls)] = Some decls
lastModule (_ :: rest) = lastModule rest

-- One drive over [program] with [decls] injected into its last module: the
-- trees with their facts, and the diagnostics of the same elaboration.
export
helperElaboration : WrittenProgram ->
  List Decl ->
  (ProgramTrees, List (String, TcDiag))
helperElaboration program decls =
  let written = { program | modules = injectIntoLast decls program.modules }
  let ((core, modules), facts, diags) =
    elaborateModulesMangled
      written.ownership
      (resolveGraph (openWalk written.runtime written.core) written.modules)
  let helperDrive = wholeHelperDrive program
  (ProgramTrees { written, core, modules, facts, helperDrive }, diags)

-- The drive of a program elaborated outside a gate of its graph, a single
-- file's among them: each elaboration is of the whole program, resolved under
-- the open walk (`helperElaboration`).
wholeHelperDrive : WrittenProgram -> HelperDrive
wholeHelperDrive program = HelperDrive {
  own = _ => helperElabDiags program,
  bridged = decls => helperElaboration program decls,
}

-- The program's own elaboration diagnostics: the baseline a helper pass is
-- measured against.  A diagnostics-only drive, so it restores the evidence
-- table the trees evaluated after it were elaborated under.
export
helperElabDiags : WrittenProgram -> List (String, TcDiag)
helperElabDiags program =
  let elab =
    elaborateModules
      (testDriveInputs program.ownership [] program.core)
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

-- What the engines computed before the phase that reports it: the merged
-- probe's rows, and the interpreter worker's.
public export data EngineRows = EngineRows {
  merged : Option NativeArmResults,
  worker : EvalWorkerRows,
}

-- One `[perf]` row (`MEDAKA_PERF`, support/timer.mdk) around a step of the
-- harness itself, so the parent's load, gate, phase elaboration and prop
-- planning are measured beside the child builds' `emit-ir`/`clang` rows.
export
perfRow : String -> String -> (Unit -> <IO> a) -> <IO> a
perfRow label ops work =
  let t0 = now ()
  let result = work ()
  emitPhase (perfEnabled ()) label (now () - t0) ops
  result
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true) (mem "SiblingPair" false) (mem "injectIntoLast" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "targetRaw" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" false) (mem "resErrorLoc" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "openWalk" false) (mem "resolveFile" false) (mem "ResolveWalk" false) (mem "resolveGraph" false) (mem "resolveLastAgain" false) (mem "resolvedCore" false) (mem "resolvedErrorsByModule" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "ownClasses" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "JudgedLoad" true) (mem "entryFileOf" false) (mem "loadProgramFilesLocatedCachedSourcesJudgedE" false) (mem "stdlibOwnership" false) (mem "fileOwnership" false) (mem "dropPathTriple" false) (mem "modIdToPath" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "loadPreludeElab" false) (mem "treesLoaded" false) (mem "seedStdlibTreeFiles" false) (mem "shippedModuleParser" false) (mem "withHeldPrelude" false) (mem "FileVerdict" false) (mem "SideFile" true) (mem "PreludeInputs" true) (mem "staleLine" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true) (mem "driveInputsFor" false) (mem "elaborateModules" false) (mem "elaborateModulesChainReport" false) (mem "elaborateModulesWithReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" false) (mem "DriveOutputs" false) (mem "ElabResult" true) (mem "StepKeys" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "eachReport" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "valueMainCandidate" false))))
(DUse false (UseGroup ("driver" "module_store") ((mem "checkStoreOfEnv" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisionsPair" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false) (mem "factsOfElab" false) (mem "withSibling" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "modulePathMap" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "Engine" false) (mem "DoctestBatch" false) (mem "doctestBatch" false) (mem "buildSynthDecls" false) (mem "withLineErrors" false) (mem "exampleLine" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "testsHeldByGroup" false))))
(DUse false (UseGroup ("tools" "test_record") ((mem "noteTestSources" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "declaresArbitrary" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRows" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "frontEnd" false) (mem "FrontInput" true) (mem "FrontDriveIn" false) (mem "FrontPolicy" true) (mem "FrontProgram" true) (mem "FrontNaming" true) (mem "ChainSteps" true) (mem "siblingPairsOf" false) (mem "chainKeyOf" false) (mem "graphIdOf" false) (mem "savedTreeKeys" false) (mem "desugaredModPairs" false) (mem "diagIsError" false) (mem "guardedFrontWalk" false) (mem "checkDriveOf" false) (mem "judgedInputs" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrors" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "resDiagText" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false) (mem "preludeModuleId" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "failWith" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true) (mem "diagnosticGate" false) (mem "graphTrust" false) (mem "loadFailure" false) (mem "resolveGate" false) (mem "targetTrust" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false) (mem "hasInterpEngine" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "nativeRawTests" false))))
(DData Public "WrittenProgram" () ((variant "WrittenProgram" (ConNamed (field "runtime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "ownership" (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "ProgramTrees" () ((variant "ProgramTrees" (ConNamed (field "written" (TyCon "WrittenProgram")) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "facts" (TyCon "ProgramFacts")) (field "helperDrive" (TyCon "HelperDrive"))))) ())
(DData Public "HelperDrive" () ((variant "HelperDrive" (ConNamed (field "own" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))) (field "bridged" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))))) ())
(DData Public "TestPrelude" () ((variant "TestPrelude" (ConNamed (field "inputs" (TyCon "PreludeInputs")) (field "runtimeDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "coreDecls" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig true "testPrelude" (TyFun (TyCon "PreludeInputs") (TyCon "TestPrelude")))
(DFunDef false "testPrelude" ((PVar "inputs")) (EBlock (DoLet false false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (DoLet false false (PVar "coreDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (DoExpr (ERecordCreate "TestPrelude" ((fa "inputs" (EVar "inputs")) (fa "runtimeDecls" (EVar "runtimeDecls")) (fa "coreDecls" (EVar "coreDecls")))))))
(DTypeSig true "holdTestPrelude" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "holdTestPrelude" ((PVar "report") (PVar "inputs")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "inputs"))) (DoLet false false (PVar "first") (EApp (EVar "not") (EApp (EVar "treesLoaded") (ELit LUnit)))) (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeElab") (EVar "inputs"))) (DoExpr (EIf (EBinOp "&&" (EVar "report") (EVar "first")) (EBlock (DoExpr (EApp (EVar "reportTestTrees") (EVar "verdict"))) (DoExpr (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "inputs")))))) (ELit LUnit)))))
(DTypeSig false "reportTestTrees" (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestTrees" ((PVar "verdict")) (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EVar "verdict"))))
(DTypeSig false "reportTestLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestLine" () (EApp (EApp (EVar "reportStaleLine") (EVar "failWith")) (EVar "None")))
(DTypeSig true "testDriveInputs" (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DriveInputs")))))
(DFunDef false "testDriveInputs" ((PTuple (PVar "flat") (PVar "owned")) (PVar "sibling") (PVar "coreDecls")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "withHeldPrelude") (EVar "coreDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flat")) (EVar "owned")))) (DoExpr (ERecordUpdate (EVar "held") ((fa "diSibling" (EVar "sibling")))))))
(DTypeSig true "singleOwnership" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "singleOwnership" ((PVar "prelude") (PVar "target")) (EApp (EApp (EApp (EVar "fileOwnership") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "moduleId")))
(DTypeSig true "livePreludeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "TestTarget") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "livePreludeOf" ((PVar "coreDecls") (PVar "target")) (EIf (EBinOp "==" (EFieldAccess (EVar "target") "moduleId") (EVar "preludeModuleId")) (EListLit) (EVar "coreDecls")))
(DTypeSig true "resolveSingle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram"))))))
(DFunDef false "resolveSingle" ((PVar "runtimeDecls") (PVar "livePrelude") (PVar "rootId") (PVar "decls")) (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "livePrelude"))) (EVar "rootId")) (EVar "decls")))
(DTypeSig false "singleRootScope" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "singleRootScope" ((PVar "coreDecls") (PVar "target")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (EFieldAccess (EVar "target") "moduleId") (EFieldAccess (EVar "target") "path"))))) (DoExpr (ETuple (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EVar "target")) (EFieldAccess (EVar "target") "moduleId")))))
(DTypeSig false "frontUserDecls" (TyFun (TyCon "FrontDriveIn") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "frontUserDecls" ((PVar "d") (PVar "fallback")) (EMatch (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved")) (arm (PCons (PTuple PWild (PVar "decls")) PWild) () (EVar "decls")) (arm (PList) () (EVar "fallback"))))
(DTypeSig true "singleFileGate" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ProgramTrees")))))))
(DFunDef false "singleFileGate" ((PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "rootId") (EFieldAccess (EVar "target") "moduleId")) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EFieldAccess (EVar "target") "roots"))) (ELam ((PVar "d")) (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EVar "singlePairDrive") (EVar "prelude")) (ERecordUpdate (EVar "target") ((fa "decls" (EApp (EApp (EVar "frontUserDecls") (EVar "d")) (EFieldAccess (EVar "target") "decls")))))) (EFieldAccess (EVar "d") "fdResolved"))) (DoExpr (ETuple (ETuple (EVar "trees") (EApp (EApp (EApp (EApp (EApp (EVar "checkDriveOf") (EApp (EVar "omKeys") (EFieldAccess (EFieldAccess (EVar "d") "fdInputs") "diStdlibOwned"))) (EListLit)) (EFieldAccess (EVar "d") "fdResolved")) (EVar "report")) (EVar "outputs"))) (EVar "report") (EVar "outputs")))))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EVar "testDriveInputs") (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target"))) (EListLit)) (EFieldAccess (EVar "prelude") "coreDecls"))) (fa "fiAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "fiTrusted" (EListLit)) (fa "fiClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass"))) (fa "fiRuntimeSrc" (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnCoreSrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontNamedFile") (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EVar "rootId")) (fa "fnStampedUnder" (ELit (LString "")))))) (ETuple (ELit (LString "")) (ELit (LString "")) (EApp (EVar "targetRaw") (EFieldAccess (EVar "target") "source"))))))))))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EFieldAccess (EVar "prelude") "inputs")) (EFieldAccess (EVar "target") "path")) (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "front") "foDriven"))) (EFieldAccess (EVar "front") "foDiags"))) (DoLet false false (PVar "diags") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "judged"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "entryFileOf") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "file") (EFieldAccess (EVar "target") "source") (EVar "diags"))))))) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "front") "foDriven")))))))
(DTypeSig false "singlePairDrive" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ProgramTrees") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "singlePairDrive" ((PVar "prelude") (PVar "target") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EVar "singleRootScope") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "rawM") (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "decls")))) (DoLet false false (PVar "driven") (EIf (EBinOp "==" (EVar "rootId") (EVar "preludeModuleId")) (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EVar "rootId")) (EFieldAccess (EVar "target") "decls")) (EVar "resolved"))) (DoLet false false (PVar "ownership") (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target"))) (DoLet false false (PTuple (PTuple (PVar "core") (PVar "modules")) (PVar "facts") PWild (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EVar "elaborateModulesMangledReport") (EVar "ownership")) (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawM"))) (EVar "driven"))) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EVar "livePrelude")) (fa "modules" (EVar "rawM")) (fa "ownership" (EVar "ownership"))))) (DoLet false false (PVar "helperDrive") (EApp (EVar "wholeHelperDrive") (EVar "written"))) (DoExpr (ETuple (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")) (fa "helperDrive" (EVar "helperDrive")))) (EVar "report") (EVar "outputs")))))
(DData Public "MultiRequest" () ((variant "MultiRequest" (ConNamed (field "prelude" (TyCon "TestPrelude")) (field "target" (TyCon "TestTarget")) (field "treeUse" (TyCon "TreeUse")) (field "examples" (TyApp (TyCon "List") (TyCon "Example"))) (field "stdlibTrees" (TyCon "StdlibTrees")) (field "held" (TyCon "Bool"))))) ())
(DData Public "TreeUse" () ((variant "TreesUnread" (ConPos)) (variant "TreesAsWritten" (ConPos)) (variant "TreesWithExamples" (ConPos))) ())
(DImpl true "Eq" ((TyCon "TreeUse")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TreesUnread") (PCon "TreesUnread")) () (EVar "True")) (arm (PTuple (PCon "TreesAsWritten") (PCon "TreesAsWritten")) () (EVar "True")) (arm (PTuple (PCon "TreesWithExamples") (PCon "TreesWithExamples")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "treeUseOf" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyCon "TreeUse"))))
(DFunDef false "treeUseOf" ((PVar "engines") (PVar "target")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "TreesUnread") (EVar "TreesAsWritten")))
(DData Public "StdlibTrees" () ((variant "FromShippedFiles" (ConPos)) (variant "FromSource" (ConPos))) ())
(DTypeSig false "shippedTrees" (TyFun (TyCon "MultiRequest") (TyApp (TyCon "Option") (TyCon "PreludeInputs"))))
(DFunDef false "shippedTrees" ((PVar "request")) (EMatch (EFieldAccess (EVar "request") "stdlibTrees") (arm (PCon "FromShippedFiles") () (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs"))) (arm (PCon "FromSource") () (EVar "None"))))
(DTypeSig true "heldByGroup" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "heldByGroup" ((PVar "options") (PVar "target")) (EMatch (ETuple (EFieldAccess (EVar "options") "engines") (EFieldAccess (EVar "options") "filter")) (arm (PTuple (PList (PVar "engine")) (PCon "None")) () (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EBinOp "&&" (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EApp (EApp (EApp (EApp (EVar "testsHeldByGroup") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))) (arm (PCon "None") () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeAlias false "Prepared" () (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))
(DTypeSig true "prepareMulti" (TyFun (TyCon "MultiRequest") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyTuple (TyCon "Prepared") (TyCon "DoctestBatch"))))))
(DFunDef false "prepareMulti" ((PVar "request")) (EBlock (DoLet false false (PRec "TestTarget" ((rf "path" None) (rf "roots" None)) true) (EFieldAccess (EVar "request") "target")) (DoLet false false (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "stdlibDir")) (rf "pnRuntimeSrc" None) (rf "pnCoreSrc" None)) true) (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs")) (DoLet false false (PVar "load") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-load"))) (EVar "path")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (EApp (EApp (EVar "shippedModuleParser") (ELam ((PVar "msg")) (EApp (EVar "reportTestLine") (EApp (EVar "Some") (EVar "msg"))))) (EApp (EVar "shippedTrees") (EVar "request")))) (EApp (EVar "Ref") (EVar "omEmpty"))) (ELam (PWild) (EVar "None"))) (EVar "path")) (EVar "roots"))))) (DoExpr (EApp (EVar "noteTestSources") (EFieldAccess (EVar "load") "jlSources"))) (DoExpr (EMatch (EFieldAccess (EVar "load") "jlResult") (arm (PCon "Err" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "path")) (EVar "le")))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods")))) (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "graphTrust") (EVar "path")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "False")) (EVar "trusted")) (EVar "classes")) (EVar "sibling")) (EVar "pnRuntimeSrc")) (EVar "pnCoreSrc"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PTuple (PVar "batch") (PVar "injectedProgram")) (EApp (EApp (EApp (EApp (EVar "examplesResolved") (EVar "walk")) (EVar "written")) (EVar "roots")) (EFieldAccess (EVar "request") "examples"))) (DoLet false false (PVar "prepared") (EIf (EBinOp "&&" (EFieldAccess (EVar "request") "held") (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesUnread"))) (EApp (EApp (EVar "unlessRefused") (EApp (EVar "preparedPair") (EVar "unreadTrees"))) (EApp (EApp (EApp (EApp (EVar "resolveGate") (EVar "roots")) (EFieldAccess (EVar "load") "jlSources")) (EVar "mods")) (EVar "written"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesUnread")) (EApp (EVar "checkedClean") (EVar "path"))) (EApp (EVar "Ok") (EApp (EVar "preparedPair") (EVar "unreadTrees"))) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (EIf (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesWithExamples")) (ELit (LString "check")) (ELit (LString "elaborate")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateFor") (EVar "request")) (ERecordCreate "GraphScope" ((fa "walk" (EVar "walk")) (fa "ownership" (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "path")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods"))))))) (EFieldAccess (EVar "load") "jlSources")) (EVar "mods")) (EVar "written")) (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings"))) (EVar "injectedProgram"))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "work")) (ETuple (EVar "work") (EVar "batch")))) (EVar "prepared")))))))))
(DTypeSig false "checkedClean" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "checkedClean" ((PVar "path")) (EMatch (EApp (EVar "checkStoreOfEnv") (ELit LUnit)) (arm (PCon "Ok" (PCon "Some" PWild)) ((GBool (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))))) (EApp (EVar "isOk") (EApp (EApp (EVar "runCommandOk") (EApp (EVar "executablePath") (ELit LUnit))) (EListLit (ELit (LString "check")) (EVar "path"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "unlessRefused" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")))))
(DFunDef false "unlessRefused" (PWild (PCon "Some" (PVar "err"))) (EApp (EVar "Err") (EVar "err")))
(DFunDef false "unlessRefused" ((PVar "value") (PCon "None")) (EApp (EVar "Ok") (EVar "value")))
(DTypeSig false "gatedDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ElabResult")))))))))))
(DFunDef false "gatedDrive" ((PVar "request") (PVar "scope") (PVar "sources") (PVar "mods") (PVar "written") (PVar "drive")) (EBlock (DoLet false false (PRec "TestTarget" ((rf "path" None) (rf "roots" None)) true) (EFieldAccess (EVar "request") "target")) (DoLet false false (PVar "inputs") (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs")) (DoLet false false (PRec "GraphScope" ((rf "walk" None) (rf "ownership" (PTuple (PVar "flat") (PVar "owned")))) false) (EVar "scope")) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (ELam ((PVar "d")) (EApp (EVar "drive") (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flat")) (EVar "owned")) ((fa "diSibling" (EFieldAccess (EVar "walk") "rwSibling"))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EFieldAccess (EVar "walk") "rwTrusted")) (fa "fiClasses" (EFieldAccess (EVar "walk") "rwClasses")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "inputs") "pnCoreSrc")) (fa "fiPolicy" (EApp (EApp (EApp (EVar "DriveUnblockedOf") (EApp (EApp (EVar "chainKeyOf") (EVar "path")) (EVar "roots"))) (EVar "NoSteps")) (EVar "written"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "inputs")) (EVar "path")) (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "checkDriveOf") (EVar "owned")) (EVar "mods")) (EVar "written")) (EFieldAccess (EVar "front") "foReport")) (EFieldAccess (EVar "front") "foOutputs")))) (EFieldAccess (EVar "front") "foDriven"))) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EApp (EApp (EVar "unlessRefused") (EFieldAccess (EVar "front") "foDriven")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EVar "judged"))))))
(DTypeSig false "examplesResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram")))))))))
(DFunDef false "examplesResolved" ((PVar "walk") (PVar "written") (PVar "roots") (PVar "examples")) (EBlock (DoLet false false (PTuple (PVar "entryId") (PVar "entryDecls")) (EApp (EVar "entryOf") (EVar "written"))) (DoExpr (EApp (EApp (EApp (EVar "examplesJudged") (EVar "roots")) (EApp (EApp (EApp (EVar "doctestBatch") (EVar "entryId")) (EVar "entryDecls")) (EVar "examples"))) (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written"))))))
(DTypeSig false "entryOf" (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "entryOf" ((PVar "resolved")) (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EListLit))) (EApp (EVar "last") (EApp (EVar "resolvedModules") (EVar "resolved")))))
(DTypeSig false "injectedResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "injectedResolved" (PWild (PVar "written") (PList)) (EVar "written"))
(DFunDef false "injectedResolved" ((PVar "walk") (PVar "written") (PVar "synthDecls")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedModules") (EVar "written"))) (arm (PCons (PTuple PWild (PVar "entryDecls")) PWild) () (EApp (EApp (EApp (EVar "resolveLastAgain") (EVar "walk")) (EVar "written")) (EBinOp "++" (EVar "entryDecls") (EVar "synthDecls")))) (arm (PList) () (EVar "written"))))
(DTypeSig true "singleExamplesResolved" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))
(DFunDef false "singleExamplesResolved" ((PVar "prelude") (PVar "target") (PVar "examples")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "batch") (EApp (EApp (EApp (EVar "doctestBatch") (EFieldAccess (EVar "target") "moduleId")) (EFieldAccess (EVar "target") "decls")) (EVar "examples"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "walk") (ERecordUpdate (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) ((fa "rwAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "rwClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass")))))) (DoExpr (EApp (EApp (EApp (EVar "examplesJudged") (EFieldAccess (EVar "target") "roots")) (EVar "batch")) (ELam ((PVar "synthDecls")) (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EFieldAccess (EVar "target") "moduleId")) (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EVar "synthDecls"))))))))
(DTypeSig false "examplesJudged" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DoctestBatch") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "ResolvedProgram"))) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))
(DFunDef false "examplesJudged" ((PVar "roots") (PVar "batch") (PVar "resolve")) (EMatch (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")) (arm (PList) () (ETuple (EVar "batch") (EVar "None"))) (arm (PVar "synthDecls") () (EBlock (DoLet false false (PVar "resolved") (EApp (EVar "resolve") (EVar "synthDecls"))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EVar "entryResErrors") (EVar "resolved")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EVar "withLineErrors") (EApp (EApp (EVar "resErrorLines") (EFieldAccess (EVar "batch") "examples")) (EVar "errors"))) (EFieldAccess (EVar "batch") "examples")) (EFieldAccess (EVar "batch") "bindings"))) (DoLet false false (PVar "whole") (EBinOp "==" (EApp (EApp (EVar "map") (EVar "isOk")) (EVar "judged")) (EApp (EApp (EVar "map") (EVar "isOk")) (EFieldAccess (EVar "batch") "bindings")))) (DoExpr (ETuple (ERecordUpdate (EVar "batch") ((fa "bindings" (EVar "judged")))) (EIf (EVar "whole") (EApp (EVar "Some") (EVar "resolved")) (EVar "None"))))))))
(DTypeSig false "entryResErrors" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "entryResErrors" ((PVar "resolved")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedErrorsByModule") (EVar "resolved"))) (arm (PCons (PTuple PWild (PVar "errs")) PWild) () (EVar "errs")) (arm (PList) () (EListLit))))
(DTypeSig false "resErrorLines" (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "resErrorLines" ((PVar "examples") (PVar "errs")) (EBlock (DoLet false false (PVar "located") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EListLit (ETuple (EVar "line") (EApp (EVar "resErrorText") (EVar "e"))))) (arm (PCon "None") () (EListLit))))) (EVar "errs"))) (DoLet false false (PVar "unlocated") (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "ex")) (ETuple (EApp (EVar "exampleLine") (EVar "ex")) (EApp (EVar "resErrorText") (EVar "e"))))) (EVar "examples")))))) (EVar "errs"))) (DoExpr (EApp (EVar "firstMessagePerLine") (EBinOp "++" (EVar "located") (EVar "unlocated"))))))
(DTypeSig false "resErrorText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorText" ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error: ")) (EApp (EVar "$core.display") (EApp (EVar "resDiagText") (EVar "e")))) (ELit (LString ""))))
(DData Private "GraphScope" () ((variant "GraphScope" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "ownership" (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "elaborateFor" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Prepared")))))))))))
(DFunDef false "elaborateFor" ((PVar "request") (PVar "scope") (PVar "sources") (PVar "mods") (PVar "written") (PVar "synthDecls") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "prelude") (EFieldAccess (EVar "request") "prelude")) (DoLet false false (PVar "rawModules") (EApp (EVar "desugaredModPairs") (EVar "mods"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesWithExamples")) (EBlock (DoLet false false (PVar "drive") (EApp (EApp (EApp (EVar "recordingTestDrive") (EVar "request")) (EVar "scope")) (EVar "mods"))) (DoLet false false (PVar "verbatim") (EApp (EVar "drive") (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawModules")))) (DoLet false false (PVar "injected") (ELam (PWild) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "injected"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "forceInjected") (EVar "prelude")) (EVar "scope")) (EVar "drive")) (EVar "mods")) (EVar "synthDecls")) (EVar "written")) (EVar "injectedProgram")))))) (DoExpr (EApp (EApp (EVar "map") (ELam (PWild) (EVar "injected"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "request")) (EVar "scope")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "verbatim"))))) (EBlock (DoLet false false (PVar "recorded") (EBinOp "&&" (EApp (EVar "hasProps") (EFieldAccess (EFieldAccess (EVar "request") "target") "decls")) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EApp (EVar "declaresArbitrary") (EApp (EVar "snd") (EVar "m"))))) (EVar "rawModules")))) (DoLet false false (PVar "drive") (EIf (EVar "recorded") (EApp (EApp (EApp (EApp (EVar "recordingTestDrive") (EVar "request")) (EVar "scope")) (EVar "mods")) (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawModules"))) (EApp (EApp (EApp (EVar "oneShotElab") (EVar "request")) (EVar "scope")) (EVar "mods")))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EApp (EVar "gatedTrees") (EVar "prelude")) (EVar "scope")) (EVar "drive")) (EVar "rawModules")) (EVar "written"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "elaborated")) (EApp (EVar "preparedPair") (EApp (EApp (EApp (EVar "option") (EVar "unelaboratedTrees")) (ELam ((PVar "e")) (EApp (EVar "Ok") (EApp (EVar "trees") (EVar "e"))))) (EVar "elaborated"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "request")) (EVar "scope")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "drive")))))))))
(DTypeSig false "oneShotElab" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "oneShotElab" ((PVar "request") (PVar "scope") (PVar "mods") (PVar "resolved")) (EBlock (DoLet false false (PVar "coreDecls") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "decls") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PVar "valueMain") (EApp (EApp (EVar "valueMainCandidate") (EVar "coreDecls")) (EVar "decls"))) (DoLet false false (PVar "inputs") (EApp (EApp (EVar "judgedInputs") (EApp (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "scope") "ownership")) (EFieldAccess (EFieldAccess (EVar "scope") "walk") "rwSibling")) (EVar "coreDecls"))) (EVar "decls"))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "scope")) (EVar "mods")) (EVar "resolved"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "savedTreeKeys") (EApp (EVar "omKeys") (EVar "seeded"))) (EVar "mods")) (EVar "resolved")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "inputs")) (EVar "valueMain")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved")))))))
(DTypeSig false "seedTestTrees" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String"))))))))
(DFunDef false "seedTestTrees" ((PVar "request") (PVar "scope") (PVar "mods") (PVar "resolved")) (EMatch (EApp (EVar "shippedTrees") (EVar "request")) (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "inputs")) () (EApp (EApp (EApp (EApp (EApp (EVar "seedStdlibTreeFiles") (EVar "failWith")) (EVar "inputs")) (EApp (EVar "snd") (EFieldAccess (EVar "scope") "ownership"))) (EVar "mods")) (EApp (EVar "resolvedModules") (EVar "resolved"))))))
(DTypeSig false "treesOfElab" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ElabResult") (TyCon "ProgramTrees"))))))
(DFunDef false "treesOfElab" ((PVar "prelude") (PVar "scope") (PVar "rawModules") (PVar "elaborated")) (EBlock (DoLet false false (PVar "sibling") (EFieldAccess (EFieldAccess (EVar "scope") "walk") "rwSibling")) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EFieldAccess (EVar "prelude") "coreDecls")) (fa "modules" (EVar "rawModules")) (fa "ownership" (EFieldAccess (EVar "scope") "ownership"))))) (DoLet false false (PTuple (PVar "core") (PVar "modules")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EVar "sibling")) (ETuple (EFieldAccess (EVar "elaborated") "erCore") (EFieldAccess (EVar "elaborated") "erModules")))) (DoLet false false (PVar "facts") (EApp (EApp (EVar "withSibling") (EVar "sibling")) (EApp (EVar "factsOfElab") (EVar "elaborated")))) (DoLet false false (PVar "helperDrive") (EApp (EVar "wholeHelperDrive") (EVar "written"))) (DoExpr (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")) (fa "helperDrive" (EVar "helperDrive")))))))
(DTypeSig false "gatedTrees" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "GraphScope") (TyFun (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "ElabResult") (TyCon "ProgramTrees"))))))))
(DFunDef false "gatedTrees" ((PVar "prelude") (PVar "scope") (PVar "drive") (PVar "rawModules") (PVar "written") (PVar "elaborated")) (ELetGroup ((lgb "gated" (clause (PWild) (ERecordCreate "HelperDrive" ((fa "own" (ELam (PWild) (EApp (EVar "elabErrors") (EVar "elaborated")))) (fa "bridged" (ELam ((PVar "decls")) (EBlock (DoLet false false (PTuple (PVar "elab") PWild PWild) (EApp (EVar "drive") (EApp (EApp (EApp (EVar "injectedResolved") (EFieldAccess (EVar "scope") "walk")) (EVar "written")) (EVar "decls")))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "scope")) (EApp (EApp (EVar "injectIntoLast") (EVar "decls")) (EVar "rawModules"))) (EVar "elab"))) (DoExpr (ETuple (ERecordUpdate (EVar "trees") ((fa "helperDrive" (EApp (EVar "gated") (ELit LUnit))))) (EApp (EVar "elabErrors") (EVar "elab")))))))))))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "scope")) (EVar "rawModules")) (EVar "elaborated"))) (DoExpr (ERecordUpdate (EVar "trees") ((fa "helperDrive" (EApp (EVar "gated") (ELit LUnit)))))))))
(DTypeSig false "elabErrors" (TyFun (TyCon "ElabResult") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))
(DFunDef false "elabErrors" ((PVar "elab")) (EBinOp "++" (EFieldAccess (EVar "elab") "erResidual") (EApp (EApp (EVar "perModuleErrors") (EFieldAccess (EVar "elab") "erPerModule")) (EListLit))))
(DTypeSig false "unelaboratedTrees" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))
(DFunDef false "unelaboratedTrees" () (EApp (EVar "Err") (ELit (LString "medaka test: internal error: a graph resolve rejected has no elaborated trees"))))
(DTypeAlias false "TestTreeDrive" () (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DTypeSig false "recordingTestDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "TestTreeDrive")))))
(DFunDef false "recordingTestDrive" ((PVar "request") (PVar "scope") (PVar "mods")) (EBlock (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EFieldAccess (EVar "request") "target") "path")) (EFieldAccess (EFieldAccess (EVar "request") "target") "roots"))) (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PVar "keys") (EMatch (EFieldAccess (EVar "held") "value") (arm (PCon "Some" (PVar "before")) () (EVar "before")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "scope")) (EVar "mods")) (EVar "resolved"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "RecordingWithTrees") (EFieldAccess (EApp (EVar "graphIdOf") (EVar "mods")) "giSteps")) (EVar "seeded"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "held")) (EApp (EVar "Some") (EVar "first")))) (DoExpr (EVar "first")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EApp (EApp (EVar "judgedInputs") (EApp (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "scope") "ownership")) (EFieldAccess (EFieldAccess (EVar "scope") "walk") "rwSibling")) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EApp (EVar "resolvedModules") (EVar "resolved")))) (EVar "valueMain")) (EVar "chainKey")) (EVar "keys")) (EVar "resolved"))))))))
(DTypeSig false "preparedPair" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyCon "Prepared")))
(DFunDef false "preparedPair" ((PVar "pair")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EVar "omEmpty"))) (DoExpr (EVar "pair")))))
(DTypeSig true "injectedExampleDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "injectedExampleDiags" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "exampleDiagLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "exampleDiagLines" ((PVar "perMod")) (EMatch (EApp (EVar "reverseL") (EVar "perMod")) (arm (PCons (PTuple PWild (PTuple (PVar "errs") PWild)) PWild) () (EApp (EVar "firstMessagePerLine") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "TcDiag" PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (PVar "msg") PWild PWild PWild) () (EListLit (ETuple (EVar "line") (EVar "msg")))) (arm PWild () (EListLit))))) (EApp (EApp (EVar "flatMap") (EVar "eachReport")) (EVar "errs"))))) (arm (PList) () (EVar "omEmpty"))))
(DTypeSig false "firstMessagePerLine" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "firstMessagePerLine" ((PVar "lineMsgs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "line") (PVar "msg"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "line"))) (EVar "msg")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "lineMsgs")))
(DTypeSig false "forceInjected" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "GraphScope") (TyFun (TyCon "TestTreeDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))))))))
(DFunDef false "forceInjected" ((PVar "prelude") (PVar "scope") (PVar "drive") (PVar "mods") (PVar "synthDecls") (PVar "written") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "injected") (EApp (EApp (EVar "injectIntoLast") (EVar "synthDecls")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PVar "resolved") (EMatch (EVar "injectedProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "injectedResolved") (EFieldAccess (EVar "scope") "walk")) (EVar "written")) (EVar "synthDecls"))))) (DoLet false false (PTuple (PVar "elab") PWild PWild) (EApp (EApp (EVar "drive") (EVar "False")) (EVar "resolved"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EApp (EVar "exampleDiagLines") (EFieldAccess (EVar "elab") "erPerModule")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "scope")) (EVar "injected")) (EVar "elab"))))))
(DTypeSig true "phaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyFun (TyCon "Prepared") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))))
(DFunDef false "phaseTrees" ((PVar "engines") (PVar "target") (PVar "prepared")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "unreadTrees") (EApp (EVar "prepared") (ELit LUnit))))
(DTypeSig false "treesUnread" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "treesUnread" ((PVar "engines") (PVar "userDecls")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EVar "engines"))) (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls")))))
(DTypeSig true "unreadTrees" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))
(DFunDef false "unreadTrees" () (EApp (EVar "Err") (ELit (LString "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"))))
(DTypeSig true "prepareSingle" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "ProgramTrees")))))
(DFunDef false "prepareSingle" ((PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EVar "singleRootScope") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EVar "livePrelude")) (fa "modules" (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "decls")))) (fa "ownership" (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target")))))) (DoLet false false (PTuple (PVar "trees") (PVar "diags")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EVar "helperElaboration") (EVar "written")) (EListLit))))) (DoExpr (ERecordUpdate (EVar "trees") ((fa "helperDrive" (ERecordUpdate (EFieldAccess (EVar "trees") "helperDrive") ((fa "own" (ELam (PWild) (EVar "diags")))))))))))
(DTypeSig true "singlePhaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))))))))
(DFunDef false "singlePhaseTrees" ((PVar "engines") (PVar "prelude") (PVar "target") (PVar "held")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "unreadTrees") (EMatch (EVar "held") (arm (PCon "Some" (PVar "trees")) () (EApp (EVar "Ok") (EVar "trees"))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EVar "prepareSingle") (EVar "prelude")) (EVar "target")))))))
(DTypeSig false "elaborateModulesMangled" (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "elaborateModulesMangled" ((PVar "ownership") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "facts") (PVar "diags") PWild PWild) (EApp (EApp (EApp (EVar "elaborateModulesMangledReport") (EVar "ownership")) (EVar "False")) (EVar "resolved"))) (DoExpr (ETuple (EVar "trees") (EVar "facts") (EVar "diags")))))
(DTypeSig false "elaborateModulesMangledReport" (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "elaborateModulesMangledReport" ((PVar "ownership") (PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "elab") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EApp (EApp (EVar "judgedInputs") (EApp (EApp (EApp (EVar "testDriveInputs") (EVar "ownership")) (EListLit)) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EApp (EVar "resolvedModules") (EVar "resolved")))) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (DoExpr (EMatch (EVar "elab") (arm (PRec "ElabResult" ((rf "erCore" (PVar "coreE")) (rf "erModules" (PVar "modulesE")) (rf "erPerModule" (PVar "perModule")) (rf "erResidual" (PVar "residual"))) true) () (ETuple (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EVar "coreE") (EVar "modulesE"))) (EApp (EVar "factsOfElab") (EVar "elab")) (EBinOp "++" (EVar "residual") (EApp (EApp (EVar "perModuleErrors") (EVar "perModule")) (EListLit))) (EVar "report") (EVar "outputs")))))))
(DTypeSig true "elaboratedRootProps" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "elaboratedRootProps" ((PVar "modules") (PVar "userDecls")) (EApp (EApp (EVar "optionOr") (EVar "userDecls")) (EApp (EVar "lastModule") (EVar "modules"))))
(DTypeSig false "lastModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "lastModule" ((PList)) (EVar "None"))
(DFunDef false "lastModule" ((PList (PTuple PWild (PVar "decls")))) (EApp (EVar "Some") (EVar "decls")))
(DFunDef false "lastModule" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastModule") (EVar "rest")))
(DTypeSig true "helperElaboration" (TyFun (TyCon "WrittenProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "helperElaboration" ((PVar "program") (PVar "decls")) (EBlock (DoLet false false (PVar "written") (ERecordUpdate (EVar "program") ((fa "modules" (EApp (EApp (EVar "injectIntoLast") (EVar "decls")) (EFieldAccess (EVar "program") "modules")))))) (DoLet false false (PTuple (PTuple (PVar "core") (PVar "modules")) (PVar "facts") (PVar "diags")) (EApp (EApp (EVar "elaborateModulesMangled") (EFieldAccess (EVar "written") "ownership")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "written") "runtime")) (EFieldAccess (EVar "written") "core"))) (EFieldAccess (EVar "written") "modules")))) (DoLet false false (PVar "helperDrive") (EApp (EVar "wholeHelperDrive") (EVar "program"))) (DoExpr (ETuple (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")) (fa "helperDrive" (EVar "helperDrive")))) (EVar "diags")))))
(DTypeSig false "wholeHelperDrive" (TyFun (TyCon "WrittenProgram") (TyCon "HelperDrive")))
(DFunDef false "wholeHelperDrive" ((PVar "program")) (ERecordCreate "HelperDrive" ((fa "own" (ELam (PWild) (EApp (EVar "helperElabDiags") (EVar "program")))) (fa "bridged" (ELam ((PVar "decls")) (EApp (EApp (EVar "helperElaboration") (EVar "program")) (EVar "decls")))))))
(DTypeSig true "helperElabDiags" (TyFun (TyCon "WrittenProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))
(DFunDef false "helperElabDiags" ((PVar "program")) (EBlock (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "program") "ownership")) (EListLit)) (EFieldAccess (EVar "program") "core"))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "program") "runtime")) (EFieldAccess (EVar "program") "core"))) (EFieldAccess (EVar "program") "modules")))) (DoExpr (EBinOp "++" (EFieldAccess (EVar "elab") "erResidual") (EApp (EApp (EVar "perModuleErrors") (EFieldAccess (EVar "elab") "erPerModule")) (EListLit))))))
(DTypeSig false "perModuleErrors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "perModuleErrors" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "perModuleErrors" ((PCons (PTuple (PVar "mid") (PTuple (PVar "errors") PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "perModuleErrors") (EVar "rest")) (EApp (EApp (EApp (EVar "prependTcRows") (EVar "mid")) (EVar "errors")) (EVar "acc"))))
(DTypeSig false "prependTcRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "prependTcRows" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependTcRows" ((PVar "mid") (PCons (PVar "diag") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "prependTcRows") (EVar "mid")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "mid") (EVar "diag")) (EVar "acc"))))
(DData Public "EngineRows" () ((variant "EngineRows" (ConNamed (field "merged" (TyApp (TyCon "Option") (TyCon "NativeArmResults"))) (field "worker" (TyCon "EvalWorkerRows"))))) ())
(DTypeSig true "perfRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))))
(DFunDef false "perfRow" ((PVar "label") (PVar "ops") (PVar "work")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EApp (EVar "perfEnabled") (ELit LUnit))) (EVar "label")) (EBinOp "-" (EApp (EVar "now") (ELit LUnit)) (EVar "t0"))) (EVar "ops"))) (DoExpr (EVar "result"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true) (mem "SiblingPair" false) (mem "injectIntoLast" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "targetRaw" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" false) (mem "resErrorLoc" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "openWalk" false) (mem "resolveFile" false) (mem "ResolveWalk" false) (mem "resolveGraph" false) (mem "resolveLastAgain" false) (mem "resolvedCore" false) (mem "resolvedErrorsByModule" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "ownClasses" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "JudgedLoad" true) (mem "entryFileOf" false) (mem "loadProgramFilesLocatedCachedSourcesJudgedE" false) (mem "stdlibOwnership" false) (mem "fileOwnership" false) (mem "dropPathTriple" false) (mem "modIdToPath" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "loadPreludeElab" false) (mem "treesLoaded" false) (mem "seedStdlibTreeFiles" false) (mem "shippedModuleParser" false) (mem "withHeldPrelude" false) (mem "FileVerdict" false) (mem "SideFile" true) (mem "PreludeInputs" true) (mem "staleLine" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true) (mem "driveInputsFor" false) (mem "elaborateModules" false) (mem "elaborateModulesChainReport" false) (mem "elaborateModulesWithReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" false) (mem "DriveOutputs" false) (mem "ElabResult" true) (mem "StepKeys" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false) (mem "eachReport" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "valueMainCandidate" false))))
(DUse false (UseGroup ("driver" "module_store") ((mem "checkStoreOfEnv" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisionsPair" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false) (mem "factsOfElab" false) (mem "withSibling" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "modulePathMap" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "Engine" false) (mem "DoctestBatch" false) (mem "doctestBatch" false) (mem "buildSynthDecls" false) (mem "withLineErrors" false) (mem "exampleLine" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "testsHeldByGroup" false))))
(DUse false (UseGroup ("tools" "test_record") ((mem "noteTestSources" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "declaresArbitrary" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRows" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "frontEnd" false) (mem "FrontInput" true) (mem "FrontDriveIn" false) (mem "FrontPolicy" true) (mem "FrontProgram" true) (mem "FrontNaming" true) (mem "ChainSteps" true) (mem "siblingPairsOf" false) (mem "chainKeyOf" false) (mem "graphIdOf" false) (mem "savedTreeKeys" false) (mem "desugaredModPairs" false) (mem "diagIsError" false) (mem "guardedFrontWalk" false) (mem "checkDriveOf" false) (mem "judgedInputs" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrors" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "resDiagText" false))))
(DUse false (UseGroup ("support" "util") ((mem "isNonEmptyL" false) (mem "preludeModuleId" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "failWith" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true) (mem "diagnosticGate" false) (mem "graphTrust" false) (mem "loadFailure" false) (mem "resolveGate" false) (mem "targetTrust" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false) (mem "hasInterpEngine" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "withTargetRefusal" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "nativeRawTests" false))))
(DData Public "WrittenProgram" () ((variant "WrittenProgram" (ConNamed (field "runtime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "ownership" (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "ProgramTrees" () ((variant "ProgramTrees" (ConNamed (field "written" (TyCon "WrittenProgram")) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "facts" (TyCon "ProgramFacts")) (field "helperDrive" (TyCon "HelperDrive"))))) ())
(DData Public "HelperDrive" () ((variant "HelperDrive" (ConNamed (field "own" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))) (field "bridged" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))))) ())
(DData Public "TestPrelude" () ((variant "TestPrelude" (ConNamed (field "inputs" (TyCon "PreludeInputs")) (field "runtimeDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "coreDecls" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig true "testPrelude" (TyFun (TyCon "PreludeInputs") (TyCon "TestPrelude")))
(DFunDef false "testPrelude" ((PVar "inputs")) (EBlock (DoLet false false (PVar "runtimeDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnRuntimeSrc"))) (DoLet false false (PVar "coreDecls") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "inputs") "pnCoreSrc"))) (DoExpr (ERecordCreate "TestPrelude" ((fa "inputs" (EVar "inputs")) (fa "runtimeDecls" (EVar "runtimeDecls")) (fa "coreDecls" (EVar "coreDecls")))))))
(DTypeSig true "holdTestPrelude" (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "holdTestPrelude" ((PVar "report") (PVar "inputs")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "inputs"))) (DoLet false false (PVar "first") (EApp (EVar "not") (EApp (EVar "treesLoaded") (ELit LUnit)))) (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeElab") (EVar "inputs"))) (DoExpr (EIf (EBinOp "&&" (EVar "report") (EVar "first")) (EBlock (DoExpr (EApp (EVar "reportTestTrees") (EVar "verdict"))) (DoExpr (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "inputs")))))) (ELit LUnit)))))
(DTypeSig false "reportTestTrees" (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestTrees" ((PVar "verdict")) (EApp (EVar "reportTestLine") (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EVar "verdict"))))
(DTypeSig false "reportTestLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportTestLine" () (EApp (EApp (EVar "reportStaleLine") (EVar "failWith")) (EVar "None")))
(DTypeSig true "testDriveInputs" (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DriveInputs")))))
(DFunDef false "testDriveInputs" ((PTuple (PVar "flat") (PVar "owned")) (PVar "sibling") (PVar "coreDecls")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "withHeldPrelude") (EVar "coreDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EDictApp "flat")) (EVar "owned")))) (DoExpr (ERecordUpdate (EVar "held") ((fa "diSibling" (EVar "sibling")))))))
(DTypeSig true "singleOwnership" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "singleOwnership" ((PVar "prelude") (PVar "target")) (EApp (EApp (EApp (EVar "fileOwnership") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "moduleId")))
(DTypeSig true "livePreludeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "TestTarget") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "livePreludeOf" ((PVar "coreDecls") (PVar "target")) (EIf (EBinOp "==" (EFieldAccess (EVar "target") "moduleId") (EVar "preludeModuleId")) (EListLit) (EVar "coreDecls")))
(DTypeSig true "resolveSingle" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram"))))))
(DFunDef false "resolveSingle" ((PVar "runtimeDecls") (PVar "livePrelude") (PVar "rootId") (PVar "decls")) (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "livePrelude"))) (EVar "rootId")) (EVar "decls")))
(DTypeSig false "singleRootScope" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "singleRootScope" ((PVar "coreDecls") (PVar "target")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EListLit (ETuple (EFieldAccess (EVar "target") "moduleId") (EFieldAccess (EVar "target") "path"))))) (DoExpr (ETuple (EApp (EApp (EVar "livePreludeOf") (EVar "coreDecls")) (EVar "target")) (EFieldAccess (EVar "target") "moduleId")))))
(DTypeSig false "frontUserDecls" (TyFun (TyCon "FrontDriveIn") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "frontUserDecls" ((PVar "d") (PVar "fallback")) (EMatch (EApp (EVar "resolvedModules") (EFieldAccess (EVar "d") "fdResolved")) (arm (PCons (PTuple PWild (PVar "decls")) PWild) () (EVar "decls")) (arm (PList) () (EVar "fallback"))))
(DTypeSig true "singleFileGate" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ProgramTrees")))))))
(DFunDef false "singleFileGate" ((PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "rootId") (EFieldAccess (EVar "target") "moduleId")) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EFieldAccess (EVar "target") "roots"))) (ELam ((PVar "d")) (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EVar "singlePairDrive") (EVar "prelude")) (ERecordUpdate (EVar "target") ((fa "decls" (EApp (EApp (EVar "frontUserDecls") (EVar "d")) (EFieldAccess (EVar "target") "decls")))))) (EFieldAccess (EVar "d") "fdResolved"))) (DoExpr (ETuple (ETuple (EVar "trees") (EApp (EApp (EApp (EApp (EApp (EVar "checkDriveOf") (EApp (EVar "omKeys") (EFieldAccess (EFieldAccess (EVar "d") "fdInputs") "diStdlibOwned"))) (EListLit)) (EFieldAccess (EVar "d") "fdResolved")) (EVar "report")) (EVar "outputs"))) (EVar "report") (EVar "outputs")))))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EVar "testDriveInputs") (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target"))) (EListLit)) (EFieldAccess (EVar "prelude") "coreDecls"))) (fa "fiAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "fiTrusted" (EListLit)) (fa "fiClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass"))) (fa "fiRuntimeSrc" (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnCoreSrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontNamedFile") (ERecordCreate "FrontNaming" ((fa "fnDriveName" (EVar "rootId")) (fa "fnStampedUnder" (ELit (LString "")))))) (ETuple (ELit (LString "")) (ELit (LString "")) (EApp (EVar "targetRaw") (EFieldAccess (EVar "target") "source"))))))))))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EFieldAccess (EVar "prelude") "inputs")) (EFieldAccess (EVar "target") "path")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "front") "foDriven"))) (EFieldAccess (EVar "front") "foDiags"))) (DoLet false false (PVar "diags") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "judged"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "entryFileOf") (EFieldAccess (EVar "target") "roots")) (EFieldAccess (EVar "target") "path"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "file") (EFieldAccess (EVar "target") "source") (EVar "diags"))))))) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "front") "foDriven")))))))
(DTypeSig false "singlePairDrive" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ProgramTrees") (TyCon "TcReport") (TyCon "DriveOutputs")))))))
(DFunDef false "singlePairDrive" ((PVar "prelude") (PVar "target") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EVar "singleRootScope") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "rawM") (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "decls")))) (DoLet false false (PVar "driven") (EIf (EBinOp "==" (EVar "rootId") (EVar "preludeModuleId")) (EApp (EApp (EApp (EApp (EVar "resolveSingle") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) (EVar "rootId")) (EFieldAccess (EVar "target") "decls")) (EVar "resolved"))) (DoLet false false (PVar "ownership") (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target"))) (DoLet false false (PTuple (PTuple (PVar "core") (PVar "modules")) (PVar "facts") PWild (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EVar "elaborateModulesMangledReport") (EVar "ownership")) (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawM"))) (EVar "driven"))) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EVar "livePrelude")) (fa "modules" (EVar "rawM")) (fa "ownership" (EVar "ownership"))))) (DoLet false false (PVar "helperDrive") (EApp (EVar "wholeHelperDrive") (EVar "written"))) (DoExpr (ETuple (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")) (fa "helperDrive" (EVar "helperDrive")))) (EVar "report") (EVar "outputs")))))
(DData Public "MultiRequest" () ((variant "MultiRequest" (ConNamed (field "prelude" (TyCon "TestPrelude")) (field "target" (TyCon "TestTarget")) (field "treeUse" (TyCon "TreeUse")) (field "examples" (TyApp (TyCon "List") (TyCon "Example"))) (field "stdlibTrees" (TyCon "StdlibTrees")) (field "held" (TyCon "Bool"))))) ())
(DData Public "TreeUse" () ((variant "TreesUnread" (ConPos)) (variant "TreesAsWritten" (ConPos)) (variant "TreesWithExamples" (ConPos))) ())
(DImpl true "Eq" ((TyCon "TreeUse")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TreesUnread") (PCon "TreesUnread")) () (EVar "True")) (arm (PTuple (PCon "TreesAsWritten") (PCon "TreesAsWritten")) () (EVar "True")) (arm (PTuple (PCon "TreesWithExamples") (PCon "TreesWithExamples")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "treeUseOf" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyCon "TreeUse"))))
(DFunDef false "treeUseOf" ((PVar "engines") (PVar "target")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "TreesUnread") (EVar "TreesAsWritten")))
(DData Public "StdlibTrees" () ((variant "FromShippedFiles" (ConPos)) (variant "FromSource" (ConPos))) ())
(DTypeSig false "shippedTrees" (TyFun (TyCon "MultiRequest") (TyApp (TyCon "Option") (TyCon "PreludeInputs"))))
(DFunDef false "shippedTrees" ((PVar "request")) (EMatch (EFieldAccess (EVar "request") "stdlibTrees") (arm (PCon "FromShippedFiles") () (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs"))) (arm (PCon "FromSource") () (EVar "None"))))
(DTypeSig true "heldByGroup" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "heldByGroup" ((PVar "options") (PVar "target")) (EMatch (ETuple (EFieldAccess (EVar "options") "engines") (EFieldAccess (EVar "options") "filter")) (arm (PTuple (PList (PVar "engine")) (PCon "None")) () (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "Some" (PVar "backend")) () (EBinOp "&&" (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EApp (EApp (EApp (EApp (EVar "testsHeldByGroup") (EVar "backend")) (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EApp (EVar "nativeRawTests") (EFieldAccess (EVar "target") "source"))))) (arm (PCon "None") () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeAlias false "Prepared" () (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))
(DTypeSig true "prepareMulti" (TyFun (TyCon "MultiRequest") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyTuple (TyCon "Prepared") (TyCon "DoctestBatch"))))))
(DFunDef false "prepareMulti" ((PVar "request")) (EBlock (DoLet false false (PRec "TestTarget" ((rf "path" None) (rf "roots" None)) true) (EFieldAccess (EVar "request") "target")) (DoLet false false (PRec "PreludeInputs" ((rf "pnStdlibDir" (PVar "stdlibDir")) (rf "pnRuntimeSrc" None) (rf "pnCoreSrc" None)) true) (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs")) (DoLet false false (PVar "load") (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-load"))) (EVar "path")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (EApp (EApp (EVar "shippedModuleParser") (ELam ((PVar "msg")) (EApp (EVar "reportTestLine") (EApp (EVar "Some") (EVar "msg"))))) (EApp (EVar "shippedTrees") (EVar "request")))) (EApp (EVar "Ref") (EVar "omEmpty"))) (ELam (PWild) (EVar "None"))) (EVar "path")) (EVar "roots"))))) (DoExpr (EApp (EVar "noteTestSources") (EFieldAccess (EVar "load") "jlSources"))) (DoExpr (EMatch (EFieldAccess (EVar "load") "jlResult") (arm (PCon "Err" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "loadFailure") (EVar "stdlibDir")) (EVar "path")) (EVar "le")))) (arm (PCon "Ok" (PTuple (PVar "mods") PWild)) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods")))) (DoLet false false (PVar "sibling") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "graphTrust") (EVar "path")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFrontWalk") (EVar "False")) (EVar "trusted")) (EVar "classes")) (EVar "sibling")) (EVar "pnRuntimeSrc")) (EVar "pnCoreSrc"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "resolveGraph") (EVar "walk")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PTuple (PVar "batch") (PVar "injectedProgram")) (EApp (EApp (EApp (EApp (EVar "examplesResolved") (EVar "walk")) (EVar "written")) (EVar "roots")) (EFieldAccess (EVar "request") "examples"))) (DoLet false false (PVar "prepared") (EIf (EBinOp "&&" (EFieldAccess (EVar "request") "held") (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesUnread"))) (EApp (EApp (EVar "unlessRefused") (EApp (EVar "preparedPair") (EVar "unreadTrees"))) (EApp (EApp (EApp (EApp (EVar "resolveGate") (EVar "roots")) (EFieldAccess (EVar "load") "jlSources")) (EVar "mods")) (EVar "written"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesUnread")) (EApp (EVar "checkedClean") (EVar "path"))) (EApp (EVar "Ok") (EApp (EVar "preparedPair") (EVar "unreadTrees"))) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-gate"))) (EIf (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesWithExamples")) (ELit (LString "check")) (ELit (LString "elaborate")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "elaborateFor") (EVar "request")) (ERecordCreate "GraphScope" ((fa "walk" (EVar "walk")) (fa "ownership" (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "path")) (EVar "roots")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods"))))))) (EFieldAccess (EVar "load") "jlSources")) (EVar "mods")) (EVar "written")) (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings"))) (EVar "injectedProgram"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "work")) (ETuple (EVar "work") (EVar "batch")))) (EVar "prepared")))))))))
(DTypeSig false "checkedClean" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "checkedClean" ((PVar "path")) (EMatch (EApp (EVar "checkStoreOfEnv") (ELit LUnit)) (arm (PCon "Ok" (PCon "Some" PWild)) ((GBool (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))))) (EApp (EVar "isOk") (EApp (EApp (EVar "runCommandOk") (EApp (EVar "executablePath") (ELit LUnit))) (EListLit (ELit (LString "check")) (EVar "path"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "unlessRefused" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")))))
(DFunDef false "unlessRefused" (PWild (PCon "Some" (PVar "err"))) (EApp (EVar "Err") (EVar "err")))
(DFunDef false "unlessRefused" ((PVar "value") (PCon "None")) (EApp (EVar "Ok") (EVar "value")))
(DTypeSig false "gatedDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyApp (TyCon "Option") (TyCon "ElabResult")))))))))))
(DFunDef false "gatedDrive" ((PVar "request") (PVar "scope") (PVar "sources") (PVar "mods") (PVar "written") (PVar "drive")) (EBlock (DoLet false false (PRec "TestTarget" ((rf "path" None) (rf "roots" None)) true) (EFieldAccess (EVar "request") "target")) (DoLet false false (PVar "inputs") (EFieldAccess (EFieldAccess (EVar "request") "prelude") "inputs")) (DoLet false false (PRec "GraphScope" ((rf "walk" None) (rf "ownership" (PTuple (PVar "flat") (PVar "owned")))) false) (EVar "scope")) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (ELam ((PVar "d")) (EApp (EVar "drive") (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EDictApp "flat")) (EVar "owned")) ((fa "diSibling" (EFieldAccess (EVar "walk") "rwSibling"))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EFieldAccess (EVar "walk") "rwTrusted")) (fa "fiClasses" (EFieldAccess (EVar "walk") "rwClasses")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "inputs") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "inputs") "pnCoreSrc")) (fa "fiPolicy" (EApp (EApp (EApp (EVar "DriveUnblockedOf") (EApp (EApp (EVar "chainKeyOf") (EVar "path")) (EVar "roots"))) (EVar "NoSteps")) (EVar "written"))) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "mods")) (EApp (EVar "desugaredModPairs") (EVar "mods")))))))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "withTargetRefusal") (EVar "inputs")) (EVar "path")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "checkDriveOf") (EVar "owned")) (EVar "mods")) (EVar "written")) (EFieldAccess (EVar "front") "foReport")) (EFieldAccess (EVar "front") "foOutputs")))) (EFieldAccess (EVar "front") "foDriven"))) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EApp (EApp (EVar "unlessRefused") (EFieldAccess (EVar "front") "foDriven")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EVar "judged"))))))
(DTypeSig false "examplesResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram")))))))))
(DFunDef false "examplesResolved" ((PVar "walk") (PVar "written") (PVar "roots") (PVar "examples")) (EBlock (DoLet false false (PTuple (PVar "entryId") (PVar "entryDecls")) (EApp (EVar "entryOf") (EVar "written"))) (DoExpr (EApp (EApp (EApp (EVar "examplesJudged") (EVar "roots")) (EApp (EApp (EApp (EVar "doctestBatch") (EVar "entryId")) (EVar "entryDecls")) (EVar "examples"))) (EApp (EApp (EVar "injectedResolved") (EVar "walk")) (EVar "written"))))))
(DTypeSig false "entryOf" (TyFun (TyCon "ResolvedProgram") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "entryOf" ((PVar "resolved")) (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EListLit))) (EApp (EVar "last") (EApp (EVar "resolvedModules") (EVar "resolved")))))
(DTypeSig false "injectedResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "injectedResolved" (PWild (PVar "written") (PList)) (EVar "written"))
(DFunDef false "injectedResolved" ((PVar "walk") (PVar "written") (PVar "synthDecls")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedModules") (EVar "written"))) (arm (PCons (PTuple PWild (PVar "entryDecls")) PWild) () (EApp (EApp (EApp (EVar "resolveLastAgain") (EVar "walk")) (EVar "written")) (EBinOp "++" (EVar "entryDecls") (EVar "synthDecls")))) (arm (PList) () (EVar "written"))))
(DTypeSig true "singleExamplesResolved" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))
(DFunDef false "singleExamplesResolved" ((PVar "prelude") (PVar "target") (PVar "examples")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "prelude") "inputs") "pnStdlibDir")) (DoLet false false (PVar "livePrelude") (EApp (EApp (EVar "livePreludeOf") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "batch") (EApp (EApp (EApp (EVar "doctestBatch") (EFieldAccess (EVar "target") "moduleId")) (EFieldAccess (EVar "target") "decls")) (EVar "examples"))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "targetTrust") (EFieldAccess (EVar "target") "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "walk") (ERecordUpdate (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "prelude") "runtimeDecls")) (EVar "livePrelude")) ((fa "rwAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "rwClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass")))))) (DoExpr (EApp (EApp (EApp (EVar "examplesJudged") (EFieldAccess (EVar "target") "roots")) (EVar "batch")) (ELam ((PVar "synthDecls")) (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EFieldAccess (EVar "target") "moduleId")) (EBinOp "++" (EFieldAccess (EVar "target") "decls") (EVar "synthDecls"))))))))
(DTypeSig false "examplesJudged" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DoctestBatch") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "ResolvedProgram"))) (TyEffect ("IO") None (TyTuple (TyCon "DoctestBatch") (TyApp (TyCon "Option") (TyCon "ResolvedProgram"))))))))
(DFunDef false "examplesJudged" ((PVar "roots") (PVar "batch") (PVar "resolve")) (EMatch (EApp (EVar "buildSynthDecls") (EFieldAccess (EVar "batch") "bindings")) (arm (PList) () (ETuple (EVar "batch") (EVar "None"))) (arm (PVar "synthDecls") () (EBlock (DoLet false false (PVar "resolved") (EApp (EVar "resolve") (EVar "synthDecls"))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EVar "entryResErrors") (EVar "resolved")))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EVar "withLineErrors") (EApp (EApp (EVar "resErrorLines") (EFieldAccess (EVar "batch") "examples")) (EVar "errors"))) (EFieldAccess (EVar "batch") "examples")) (EFieldAccess (EVar "batch") "bindings"))) (DoLet false false (PVar "whole") (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "isOk")) (EVar "judged")) (EApp (EApp (EMethodRef "map") (EVar "isOk")) (EFieldAccess (EVar "batch") "bindings")))) (DoExpr (ETuple (ERecordUpdate (EVar "batch") ((fa "bindings" (EVar "judged")))) (EIf (EVar "whole") (EApp (EVar "Some") (EVar "resolved")) (EVar "None"))))))))
(DTypeSig false "entryResErrors" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "entryResErrors" ((PVar "resolved")) (EMatch (EApp (EVar "reverseL") (EApp (EVar "resolvedErrorsByModule") (EVar "resolved"))) (arm (PCons (PTuple PWild (PVar "errs")) PWild) () (EVar "errs")) (arm (PList) () (EListLit))))
(DTypeSig false "resErrorLines" (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "resErrorLines" ((PVar "examples") (PVar "errs")) (EBlock (DoLet false false (PVar "located") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EListLit (ETuple (EVar "line") (EApp (EVar "resErrorText") (EVar "e"))))) (arm (PCon "None") () (EListLit))))) (EVar "errs"))) (DoLet false false (PVar "unlocated") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "ex")) (ETuple (EApp (EVar "exampleLine") (EVar "ex")) (EApp (EVar "resErrorText") (EVar "e"))))) (EVar "examples")))))) (EVar "errs"))) (DoExpr (EApp (EVar "firstMessagePerLine") (EBinOp "++" (EVar "located") (EVar "unlocated"))))))
(DTypeSig false "resErrorText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resErrorText" ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error: ")) (EApp (EVar "$core.display") (EApp (EVar "resDiagText") (EVar "e")))) (ELit (LString ""))))
(DData Private "GraphScope" () ((variant "GraphScope" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "ownership" (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "elaborateFor" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "Prepared")))))))))))
(DFunDef false "elaborateFor" ((PVar "request") (PVar "scope") (PVar "sources") (PVar "mods") (PVar "written") (PVar "synthDecls") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "prelude") (EFieldAccess (EVar "request") "prelude")) (DoLet false false (PVar "rawModules") (EApp (EVar "desugaredModPairs") (EVar "mods"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "request") "treeUse") (EVar "TreesWithExamples")) (EBlock (DoLet false false (PVar "drive") (EApp (EApp (EApp (EVar "recordingTestDrive") (EVar "request")) (EVar "scope")) (EVar "mods"))) (DoLet false false (PVar "verbatim") (EApp (EVar "drive") (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawModules")))) (DoLet false false (PVar "injected") (ELam (PWild) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "injected"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "forceInjected") (EVar "prelude")) (EVar "scope")) (EVar "drive")) (EVar "mods")) (EVar "synthDecls")) (EVar "written")) (EVar "injectedProgram")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "injected"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "request")) (EVar "scope")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "verbatim"))))) (EBlock (DoLet false false (PVar "recorded") (EBinOp "&&" (EApp (EVar "hasProps") (EFieldAccess (EFieldAccess (EVar "request") "target") "decls")) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EApp (EVar "declaresArbitrary") (EApp (EVar "snd") (EVar "m"))))) (EVar "rawModules")))) (DoLet false false (PVar "drive") (EIf (EVar "recorded") (EApp (EApp (EApp (EApp (EVar "recordingTestDrive") (EVar "request")) (EVar "scope")) (EVar "mods")) (EApp (EApp (EVar "valueMainCandidate") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "rawModules"))) (EApp (EApp (EApp (EVar "oneShotElab") (EVar "request")) (EVar "scope")) (EVar "mods")))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EApp (EVar "gatedTrees") (EVar "prelude")) (EVar "scope")) (EVar "drive")) (EVar "rawModules")) (EVar "written"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "elaborated")) (EApp (EVar "preparedPair") (EApp (EApp (EApp (EVar "option") (EVar "unelaboratedTrees")) (ELam ((PVar "e")) (EApp (EVar "Ok") (EApp (EVar "trees") (EVar "e"))))) (EVar "elaborated"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "gatedDrive") (EVar "request")) (EVar "scope")) (EVar "sources")) (EVar "mods")) (EVar "written")) (EVar "drive")))))))))
(DTypeSig false "oneShotElab" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))))
(DFunDef false "oneShotElab" ((PVar "request") (PVar "scope") (PVar "mods") (PVar "resolved")) (EBlock (DoLet false false (PVar "coreDecls") (EApp (EVar "resolvedCore") (EVar "resolved"))) (DoLet false false (PVar "decls") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PVar "valueMain") (EApp (EApp (EVar "valueMainCandidate") (EVar "coreDecls")) (EVar "decls"))) (DoLet false false (PVar "inputs") (EApp (EApp (EVar "judgedInputs") (EApp (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "scope") "ownership")) (EFieldAccess (EFieldAccess (EVar "scope") "walk") "rwSibling")) (EVar "coreDecls"))) (EVar "decls"))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "scope")) (EVar "mods")) (EVar "resolved"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "savedTreeKeys") (EApp (EVar "omKeys") (EVar "seeded"))) (EVar "mods")) (EVar "resolved")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (arm (PCon "Some" (PVar "keys")) () (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "inputs")) (EVar "valueMain")) (ELit (LString ""))) (EVar "keys")) (EVar "resolved")))))))
(DTypeSig false "seedTestTrees" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "String"))))))))
(DFunDef false "seedTestTrees" ((PVar "request") (PVar "scope") (PVar "mods") (PVar "resolved")) (EMatch (EApp (EVar "shippedTrees") (EVar "request")) (arm (PCon "None") () (EVar "omEmpty")) (arm (PCon "Some" (PVar "inputs")) () (EApp (EApp (EApp (EApp (EApp (EVar "seedStdlibTreeFiles") (EVar "failWith")) (EVar "inputs")) (EApp (EVar "snd") (EFieldAccess (EVar "scope") "ownership"))) (EVar "mods")) (EApp (EVar "resolvedModules") (EVar "resolved"))))))
(DTypeSig false "treesOfElab" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ElabResult") (TyCon "ProgramTrees"))))))
(DFunDef false "treesOfElab" ((PVar "prelude") (PVar "scope") (PVar "rawModules") (PVar "elaborated")) (EBlock (DoLet false false (PVar "sibling") (EFieldAccess (EFieldAccess (EVar "scope") "walk") "rwSibling")) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EFieldAccess (EVar "prelude") "coreDecls")) (fa "modules" (EVar "rawModules")) (fa "ownership" (EFieldAccess (EVar "scope") "ownership"))))) (DoLet false false (PTuple (PVar "core") (PVar "modules")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EVar "sibling")) (ETuple (EFieldAccess (EVar "elaborated") "erCore") (EFieldAccess (EVar "elaborated") "erModules")))) (DoLet false false (PVar "facts") (EApp (EApp (EVar "withSibling") (EVar "sibling")) (EApp (EVar "factsOfElab") (EVar "elaborated")))) (DoLet false false (PVar "helperDrive") (EApp (EVar "wholeHelperDrive") (EVar "written"))) (DoExpr (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")) (fa "helperDrive" (EVar "helperDrive")))))))
(DTypeSig false "gatedTrees" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "GraphScope") (TyFun (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "ElabResult") (TyCon "ProgramTrees"))))))))
(DFunDef false "gatedTrees" ((PVar "prelude") (PVar "scope") (PVar "drive") (PVar "rawModules") (PVar "written") (PVar "elaborated")) (ELetGroup ((lgb "gated" (clause (PWild) (ERecordCreate "HelperDrive" ((fa "own" (ELam (PWild) (EApp (EVar "elabErrors") (EVar "elaborated")))) (fa "bridged" (ELam ((PVar "decls")) (EBlock (DoLet false false (PTuple (PVar "elab") PWild PWild) (EApp (EVar "drive") (EApp (EApp (EApp (EVar "injectedResolved") (EFieldAccess (EVar "scope") "walk")) (EVar "written")) (EVar "decls")))) (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "scope")) (EApp (EApp (EVar "injectIntoLast") (EVar "decls")) (EVar "rawModules"))) (EVar "elab"))) (DoExpr (ETuple (ERecordUpdate (EVar "trees") ((fa "helperDrive" (EApp (EVar "gated") (ELit LUnit))))) (EApp (EVar "elabErrors") (EVar "elab")))))))))))) (EBlock (DoLet false false (PVar "trees") (EApp (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "scope")) (EVar "rawModules")) (EVar "elaborated"))) (DoExpr (ERecordUpdate (EVar "trees") ((fa "helperDrive" (EApp (EVar "gated") (ELit LUnit)))))))))
(DTypeSig false "elabErrors" (TyFun (TyCon "ElabResult") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))
(DFunDef false "elabErrors" ((PVar "elab")) (EBinOp "++" (EFieldAccess (EVar "elab") "erResidual") (EApp (EApp (EVar "perModuleErrors") (EFieldAccess (EVar "elab") "erPerModule")) (EListLit))))
(DTypeSig false "unelaboratedTrees" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))
(DFunDef false "unelaboratedTrees" () (EApp (EVar "Err") (ELit (LString "medaka test: internal error: a graph resolve rejected has no elaborated trees"))))
(DTypeAlias false "TestTreeDrive" () (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyTuple (TyCon "ElabResult") (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DTypeSig false "recordingTestDrive" (TyFun (TyCon "MultiRequest") (TyFun (TyCon "GraphScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "TestTreeDrive")))))
(DFunDef false "recordingTestDrive" ((PVar "request") (PVar "scope") (PVar "mods")) (EBlock (DoLet false false (PVar "chainKey") (EApp (EApp (EVar "chainKeyOf") (EFieldAccess (EFieldAccess (EVar "request") "target") "path")) (EFieldAccess (EFieldAccess (EVar "request") "target") "roots"))) (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PVar "keys") (EMatch (EFieldAccess (EVar "held") "value") (arm (PCon "Some" (PVar "before")) () (EVar "before")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "mods")))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EApp (EVar "seedTestTrees") (EVar "request")) (EVar "scope")) (EVar "mods")) (EVar "resolved"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "RecordingWithTrees") (EFieldAccess (EApp (EVar "graphIdOf") (EVar "mods")) "giSteps")) (EVar "seeded"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "held")) (EApp (EVar "Some") (EVar "first")))) (DoExpr (EVar "first")))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EApp (EApp (EVar "judgedInputs") (EApp (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "scope") "ownership")) (EFieldAccess (EFieldAccess (EVar "scope") "walk") "rwSibling")) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EApp (EVar "resolvedModules") (EVar "resolved")))) (EVar "valueMain")) (EVar "chainKey")) (EVar "keys")) (EVar "resolved"))))))))
(DTypeSig false "preparedPair" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyCon "Prepared")))
(DFunDef false "preparedPair" ((PVar "pair")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EVar "omEmpty"))) (DoExpr (EVar "pair")))))
(DTypeSig true "injectedExampleDiags" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "injectedExampleDiags" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "exampleDiagLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "exampleDiagLines" ((PVar "perMod")) (EMatch (EApp (EVar "reverseL") (EVar "perMod")) (arm (PCons (PTuple PWild (PTuple (PVar "errs") PWild)) PWild) () (EApp (EVar "firstMessagePerLine") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "TcDiag" PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (PVar "msg") PWild PWild PWild) () (EListLit (ETuple (EVar "line") (EVar "msg")))) (arm PWild () (EListLit))))) (EApp (EApp (EDictApp "flatMap") (EVar "eachReport")) (EVar "errs"))))) (arm (PList) () (EVar "omEmpty"))))
(DTypeSig false "firstMessagePerLine" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "firstMessagePerLine" ((PVar "lineMsgs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "line") (PVar "msg"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "line"))) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "line"))) (EVar "msg")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "lineMsgs")))
(DTypeSig false "forceInjected" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "GraphScope") (TyFun (TyCon "TestTreeDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "Option") (TyCon "ResolvedProgram")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))))))))
(DFunDef false "forceInjected" ((PVar "prelude") (PVar "scope") (PVar "drive") (PVar "mods") (PVar "synthDecls") (PVar "written") (PVar "injectedProgram")) (EBlock (DoLet false false (PVar "injected") (EApp (EApp (EVar "injectIntoLast") (EVar "synthDecls")) (EApp (EVar "desugaredModPairs") (EVar "mods")))) (DoLet false false (PVar "resolved") (EMatch (EVar "injectedProgram") (arm (PCon "Some" (PVar "program")) () (EVar "program")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "injectedResolved") (EFieldAccess (EVar "scope") "walk")) (EVar "written")) (EVar "synthDecls"))))) (DoLet false false (PTuple (PVar "elab") PWild PWild) (EApp (EApp (EVar "drive") (EVar "False")) (EVar "resolved"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "injectedExampleDiags")) (EApp (EVar "exampleDiagLines") (EFieldAccess (EVar "elab") "erPerModule")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "treesOfElab") (EVar "prelude")) (EVar "scope")) (EVar "injected")) (EVar "elab"))))))
(DTypeSig true "phaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestTarget") (TyFun (TyCon "Prepared") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))))))
(DFunDef false "phaseTrees" ((PVar "engines") (PVar "target") (PVar "prepared")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "unreadTrees") (EApp (EVar "prepared") (ELit LUnit))))
(DTypeSig false "treesUnread" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "treesUnread" ((PVar "engines") (PVar "userDecls")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasInterpEngine") (EVar "engines"))) (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "userDecls")))))
(DTypeSig true "unreadTrees" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")))
(DFunDef false "unreadTrees" () (EApp (EVar "Err") (ELit (LString "medaka test: internal error: the elaborated trees were skipped because no selected phase reads them"))))
(DTypeSig true "prepareSingle" (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyEffect ("IO") None (TyCon "ProgramTrees")))))
(DFunDef false "prepareSingle" ((PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PTuple (PVar "livePrelude") (PVar "rootId")) (EApp (EApp (EVar "singleRootScope") (EFieldAccess (EVar "prelude") "coreDecls")) (EVar "target"))) (DoLet false false (PVar "written") (ERecordCreate "WrittenProgram" ((fa "runtime" (EFieldAccess (EVar "prelude") "runtimeDecls")) (fa "core" (EVar "livePrelude")) (fa "modules" (EListLit (ETuple (EVar "rootId") (EFieldAccess (EVar "target") "decls")))) (fa "ownership" (EApp (EApp (EVar "singleOwnership") (EVar "prelude")) (EVar "target")))))) (DoLet false false (PTuple (PVar "trees") (PVar "diags")) (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "single"))) (ELam (PWild) (EApp (EApp (EVar "helperElaboration") (EVar "written")) (EListLit))))) (DoExpr (ERecordUpdate (EVar "trees") ((fa "helperDrive" (ERecordUpdate (EFieldAccess (EVar "trees") "helperDrive") ((fa "own" (ELam (PWild) (EVar "diags")))))))))))
(DTypeSig true "singlePhaseTrees" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyCon "TestPrelude") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "Option") (TyCon "ProgramTrees")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees"))))))))
(DFunDef false "singlePhaseTrees" ((PVar "engines") (PVar "prelude") (PVar "target") (PVar "held")) (EIf (EApp (EApp (EVar "treesUnread") (EVar "engines")) (EFieldAccess (EVar "target") "decls")) (EVar "unreadTrees") (EMatch (EVar "held") (arm (PCon "Some" (PVar "trees")) () (EApp (EVar "Ok") (EVar "trees"))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EVar "prepareSingle") (EVar "prelude")) (EVar "target")))))))
(DTypeSig false "elaborateModulesMangled" (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "ResolvedProgram") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "elaborateModulesMangled" ((PVar "ownership") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "trees") (PVar "facts") (PVar "diags") PWild PWild) (EApp (EApp (EApp (EVar "elaborateModulesMangledReport") (EVar "ownership")) (EVar "False")) (EVar "resolved"))) (DoExpr (ETuple (EVar "trees") (EVar "facts") (EVar "diags")))))
(DTypeSig false "elaborateModulesMangledReport" (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Bool") (TyFun (TyCon "ResolvedProgram") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyCon "TcReport") (TyCon "DriveOutputs"))))))
(DFunDef false "elaborateModulesMangledReport" ((PVar "ownership") (PVar "valueMain") (PVar "resolved")) (EBlock (DoLet false false (PTuple (PVar "elab") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EApp (EApp (EVar "judgedInputs") (EApp (EApp (EApp (EVar "testDriveInputs") (EVar "ownership")) (EListLit)) (EApp (EVar "resolvedCore") (EVar "resolved")))) (EApp (EVar "resolvedModules") (EVar "resolved")))) (EVar "valueMain")) (EVar "None")) (EVar "resolved"))) (DoExpr (EMatch (EVar "elab") (arm (PRec "ElabResult" ((rf "erCore" (PVar "coreE")) (rf "erModules" (PVar "modulesE")) (rf "erPerModule" (PVar "perModule")) (rf "erResidual" (PVar "residual"))) true) () (ETuple (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EVar "coreE") (EVar "modulesE"))) (EApp (EVar "factsOfElab") (EVar "elab")) (EBinOp "++" (EVar "residual") (EApp (EApp (EVar "perModuleErrors") (EVar "perModule")) (EListLit))) (EVar "report") (EVar "outputs")))))))
(DTypeSig true "elaboratedRootProps" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "elaboratedRootProps" ((PVar "modules") (PVar "userDecls")) (EApp (EApp (EVar "optionOr") (EVar "userDecls")) (EApp (EVar "lastModule") (EVar "modules"))))
(DTypeSig false "lastModule" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "lastModule" ((PList)) (EVar "None"))
(DFunDef false "lastModule" ((PList (PTuple PWild (PVar "decls")))) (EApp (EVar "Some") (EVar "decls")))
(DFunDef false "lastModule" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastModule") (EVar "rest")))
(DTypeSig true "helperElaboration" (TyFun (TyCon "WrittenProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "helperElaboration" ((PVar "program") (PVar "decls")) (EBlock (DoLet false false (PVar "written") (ERecordUpdate (EVar "program") ((fa "modules" (EApp (EApp (EVar "injectIntoLast") (EVar "decls")) (EFieldAccess (EVar "program") "modules")))))) (DoLet false false (PTuple (PTuple (PVar "core") (PVar "modules")) (PVar "facts") (PVar "diags")) (EApp (EApp (EVar "elaborateModulesMangled") (EFieldAccess (EVar "written") "ownership")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "written") "runtime")) (EFieldAccess (EVar "written") "core"))) (EFieldAccess (EVar "written") "modules")))) (DoLet false false (PVar "helperDrive") (EApp (EVar "wholeHelperDrive") (EVar "program"))) (DoExpr (ETuple (ERecordCreate "ProgramTrees" ((fa "written" (EVar "written")) (fa "core" (EVar "core")) (fa "modules" (EVar "modules")) (fa "facts" (EVar "facts")) (fa "helperDrive" (EVar "helperDrive")))) (EVar "diags")))))
(DTypeSig false "wholeHelperDrive" (TyFun (TyCon "WrittenProgram") (TyCon "HelperDrive")))
(DFunDef false "wholeHelperDrive" ((PVar "program")) (ERecordCreate "HelperDrive" ((fa "own" (ELam (PWild) (EApp (EVar "helperElabDiags") (EVar "program")))) (fa "bridged" (ELam ((PVar "decls")) (EApp (EApp (EVar "helperElaboration") (EVar "program")) (EVar "decls")))))))
(DTypeSig true "helperElabDiags" (TyFun (TyCon "WrittenProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))
(DFunDef false "helperElabDiags" ((PVar "program")) (EBlock (DoLet false false (PVar "elab") (EApp (EApp (EVar "elaborateModules") (EApp (EApp (EApp (EVar "testDriveInputs") (EFieldAccess (EVar "program") "ownership")) (EListLit)) (EFieldAccess (EVar "program") "core"))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EFieldAccess (EVar "program") "runtime")) (EFieldAccess (EVar "program") "core"))) (EFieldAccess (EVar "program") "modules")))) (DoExpr (EBinOp "++" (EFieldAccess (EVar "elab") "erResidual") (EApp (EApp (EVar "perModuleErrors") (EFieldAccess (EVar "elab") "erPerModule")) (EListLit))))))
(DTypeSig false "perModuleErrors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "perModuleErrors" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "perModuleErrors" ((PCons (PTuple (PVar "mid") (PTuple (PVar "errors") PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "perModuleErrors") (EVar "rest")) (EApp (EApp (EApp (EVar "prependTcRows") (EVar "mid")) (EVar "errors")) (EVar "acc"))))
(DTypeSig false "prependTcRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))))
(DFunDef false "prependTcRows" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependTcRows" ((PVar "mid") (PCons (PVar "diag") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "prependTcRows") (EVar "mid")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "mid") (EVar "diag")) (EVar "acc"))))
(DData Public "EngineRows" () ((variant "EngineRows" (ConNamed (field "merged" (TyApp (TyCon "Option") (TyCon "NativeArmResults"))) (field "worker" (TyCon "EvalWorkerRows"))))) ())
(DTypeSig true "perfRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))))
(DFunDef false "perfRow" ((PVar "label") (PVar "ops") (PVar "work")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "result") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EApp (EVar "perfEnabled") (ELit LUnit))) (EVar "label")) (EBinOp "-" (EApp (EVar "now") (ELit LUnit)) (EVar "t0"))) (EVar "ops"))) (DoExpr (EVar "result"))))
