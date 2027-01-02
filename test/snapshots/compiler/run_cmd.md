# META
source_lines=942
stages=DESUGAR,MARK
# SOURCE
import types.tc_drive.{DriveInputs(..)}
import tools.run_args.{
  RunEngine(..), runEngine, runArgvFilter, runTargetFlag, runFlagGiven,
  runPolicyFlag, misplacedFlagNote
}
import tools.run_finish.{
  finishRun, refuseMain, RunOptions(..), checkedRunProgram
}
import tools.run_cache.{
  CachedRun(..), runCacheDir, runCacheKey, framedFields, binaryIdentity,
  readCachedRun, writeCachedRun, machinePlaces
}
import tools.vm_run.{PreparedVm(..), runPreparedVm}
import tools.vm_test_probe.{executeVmProbe, saveVmProbe}
import tools.run_drive.{
  RunDrive(..), DriveFacts(..), runDriveFor, runLinkVerdict, servedFor, seedRun,
  elaborateRun
}
import support.diag_codes.{DiagCode(..)}
import types.capability_manifest.{EntryKey(..)}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import types.prelude_decls.{SyntaxPart(..)}
import types.serve_policy.{ServedLibraries(..)}
import driver.interface_files.{
  PreludeInputs(..), reportStaleLine, interfacesDisabled, stdlibModuleParser,
  stdlibPartParser, readAsLoaded, noticeOnce, newPartLoad, wholeAfter,
  noStoredHeads, partialPaths, loadsStdlibModule, packageSourceDigests,
  preludeSourceHash, staleLinesReported
}
import support.util.{envOr, joinNl, endsWith, lookupAssoc, preludeModuleId}
import support.ordmap.{omKeys}
import frontend.resolve_trust.{TrustClasses(..), TrustClass(..)}
import support.opcount.{setOpCounting, opSnap}
import support.stage_count.{stageExit}
import support.timer.{
  perfEnabled, now, emitPhase, emitPhaseAO, allocSnap, emitTotal, perfArm,
  emitAbortTotal, perfSinkOn
}
import list.{last, take, unique}
import driver.profile_select.{carryVerbProfile}
import types.target_profile.{runProfile, selectedProfile}
import tools.target_check.{
  RunTerms(..), RunAsker(..), runRefusal, ppTargetDiag, foldTargetDiags
}
import tools.probe_transcript.{PolicySource(..)}
import tools.run_policy.{
  RunPolicy, labelRemarks, readPolicy, policyFileBounds, policyRemarks,
  ledReadRemarks, loadedRemarks, machineRemarks, absoluteIn, policyProfile
}
import support.path.{hostTextAt, joinPath}
import args.{ArgSpec, spec, switch, value, unknownFlagMessage}
import frontend.ast.{Decl(..), SiblingPair(..)}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.desugar.{desugarIn}
import driver.loader.{loadProgramFilesUsing}
import driver.entry_file.{
  stdinEntry, readStdinProgram, stdinReadOverride, typedFile
}
import driver.search_roots.{targetEntryRoots}
import driver.load_records.{
  idAndDecls, idAndPath, moduleNameOf, LoadedDecls(..), loadedSourceOf,
  loadedSourceDigest
}
import driver.module_trust.{
  projectTrust, heldTrust, foreignFiles, heldEntryTrust, stdlibOwnership,
  scratchOwnership
}
import driver.module_mint.{noteStandIn}
import driver.source_read.{readTargetE, stdinPath, unreadableLine}
import driver.front_gate.{loadFailureDiags, loadFailureText}
import driver.judge_text.{judgeText}
import driver.diagnostics.{
  FileDiags(..), hasDiags, preludeDriveInputs, frontEnd, frontNamedProgram,
  FrontInput(..), FrontPolicy(..), FrontOutput(..), noStoredModules, Diag(..),
  Severity(..), mkDiag, emitOverrideNotes, siblingPairsOf, diagIsError,
  diagIsWarn, sourceReadDiag
}
import driver.stdlib_exports.{stdlibExportsReader}
import driver.stage_diags.{diagOfTypeError}
import driver.diag_text.{
  ppDiagCliLines, ppDiagBuckets, srcLinesArr, readFileSafe
}
import driver.run_envelope.{flushRunEnvelope}
import driver.diag_report.{readDiagSrc, residualOrGeneric, relFileDiags}
import driver.main_shape.{mainEntryError}
import driver.emit_child.{siblingPairsAt}
import driver.check_json.{withModulesHelp}
import types.publish.{TcReport(..)}
import types.typecheck.{TcDiag}
import eval.eval.{modulePathMap}
import eval.abort.{pendingRunDiags}
import eval.host_externs.{progArgsRef}
import tools.check_policy.{EntryAnalysis(..)}
import driver.cli_diagnostics.{
  deferredInto, takeShippedPrelude, reportShippedHeaders, dieMsg, runAbort,
  orExit, locatedProjectDiags
}

export
runHelpText : String
runHelpText = stringConcat [
  "medaka run — Type-check and run a program (interpreter)\n", "\n", "Usage:\n",
  "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] [--policy <file> [--no-confine]] <file.mdk | -> [args...]\n",
  "\n",
  "  --json            emit the Diag JSON envelope on stderr instead of human\n",
  "                    text, for a runtime panic, a program that cannot be read,\n",
  "                    parsed, loaded or checked, or a warning in the program. A clean run emits no\n",
  "                    envelope at all, and the warnings of a library the\n",
  "                    program imports are left to `medaka check --json`.\n",
  "                    A usage error (a bad flag, a policy that cannot be read)\n",
  "                    prints human text on stderr and exits 1 with no envelope.\n",
  "  --engine <name>   vm (default) or eval (tree-walking interpreter)\n",
  "  --policy <file>   hold the run to the policy in <file>: a TOML file whose\n",
  "                    [agent.capabilities] table has one key per effect label\n",
  "                    the program may perform (`Stdout = true`, `Exec = [\"git\"]`).\n",
  "                    A program whose `main` performs more is refused before\n",
  "                    any of it runs, with the effect and the calls that reach\n",
  "                    it. Under a policy that grants `Exec`, `runCommand` and\n",
  "                    `runCommandBatch` start subprocesses; without one, `run`\n",
  "                    refuses a program that reaches them.\n",
  "                    On Linux the kernel is given the policy too (Landlock),\n",
  "                    and holds the run and every program it starts to the\n",
  "                    files, programs and network the policy grants. A kernel\n",
  "                    without Landlock refuses the run. A held run gets a\n",
  "                    temporary directory of its own, which TMPDIR names and\n",
  "                    which is removed when the run ends.\n",
  "  --no-confine      with --policy: do not give the policy to the kernel. The\n",
  "                    run is still checked call by call; a program it starts\n",
  "                    is then held by nothing.\n",
  "  --allow-internal  permit internal-only externs outside stdlib/\n",
  "  --target <name>   target profile `main` must also fit; every run is\n",
  "                    checked against eval/run (default: [target] profile in\n",
  "                    medaka.toml)\n",
  "  --release         accepted, ignored — the interpreter has no release mode.\n",
  "                    There is no `build --release`; a native build is always\n",
  "                    optimized. Kept so a `--release` in a shared script does\n",
  "                    not make `medaka run` fail.\n", "\n",
  "`run` checks the source and executes it on the bytecode VM by default.\n",
  "Use `medaka build` to compile a native executable for repeated runs.\n",
  "A VM run keeps the bytecode it prepared in the cache directory, so the next\n",
  "run of an unchanged program does not check it again. MEDAKA_NO_RUN_CACHE=1\n",
  "turns that off.\n", "\n",
  "Args after <file.mdk> are passed through to the program's own `args`. A\n",
  "`--policy`, `--no-confine` or `--engine` among them is noted on stderr, unless\n",
  "a `--` stands before it.\n",
  "`medaka run -` reads the program from standard input (a heredoc), so the\n",
  "program's own `readAll`/`readLine` see end-of-file; a script that is also a\n",
  "filter must be run from a file. Imports resolve against the current directory.\n",
  "Inline-eval (`-e <expr>`) is NOT supported; use `medaka run -` and a heredoc.\n"
]

runArgSpec : ArgSpec
runArgSpec = spec "run" [
  switch ["--json"] "emit the structured-diagnostics envelope on stderr",
  switch ["--allow-internal"] "permit internal-only externs outside stdlib/",
  switch ["--release"] "accepted and ignored by both interpreters",
  value ["--target"] "NAME" "target profile `main` must also fit",
  value ["--engine"] "eval|vm" "interpreter engine (default: vm)",
  value ["--policy"] "FILE" "policy the program's effects must fit",
  switch ["--no-confine"] "with --policy, do not give the policy to the kernel",
]

data PerfMarks = PerfMarks {
  marksStart : Float,
  marksCheck : Float,
  marksAlloc : Float,
  marksOps : Int,
}

runEvalPerf : Bool -> String -> PerfMarks -> Unit -> <IO> Unit
runEvalPerf perfOn target marks _ =
  let perfTEval = now ()
  emitPhaseAO
    perfOn
    "eval"
    (perfTEval - marks.marksCheck)
    (allocSnap () - marks.marksAlloc)
    target
    (opSnap () - marks.marksOps)
  emitTotal perfOn (perfTEval - marks.marksStart)

runTargetGate : RunTerms ->
  Bool ->
  (FileDiags -> FileDiags) ->
  String ->
  List (String, String) ->
  List (String, List Decl) ->
  EntryAnalysis ->
  <IO> Unit
runTargetGate terms jsonMode rel target pathMap mods analysis =
  let startable = match last mods
    Some (_, edecls) => isNone (mainEntryError edecls)
    None => False
  let refusal =
    if startable then runRefusal terms target pathMap analysis.eaTarget else []
  match refusal
    [] => ()
    ds =>
      let src = readFileSafe target
      match jsonMode
        True => runAbortJson (map rel (foldTargetDiags target src ds []))
        False => runAbort (joinNl (map (ppTargetDiag target src) ds))

runAbortJson : List FileDiags -> <IO> Unit
runAbortJson files =
  emitAbortTotal ()
  pendingRunDiags := filter hasDiags files
  flushRunEnvelope !pendingRunDiags
  stageExit 1

resolveErrorFiles : List (String, List Diag) -> <IO> List FileDiags
resolveErrorFiles [] = []
resolveErrorFiles ((_, []) :: rest) = resolveErrorFiles rest
resolveErrorFiles ((file, diags) :: rest) =
  FileDiags { path = file, source = readFileSafe file, diags = diags }
    :: resolveErrorFiles rest

genericResidualDiag : String -> Diag
genericResidualDiag target =
  mkDiag
    SevError
    TResidual
    ("type error in "
      ++ target
      ++ ", detected during elaboration; no located diagnostic is available,"
      ++ " and `medaka check` may not report it")
    None

residualFiles : String ->
  List (String, String) ->
  List (String, TcDiag) ->
  <IO> List FileDiags
-- Keeping the recursion at module scope allows the backend to emit the cons loop.
-- lint-disable-next-line rule-threaded-invariant
residualFiles entryFile _ [] = [
  FileDiags {
    path = entryFile,
    source = readFileSafe entryFile,
    diags = [genericResidualDiag entryFile],
  },
]
residualFiles entryFile pathMap ((mid, d) :: rest) =
  let file = optionOr entryFile (lookupAssoc mid pathMap)
  FileDiags {
      path = file,
      source = readFileSafe file,
      diags = [diagOfTypeError d],
    }
    :: residualFiles entryFile pathMap rest

filesWithWarnings : String -> String -> List Diag -> List FileDiags
filesWithWarnings src file diags = match filter diagIsWarn diags
  [] => []
  ws => [FileDiags { path = file, source = src, diags = ws }]

data RunInvocation =
  | UserRun
  | ProbeBuild {
    heldTo : Option PolicySource,
    sourceTarget : String,
    extraRoots : List String,
    output : String,
  }

-- The runner builds one object per probe and invokes a fresh child for each
-- selected section. Its scratch module stands for the original test sibling.
-- The build allows internal externs: the `medaka test` supervisor judged them
-- at the target's real path, as `check` does, before any probe is built.  A build held
-- to a policy allows them to a stdlib target alone, whatever the sources held when the
-- supervisor read them: a test that has run since may have rewritten one.
export
runVmProbeCmd : Bool -> List String -> <IO, FFI "c"> Unit
runVmProbeCmd _ ("run" :: path :: token :: arguments) =
  match executeVmProbe path token arguments
    Ok () => ()
    Err reason => runAbort ("VM test probe: " ++ reason)
runVmProbeCmd sources ("build-held" :: file :: text :: entry :: output :: target :: roots) =
  let stdlibDir = installedRoot () ++ "/stdlib"
  let trust = heldEntryTrust target stdlibDir
  let allowed = if trust.etTrusted then ["--allow-internal"] else []
  runInvocation
    ProbeBuild {
      heldTo = Some PolicySource { psFile = file, psText = text },
      sourceTarget = target,
      extraRoots = roots,
      output = output,
    }
    sources
    (["--engine", "vm"] ++ allowed ++ [entry])
runVmProbeCmd sources ("build" :: entry :: output :: target :: roots) =
  runInvocation
    ProbeBuild {
      heldTo = None,
      sourceTarget = target,
      extraRoots = roots,
      output = output,
    }
    sources
    ["--engine", "vm", "--allow-internal", entry]
runVmProbeCmd _ _ = runAbort "medaka test --vm-probe: invalid worker arguments"

export
runRunCmd : Bool -> List String -> <IO, FFI "c"> Unit
runRunCmd = runInvocation UserRun

-- The text of the policy file at [path]; a run or a `check-policy` given one
-- it cannot read stops here.
export
readPolicyFile : String -> <IO> String
readPolicyFile path = match readFile path
  Ok text => text
  Err reason =>
    dieMsg "error: cannot read the policy \{path}: \{hostTextAt path reason}"
    ""

-- What the object a run prepares, and the warnings it prints first, are a
-- function of beside the running binary and its environment: the flags given,
-- the text of the policy the run is held to,
-- the entry and the roots its imports are searched under, the prelude texts,
-- each loaded module's source, and what the loader judged of the modules'
-- trust, stdlib ownership and test siblings.
data RunSlotFacts = RunSlotFacts {
  slotFlags : List String,
  slotPolicy : Option String,
  slotTarget : String,
  slotStdlib : String,
  slotRoots : List String,
  slotSourcesMatch : Bool,
  slotPrelude : PreludeInputs,
  slotModules : List LoadedDecls,
  slotTrusted : List String,
  slotClasses : TrustClasses,
  slotFlatStdlib : Bool,
  slotOwnedStdlib : List String,
  slotSiblings : List SiblingPair,
}

-- Where this run's object is kept (`tools/run_cache`): the cache directory and
-- the run's key. None when there is no cache directory, when a module's source
-- is not the loader's to digest, and when the run does something an entry does
-- not replay: it counts stages, writes a link report or a listing, checks
-- against a selected target profile or has reported a stale file.
-- Whether this run does only what an entry replays: it counts no stages, writes
-- no link report and no listing, checks against no selected target profile and
-- has reported no stale file.
replayedRun : Unit -> <IO> Bool
replayedRun _ =
  envOr "MEDAKA_STAGE_COUNTS" "" == ""
    && envOr "MEDAKA_VM_LINK_REPORT" "" == ""
    && envOr "MEDAKA_VM_LISTING" "" == ""
    && isNone !selectedProfile
    && !staleLinesReported == 0

runSlot : RunSlotFacts -> <IO> Option (String, String)
runSlot facts = do
  dir <- runCacheDir ()
  binary <- binaryIdentity ()
  modules <- traverse moduleField facts.slotModules
  if replayedRun () then
    Some (
      dir,
      runCacheKey [
        binary,
        framedFields facts.slotFlags,
        framedFields (match facts.slotPolicy
          Some text => [text]
          None => []),
        facts.slotTarget,
        facts.slotStdlib,
        framedFields facts.slotRoots,
        envOr "MEDAKA_VM_LINK" "",
        boolField (interfacesDisabled ()),
        boolField facts.slotSourcesMatch,
        preludeSourceHash facts.slotPrelude.pnRuntimeSrc,
        preludeSourceHash facts.slotPrelude.pnCoreSrc,
        framedFields modules,
        framedFields facts.slotTrusted,
        classesField facts.slotClasses,
        boolField facts.slotFlatStdlib,
        framedFields facts.slotOwnedStdlib,
        framedFields
          (flatMap
            (pair => [pair.spSibling, pair.spSubject])
            facts.slotSiblings),
      ],
    )
  else
    None

moduleField : LoadedDecls -> Option String
moduleField m =
  map
    (src => framedFields [m.modId, m.path, loadedSourceDigest m.path src])
    (loadedSourceOf m.path)

boolField : Bool -> String
boolField flag = if flag then "1" else "0"

classesField : TrustClasses -> String
classesField (TrustClasses entry dependencies) =
  let entryClass = match entry
    TrustOwnProject => "own"
    TrustDependency => "dependency"
    TrustNoProject => "none"
    TrustWorkingDirectory => "cwd"
    TrustNoFile => "text"
    TrustHeld => "held"
  framedFields (entryClass :: omKeys dependencies)

-- The entry kept in [slot].
keptRun : Option (String, String) -> <IO> Option CachedRun
keptRun slot = do
  (dir, key) <- slot
  readCachedRun dir key

-- A kept run given [arguments]: the warnings the run that prepared the object
-- printed, then the program. The warnings come first because loading the
-- object evaluates the program's top-level values, which can end the run.
runKept : (Unit -> <IO, FFI "c"> Unit) ->
  List String ->
  CachedRun ->
  <IO, FFI "c"> Unit
runKept confine arguments kept =
  if kept.warnings /= "" then ePutStr kept.warnings
  let prepared = PreparedVm { entry = kept.entry, bytes = kept.object }
  confine ()
  match runPreparedVm arguments prepared
    Ok () => ()
    Err reason => runAbort ("VM: " ++ reason)

-- Keeps the object this run prepared in [slot], with the warnings it printed.
keepRun : Option (String, String) -> String -> PreparedVm -> <IO> Unit
keepRun None _ _ = ()
keepRun (Some (dir, key)) warnings prepared =
  if !staleLinesReported == 0 then
    writeCachedRun dir key CachedRun {
      entry = prepared.entry,
      warnings = warnings,
      object = prepared.bytes,
    }

-- Prints what `policyRemarks` says about the policy the run is held to, and
-- what `machineRemarks` says about it and this install.
remarkPolicy : Option String -> RunPolicy -> <IO> Unit
remarkPolicy entry policy =
  let absolute = match currentDir ()
    Ok cwd => absoluteIn cwd
    Err _ => path => path
  each
    (remark => ePutStrLn "warning: \{policy.file}: \{remark}")
    (policyRemarks absolute entry policy
      ++ ledReadRemarks absolute policy
      ++ machineRemarks absolute (machinePlaces ()) policy)

-- Prints what a run under [policy] would say of the policy's own text and of
-- its keys, for a verb that judges the program in [modules] and does not run
-- it: `policyRemarks` and `labelRemarks`.  What a run says of this install
-- and of the files it loaded is the run's to say.
export
remarkJudged : String -> List (String, List Decl) -> RunPolicy -> <IO> Unit
remarkJudged entry modules policy =
  let absolute = match currentDir ()
    Ok cwd => absoluteIn cwd
    Err _ => path => path
  each
    (remark => ePutStrLn "warning: \{policy.file}: \{remark}")
    (policyRemarks absolute (Some entry) policy
      ++ ledReadRemarks absolute policy
      ++ labelRemarks modules policy)

-- Prints what `loadedRemarks` says about [paths], the files the program was
-- loaded from, without its [entry], which `policyRemarks` speaks of.
remarkLoaded : String -> List String -> RunPolicy -> <IO> Unit
remarkLoaded entry paths policy =
  let absolute = match currentDir ()
    Ok cwd => absoluteIn cwd
    Err _ => path => path
  let others = filter (path => absolute path /= absolute entry) paths
  each
    (remark => ePutStrLn "warning: \{policy.file}: \{remark}")
    (loadedRemarks absolute others policy)

-- The manifests of the directories [roots] that have one.
manifestsOf : List String -> <IO> List String
manifestsOf roots =
  filter fileExists (unique (map (root => joinPath root "medaka.toml") roots))

-- The runtime's entry that hands a profile to the kernel
-- (runtime/medaka_rt.c): "" when the profile holds the process, "elsewhere"
-- on a system with no such mechanism, "none" on a Linux kernel without
-- Landlock, "old" on one whose Landlock is too old, "filter" where no call
-- installs a system call filter, "processor" where the
-- system call filter is not written for the machine, "deep" inside as many
-- profiles as the kernel stacks, and otherwise what failed.
extern medakaConfineRun : String -> <FFI "c"> String

-- Hands [policy] to the kernel, which from here holds this process and every
-- process it starts to it.  The driver's work with files is over by now: the
-- profile admits the policy's grants and not the driver's cache.
confineRun : RunPolicy -> <IO, FFI "c"> Unit
confineRun policy = match policyProfile policy
  Err reason => runAbort "error: \{policy.file}: \{reason}"
  Ok profile =>
    let outcome = medakaConfineRun profile
    if outcome == "" || outcome == "elsewhere" then
      ()
    else if outcome == "none" then
      runAbort
        "error: this kernel has no Landlock, so it cannot hold the run and the programs it starts to `\{policy.file}`; `--no-confine` runs the program checked call by call alone"
    else if outcome == "old" then
      runAbort
        "error: this kernel's Landlock is older than Linux 6.2 and cannot keep a started program from emptying a file, so it cannot hold the run to `\{policy.file}`; `--no-confine` runs the program checked call by call alone"
    else if outcome == "filter" then
      runAbort
        "error: nothing here installs a system call filter (valgrind is running the program, or the kernel has no seccomp), so the kernel cannot hold the run and the programs it starts to `\{policy.file}`; `--no-confine` runs the program checked call by call alone"
    else if outcome == "processor" then
      runAbort
        "error: Medaka has no system call filter for this processor, so it cannot hold the run and the programs it starts to `\{policy.file}`; `--no-confine` runs the program checked call by call alone"
    else if outcome == "deep" then
      runAbort
        "error: the kernel stacks sixteen profiles and this run is started inside that many, so it cannot add `\{policy.file}`; `--no-confine` runs the program checked call by call alone"
    else
      runAbort
        "error: the kernel did not take the profile of `\{policy.file}`: \{outcome}"

-- The runtime's entry that makes a held run's temporary directory and the
-- process that removes it when the run ends (runtime/medaka_rt.c): "" when
-- the directory is there, or on a system that holds no run, else what failed.
extern medakaConfineTemp : Unit -> <FFI "c"> String

-- Asked for before the program is loaded: the process that removes the
-- directory is a copy of this one, and keeps every page this one has by then.
prepareRunTemp : Unit -> <IO, FFI "c"> Unit
prepareRunTemp () =
  let outcome = medakaConfineTemp ()
  if outcome /= "" then
    runAbort
      "error: the run got no temporary directory of its own: \{outcome}; `TMPDIR` names where it is made, and `--no-confine` runs the program without one"

runInvocation : RunInvocation -> Bool -> List String -> <IO, FFI "c"> Unit
runInvocation invocation sourcesMatch argv =
  let run = prepareInvocation invocation sourcesMatch argv
  run ()

prepareInvocation : RunInvocation ->
  Bool ->
  List String ->
  <IO, FFI "c"> (Unit -> <IO, FFI "c"> Unit)
prepareInvocation invocation sourcesMatch argv =
  let perfOn = perfEnabled ()
  setOpCounting perfOn
  let perfT0 = now ()
  let jsonMode = runFlagGiven "--json" argv
  let engine = match runEngine argv
    Ok engine => engine
    Err reason =>
      runAbort reason
      EvalEngine
  perfSinkOn := jsonMode && perfOn
  let rejected message _ = runAbort message
  let rejectedJson files _ = runAbortJson files
  match runArgvFilter argv
    [] =>
      rejected
        "usage: medaka run [--json] [--allow-internal] [--release] [--target <profile>] [--engine eval|vm] [--policy <file> [--no-confine]] <file.mdk | -> [args...]"
    target :: _ if target /= "-"
      && stringLength target > 0
      && stringSlice 0 1 target == "-" =>
      rejected (unknownFlagMessage runArgSpec target)
    target :: _ if (isSome (stringIndexOf "/" target) || endsWith ".mdk" target)
      && not (fileExists target) => match (jsonMode, readTargetE target)
      (True, Err why) => rejectedJson [
        FileDiags {
          path = target,
          source = "",
          diags = [sourceReadDiag target why],
        },
      ]
      _ => rejected (unreadableLine "error: no such file: \{target}")
    target :: _ if target == stdinEntry =>
      rejected
        "error: `<stdin>` is not a file; use `medaka run -` to read the program from standard input"
    rawTarget :: progArgs =>
      -- `/dev/stdin` is read the way `-` is, never as a file (`readOnceFault`).
      let isStdin = rawTarget == "-" || rawTarget == stdinPath
      let target = if isStdin then stdinEntry else typedFile rawTarget
      let stdinText = if isStdin then orExit (readStdinProgram ()) else ""
      perfArm perfT0
      let root = installedRoot ()
      let stdlibDir = root ++ "/stdlib"
      carryVerbProfile dieMsg (runTargetFlag argv) stdlibDir target
      let extra = match invocation
        UserRun => []
        ProbeBuild { extraRoots } => extraRoots
      let roots = targetEntryRoots stdlibDir target ++ extra ++ [stdlibDir]
      let allowInternal = runFlagGiven "--allow-internal" argv
      let policy = match invocation
        UserRun =>
          map
            (path =>
              PolicySource { psFile = path, psText = readPolicyFile path })
            (orExit
              (mapErr (reason => "error: \{reason}") (runPolicyFlag argv)))
        ProbeBuild { heldTo } => heldTo
      let terms = RunTerms {
        profile = runProfile !selectedProfile,
        policy =
          map
            (source =>
              orExit
                (mapErr
                  (reason => "error: the policy \{reason}")
                  (readPolicy source.psFile source.psText)))
            policy,
        vm = match engine
          VmEngine => True
          EvalEngine => False,
        asker = match invocation
          UserRun => RunVerb
          ProbeBuild { output } => TestVerb,
      }
      -- Ahead of the kept-object lookup, so a second run says the same.
      match (invocation, misplacedFlagNote rawTarget progArgs)
        (UserRun, Some note) if not jsonMode => ePutStrLn "note: \{note}"
        _ => ()
      match (invocation, terms.policy)
        (UserRun, Some held) if not jsonMode =>
          remarkPolicy (if isStdin then None else Some target) held
        _ => ()
      let unconfined = runFlagGiven "--no-confine" argv
      match terms.policy
        None if unconfined =>
          runAbort
            "medaka run: `--no-confine` goes with `--policy <file>`: without a policy the kernel is given nothing"
        _ => ()
      match (invocation, terms.policy)
        (UserRun, Some _) if not unconfined => prepareRunTemp ()
        _ => ()
      let confine = match (invocation, terms.policy)
        (UserRun, Some held) if not unconfined => _ => confineRun held
        _ => _ => ()
      progArgsRef := progArgs
      let prelude = orExit (readPreludeSources stdlibDir)
      let rsrc = prelude.pnRuntimeSrc
      let csrc = prelude.pnCoreSrc
      let tsrc = if isStdin then stdinText else readFileSafe target
      let readEntry = stdinReadOverride stdinText
      let notice = noticeOnce (msg => reportStaleLine runAbort None (Some msg))
      let parseModule = stdlibModuleParser (not jsonMode) notice prelude
      -- A run that reports, measures or builds a probe prepares its program
      -- itself, and a program read from standard input has no file to key.
      let cacheable = match (invocation, engine)
        (UserRun, VmEngine) => not (jsonMode || perfOn || isStdin)
        _ => False
      -- What says whether a kept object is this run's is each module's file
      -- and source, which a load gives without a declaration read: a run that
      -- may be kept takes each stdlib module's imports, or its heads under a
      -- policy, whose remarks read the labels a module declares, and loads the
      -- program whole only once nothing was kept for it.
      let parts = newPartLoad ()
      let probeParser =
        if cacheable && isSome (runCacheDir ()) && replayedRun () then
          stdlibPartParser
            (if isSome policy then HeadsPart else ImportsPart)
            noStoredHeads
            target
            parts
            notice
            prelude
        else
          parseModule
      let loadWith parser read first =
        match loadProgramFilesUsing parser read target roots
          Err lerr =>
            reportShippedHeaders (deferredInto jsonMode) prelude
            match readTargetE target
              Err why if jsonMode && not isStdin => runAbortJson [
                FileDiags {
                  path = target,
                  source = "",
                  diags = [sourceReadDiag target why],
                },
              ]
              Err (Some reason) if fileExists target =>
                runAbort "medaka run: \{target}: \{reason}"
              _ => ()
            if jsonMode then
              let failed =
                loadFailureDiags
                  (judgeText stdlibDir)
                  stdlibDir
                  tsrc
                  target
                  lerr
              runAbortJson [
                { failed |
                  diags = map (withModulesHelp stdlibDir lerr) failed.diags,
                },
              ]
            else
              runAbort (loadFailureText stdlibDir tsrc target lerr)
            panic "unreachable"
          Ok (mp, notes) =>
            if first && not jsonMode then emitOverrideNotes notes
            mp
      let probed = loadWith probeParser readEntry True
      let probedMods = map idAndDecls probed
      match (invocation, last probedMods)
        (ProbeBuild { sourceTarget }, Some (mid, _)) =>
          noteStandIn stdlibDir mid sourceTarget
        _ => ()
      let pathMap = map idAndPath probed
      modulePathMap := pathMap
      match (invocation, terms.policy)
        (UserRun, Some held) if not jsonMode =>
          remarkLoaded target (map snd pathMap ++ manifestsOf roots) held
          each
            (remark => ePutStrLn "warning: \{held.file}: \{remark}")
            (labelRemarks
              (map ((mid, decls) => (moduleNameOf mid, decls)) probedMods)
              held)
        _ => ()
      -- The prelude has no other beside it to run over, so an entry that is the
      -- prelude is refused for its `main` first, as `build` does.
      if any (entry => fst entry == preludeModuleId) (last probedMods) then
        refuseMain target jsonMode (last probedMods) runAbort runAbortJson
      let (trusted, classes) = match policy
        Some _ => heldTrust target roots stdlibDir probedMods
        None => projectTrust target roots stdlibDir probedMods
      let standsFor = match invocation
        UserRun => None
        ProbeBuild { sourceTarget } => Some sourceTarget
      let (flatStdlib, ownedStdlib) =
        scratchOwnership
          stdlibDir
          standsFor
          probedMods
          (stdlibOwnership target roots stdlibDir probedMods)
      let siblings = match invocation
        UserRun => siblingPairsOf roots probed
        ProbeBuild { sourceTarget } => siblingPairsAt sourceTarget roots probed
      let slot =
        if cacheable then
          runSlot RunSlotFacts {
            slotFlags = take (length argv - length progArgs - 1) argv,
            slotPolicy = map (source => source.psText) policy,
            slotTarget = target,
            slotStdlib = stdlibDir,
            slotRoots = roots,
            slotSourcesMatch = sourcesMatch,
            slotPrelude = prelude,
            slotModules = probed,
            slotTrusted = trusted,
            slotClasses = classes,
            slotFlatStdlib = flatStdlib,
            slotOwnedStdlib = ownedStdlib,
            slotSiblings = siblings,
          }
        else
          None
      match keptRun slot
        Some kept => _ => runKept confine progArgs kept
        None =>
          let modsWithPath =
            if isEmpty (partialPaths parts) then
              probed
            else
              loadWith
                (wholeAfter parts parseModule)
                (readAsLoaded probed readEntry)
                False
          let mods = map idAndDecls modsWithPath
          let rtD = desugaredPrelude rsrc
          let coreD = desugaredPrelude csrc
          let modsD = map ((mid, ds) => (mid, desugarIn mid ds)) mods
          takeShippedPrelude (deferredInto jsonMode) prelude
          let inputs =
            preludeDriveInputs
              !selectedProfile
              rsrc
              csrc
              flatStdlib
              ownedStdlib
              siblings
          let link = runLinkVerdict engine stdlibDir (_ =>
            if sourcesMatch && not (interfacesDisabled ()) then
              packageSourceDigests prelude modsWithPath
            else
              None)
          let drive = runDriveFor DriveFacts {
            dfEngine = engine,
            dfLink = link,
            dfJson = jsonMode,
            dfInterfaces = not (interfacesDisabled ()),
            dfStdlibImport =
              loadsStdlibModule stdlibDir ownedStdlib modsWithPath,
          }
          let seeded =
            seedRun runAbort drive prelude ownedStdlib modsWithPath modsD
          let perfTLoad = now ()
          emitPhase perfOn "load" (perfTLoad - perfT0) target
          let program = frontNamedProgram modsWithPath modsD
          let executionDriver =
            EntryKey { moduleId = "async", binding = "runMain" }
          let frontOf drove =
            frontEnd
              (stdlibExportsReader roots)
              (d => elaborateRun runAbort drove seeded.slIds d executionDriver)
              FrontInput {
                fiInputs = inputs,
                fiAllowInternal = allowInternal,
                fiTrusted = trusted,
                fiClasses = classes,
                fiRuntimeSrc = rsrc,
                fiCoreSrc = csrc,
                fiPolicy =
                  if drove == ServeStdlib then
                    CheckServedLibraries seeded noStoredModules
                  else
                    NeverDriveRejected,
                fiProgram = program,
              }
          let front = frontOf drive
          let report = front.foReport
          let programFrom =
            checkedRunProgram
              pathMap
              rtD
              inputs.diSibling
              executionDriver
              (domains => option [] (policyFileBounds domains) terms.policy)
              (coreD, modsD)
          let options = RunOptions {
            engine = engine,
            saveProbe = match invocation
              UserRun => None
              ProbeBuild { output } => Some (saveVmProbe output),
            keep = keepRun slot,
            confine = confine,
            perfSince = if perfOn && not jsonMode then Some perfT0 else None,
            stdlibRoot = stdlibDir,
            arguments = !progArgsRef,
            target = target,
            jsonMode = jsonMode,
            link = link,
            served = servedFor
              drive
              (optionOr [] (map (a => a.eaStdlibDecls) front.foDriven))
              (_ => programFrom (frontOf CheckAll)),
          }
          let execute warnings =
            let perfTCheck = now ()
            let allocCheck = allocSnap ()
            let opCheck = opSnap ()
            emitPhase perfOn "check" (perfTCheck - perfTLoad) target
            match programFrom front
              Err msg => rejected msg
              Ok executed =>
                finishRun
                  options
                  executed
                  (last mods)
                  warnings
                  runAbort
                  runAbortJson
                  (runEvalPerf
                    perfOn
                    target
                    (PerfMarks perfT0 perfTCheck allocCheck opCheck))
          -- An import graph reports paths relative to the root.
          match modsWithPath
            [only] =>
              let tsrc = if isStdin then stdinText else readFileSafe target
              let diags = flatMap snd front.foDiags
              match (filter diagIsError diags, front.foDriven)
                ([], Some analysis) =>
                  let residual = analysis.eaElab.erResidual
                  match isNone report.trChecked
                    True => match jsonMode
                      True =>
                        rejectedJson (residualFiles target pathMap residual)
                      False =>
                        rejected (residualOrGeneric pathMap target residual)
                    False =>
                      runTargetGate
                        terms
                        jsonMode
                        (t => t)
                        target
                        pathMap
                        mods
                        analysis
                      execute (filesWithWarnings tsrc only.path diags)
                (errs, _) => match jsonMode
                  True => rejectedJson [
                    FileDiags { path = target, source = tsrc, diags = diags },
                  ]
                  False =>
                    rejected
                      (joinNl
                        (map
                          (ppDiagCliLines (srcLinesArr tsrc) only.path)
                          errs))
            _ => match front.foDriven
              None => match jsonMode
                True =>
                  rejectedJson
                    (map (relFileDiags root) (resolveErrorFiles front.foDiags))
                False => rejected (ppDiagBuckets front.foDiags)
              Some analysis =>
                let residual = analysis.eaElab.erResidual
                let foreignOf =
                  _ => foreignFiles target roots stdlibDir modsWithPath
                match locatedProjectDiags foreignOf front.foDiags
                  (Some errText, _, _) => match jsonMode
                    True =>
                      let files =
                        map
                          (relFileDiags root)
                          (filter hasDiags (map readDiagSrc front.foDiags))
                      rejectedJson files
                    False => rejected errText
                  (None, projWarns, _) => match isNone report.trChecked
                    True => match jsonMode
                      True =>
                        rejectedJson
                          (map
                            (relFileDiags root)
                            (residualFiles target pathMap residual))
                      False =>
                        rejected (residualOrGeneric pathMap target residual)
                    False =>
                      runTargetGate
                        terms
                        jsonMode
                        (relFileDiags root)
                        target
                        pathMap
                        mods
                        analysis
                      execute projWarns
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true) (mem "runEngine" false) (mem "runArgvFilter" false) (mem "runTargetFlag" false) (mem "runFlagGiven" false) (mem "runPolicyFlag" false) (mem "misplacedFlagNote" false))))
(DUse false (UseGroup ("tools" "run_finish") ((mem "finishRun" false) (mem "refuseMain" false) (mem "RunOptions" true) (mem "checkedRunProgram" false))))
(DUse false (UseGroup ("tools" "run_cache") ((mem "CachedRun" true) (mem "runCacheDir" false) (mem "runCacheKey" false) (mem "framedFields" false) (mem "binaryIdentity" false) (mem "readCachedRun" false) (mem "writeCachedRun" false) (mem "machinePlaces" false))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "PreparedVm" true) (mem "runPreparedVm" false))))
(DUse false (UseGroup ("tools" "vm_test_probe") ((mem "executeVmProbe" false) (mem "saveVmProbe" false))))
(DUse false (UseGroup ("tools" "run_drive") ((mem "RunDrive" true) (mem "DriveFacts" true) (mem "runDriveFor" false) (mem "runLinkVerdict" false) (mem "servedFor" false) (mem "seedRun" false) (mem "elaborateRun" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "SyntaxPart" true))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "reportStaleLine" false) (mem "interfacesDisabled" false) (mem "stdlibModuleParser" false) (mem "stdlibPartParser" false) (mem "readAsLoaded" false) (mem "noticeOnce" false) (mem "newPartLoad" false) (mem "wholeAfter" false) (mem "noStoredHeads" false) (mem "partialPaths" false) (mem "loadsStdlibModule" false) (mem "packageSourceDigests" false) (mem "preludeSourceHash" false) (mem "staleLinesReported" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinNl" false) (mem "endsWith" false) (mem "lookupAssoc" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClasses" true) (mem "TrustClass" true))))
(DUse false (UseGroup ("support" "opcount") ((mem "setOpCounting" false) (mem "opSnap" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false) (mem "emitPhaseAO" false) (mem "allocSnap" false) (mem "emitTotal" false) (mem "perfArm" false) (mem "emitAbortTotal" false) (mem "perfSinkOn" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "runProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "RunTerms" true) (mem "RunAsker" true) (mem "runRefusal" false) (mem "ppTargetDiag" false) (mem "foldTargetDiags" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "RunPolicy" false) (mem "labelRemarks" false) (mem "readPolicy" false) (mem "policyFileBounds" false) (mem "policyRemarks" false) (mem "ledReadRemarks" false) (mem "loadedRemarks" false) (mem "machineRemarks" false) (mem "absoluteIn" false) (mem "policyProfile" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "SiblingPair" true))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesUsing" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false) (mem "readStdinProgram" false) (mem "stdinReadOverride" false) (mem "typedFile" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "idAndDecls" false) (mem "idAndPath" false) (mem "moduleNameOf" false) (mem "LoadedDecls" true) (mem "loadedSourceOf" false) (mem "loadedSourceDigest" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "projectTrust" false) (mem "heldTrust" false) (mem "foreignFiles" false) (mem "heldEntryTrust" false) (mem "stdlibOwnership" false) (mem "scratchOwnership" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "noteStandIn" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readTargetE" false) (mem "stdinPath" false) (mem "unreadableLine" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "loadFailureDiags" false) (mem "loadFailureText" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "hasDiags" false) (mem "preludeDriveInputs" false) (mem "frontEnd" false) (mem "frontNamedProgram" false) (mem "FrontInput" true) (mem "FrontPolicy" true) (mem "FrontOutput" true) (mem "noStoredModules" false) (mem "Diag" true) (mem "Severity" true) (mem "mkDiag" false) (mem "emitOverrideNotes" false) (mem "siblingPairsOf" false) (mem "diagIsError" false) (mem "diagIsWarn" false) (mem "sourceReadDiag" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "diagOfTypeError" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "ppDiagBuckets" false) (mem "srcLinesArr" false) (mem "readFileSafe" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "flushRunEnvelope" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "readDiagSrc" false) (mem "residualOrGeneric" false) (mem "relFileDiags" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainEntryError" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "siblingPairsAt" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "withModulesHelp" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "modulePathMap" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "pendingRunDiags" false))))
(DUse false (UseGroup ("eval" "host_externs") ((mem "progArgsRef" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "EntryAnalysis" true))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "deferredInto" false) (mem "takeShippedPrelude" false) (mem "reportShippedHeaders" false) (mem "dieMsg" false) (mem "runAbort" false) (mem "orExit" false) (mem "locatedProjectDiags" false))))
(DTypeSig true "runHelpText" (TyCon "String"))
(DFunDef false "runHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka run — Type-check and run a program (interpreter)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] [--policy <file> [--no-confine]] <file.mdk | -> [args...]\n")) (ELit (LString "\n")) (ELit (LString "  --json            emit the Diag JSON envelope on stderr instead of human\n")) (ELit (LString "                    text, for a runtime panic, a program that cannot be read,\n")) (ELit (LString "                    parsed, loaded or checked, or a warning in the program. A clean run emits no\n")) (ELit (LString "                    envelope at all, and the warnings of a library the\n")) (ELit (LString "                    program imports are left to `medaka check --json`.\n")) (ELit (LString "                    A usage error (a bad flag, a policy that cannot be read)\n")) (ELit (LString "                    prints human text on stderr and exits 1 with no envelope.\n")) (ELit (LString "  --engine <name>   vm (default) or eval (tree-walking interpreter)\n")) (ELit (LString "  --policy <file>   hold the run to the policy in <file>: a TOML file whose\n")) (ELit (LString "                    [agent.capabilities] table has one key per effect label\n")) (ELit (LString "                    the program may perform (`Stdout = true`, `Exec = [\"git\"]`).\n")) (ELit (LString "                    A program whose `main` performs more is refused before\n")) (ELit (LString "                    any of it runs, with the effect and the calls that reach\n")) (ELit (LString "                    it. Under a policy that grants `Exec`, `runCommand` and\n")) (ELit (LString "                    `runCommandBatch` start subprocesses; without one, `run`\n")) (ELit (LString "                    refuses a program that reaches them.\n")) (ELit (LString "                    On Linux the kernel is given the policy too (Landlock),\n")) (ELit (LString "                    and holds the run and every program it starts to the\n")) (ELit (LString "                    files, programs and network the policy grants. A kernel\n")) (ELit (LString "                    without Landlock refuses the run. A held run gets a\n")) (ELit (LString "                    temporary directory of its own, which TMPDIR names and\n")) (ELit (LString "                    which is removed when the run ends.\n")) (ELit (LString "  --no-confine      with --policy: do not give the policy to the kernel. The\n")) (ELit (LString "                    run is still checked call by call; a program it starts\n")) (ELit (LString "                    is then held by nothing.\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --target <name>   target profile `main` must also fit; every run is\n")) (ELit (LString "                    checked against eval/run (default: [target] profile in\n")) (ELit (LString "                    medaka.toml)\n")) (ELit (LString "  --release         accepted, ignored — the interpreter has no release mode.\n")) (ELit (LString "                    There is no `build --release`; a native build is always\n")) (ELit (LString "                    optimized. Kept so a `--release` in a shared script does\n")) (ELit (LString "                    not make `medaka run` fail.\n")) (ELit (LString "\n")) (ELit (LString "`run` checks the source and executes it on the bytecode VM by default.\n")) (ELit (LString "Use `medaka build` to compile a native executable for repeated runs.\n")) (ELit (LString "A VM run keeps the bytecode it prepared in the cache directory, so the next\n")) (ELit (LString "run of an unchanged program does not check it again. MEDAKA_NO_RUN_CACHE=1\n")) (ELit (LString "turns that off.\n")) (ELit (LString "\n")) (ELit (LString "Args after <file.mdk> are passed through to the program's own `args`. A\n")) (ELit (LString "`--policy`, `--no-confine` or `--engine` among them is noted on stderr, unless\n")) (ELit (LString "a `--` stands before it.\n")) (ELit (LString "`medaka run -` reads the program from standard input (a heredoc), so the\n")) (ELit (LString "program's own `readAll`/`readLine` see end-of-file; a script that is also a\n")) (ELit (LString "filter must be run from a file. Imports resolve against the current directory.\n")) (ELit (LString "Inline-eval (`-e <expr>`) is NOT supported; use `medaka run -` and a heredoc.\n")))))
(DTypeSig false "runArgSpec" (TyCon "ArgSpec"))
(DFunDef false "runArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "run"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope on stderr"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--release")))) (ELit (LString "accepted and ignored by both interpreters"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile `main` must also fit"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--engine")))) (ELit (LString "eval|vm"))) (ELit (LString "interpreter engine (default: vm)"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "policy the program's effects must fit"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-confine")))) (ELit (LString "with --policy, do not give the policy to the kernel"))))))
(DData Private "PerfMarks" () ((variant "PerfMarks" (ConNamed (field "marksStart" (TyCon "Float")) (field "marksCheck" (TyCon "Float")) (field "marksAlloc" (TyCon "Float")) (field "marksOps" (TyCon "Int"))))) ())
(DTypeSig false "runEvalPerf" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PerfMarks") (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runEvalPerf" ((PVar "perfOn") (PVar "target") (PVar "marks") PWild) (EBlock (DoLet false false (PVar "perfTEval") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPhaseAO") (EVar "perfOn")) (ELit (LString "eval"))) (EBinOp "-" (EVar "perfTEval") (EFieldAccess (EVar "marks") "marksCheck"))) (EBinOp "-" (EApp (EVar "allocSnap") (ELit LUnit)) (EFieldAccess (EVar "marks") "marksAlloc"))) (EVar "target")) (EBinOp "-" (EApp (EVar "opSnap") (ELit LUnit)) (EFieldAccess (EVar "marks") "marksOps")))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTEval") (EFieldAccess (EVar "marks") "marksStart"))))))
(DTypeSig false "runTargetGate" (TyFun (TyCon "RunTerms") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "FileDiags") (TyCon "FileDiags")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "EntryAnalysis") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runTargetGate" ((PVar "terms") (PVar "jsonMode") (PVar "rel") (PVar "target") (PVar "pathMap") (PVar "mods") (PVar "analysis")) (EBlock (DoLet false false (PVar "startable") (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EApp (EVar "isNone") (EApp (EVar "mainEntryError") (EVar "edecls")))) (arm (PCon "None") () (EVar "False")))) (DoLet false false (PVar "refusal") (EIf (EVar "startable") (EApp (EApp (EApp (EApp (EVar "runRefusal") (EVar "terms")) (EVar "target")) (EVar "pathMap")) (EFieldAccess (EVar "analysis") "eaTarget")) (EListLit))) (DoExpr (EMatch (EVar "refusal") (arm (PList) () (ELit LUnit)) (arm (PVar "ds") () (EBlock (DoLet false false (PVar "src") (EApp (EVar "readFileSafe") (EVar "target"))) (DoExpr (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "runAbortJson") (EApp (EApp (EVar "map") (EVar "rel")) (EApp (EApp (EApp (EApp (EVar "foldTargetDiags") (EVar "target")) (EVar "src")) (EVar "ds")) (EListLit))))) (arm (PCon "False") () (EApp (EVar "runAbort") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppTargetDiag") (EVar "target")) (EVar "src"))) (EVar "ds")))))))))))))
(DTypeSig false "runAbortJson" (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runAbortJson" ((PVar "files")) (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingRunDiags")) (EApp (EApp (EVar "filter") (EVar "hasDiags")) (EVar "files")))) (DoExpr (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "resolveErrorFiles" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags")))))
(DFunDef false "resolveErrorFiles" ((PList)) (EListLit))
(DFunDef false "resolveErrorFiles" ((PCons (PTuple PWild (PList)) (PVar "rest"))) (EApp (EVar "resolveErrorFiles") (EVar "rest")))
(DFunDef false "resolveErrorFiles" ((PCons (PTuple (PVar "file") (PVar "diags")) (PVar "rest"))) (EBinOp "::" (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EApp (EVar "readFileSafe") (EVar "file"))) (fa "diags" (EVar "diags")))) (EApp (EVar "resolveErrorFiles") (EVar "rest"))))
(DTypeSig false "genericResidualDiag" (TyFun (TyCon "String") (TyCon "Diag")))
(DFunDef false "genericResidualDiag" ((PVar "target")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "TResidual")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type error in ")) (EVar "target")) (ELit (LString ", detected during elaboration; no located diagnostic is available,"))) (ELit (LString " and `medaka check` may not report it")))) (EVar "None")))
(DTypeSig false "residualFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags")))))))
(DFunDef false "residualFiles" ((PVar "entryFile") PWild (PList)) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "entryFile")) (fa "source" (EApp (EVar "readFileSafe") (EVar "entryFile"))) (fa "diags" (EListLit (EApp (EVar "genericResidualDiag") (EVar "entryFile"))))))))
(DFunDef false "residualFiles" ((PVar "entryFile") (PVar "pathMap") (PCons (PTuple (PVar "mid") (PVar "d")) (PVar "rest"))) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "optionOr") (EVar "entryFile")) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "pathMap")))) (DoExpr (EBinOp "::" (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EApp (EVar "readFileSafe") (EVar "file"))) (fa "diags" (EListLit (EApp (EVar "diagOfTypeError") (EVar "d")))))) (EApp (EApp (EApp (EVar "residualFiles") (EVar "entryFile")) (EVar "pathMap")) (EVar "rest"))))))
(DTypeSig false "filesWithWarnings" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "FileDiags"))))))
(DFunDef false "filesWithWarnings" ((PVar "src") (PVar "file") (PVar "diags")) (EMatch (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EVar "diags")) (arm (PList) () (EListLit)) (arm (PVar "ws") () (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EVar "src")) (fa "diags" (EVar "ws"))))))))
(DData Private "RunInvocation" () ((variant "UserRun" (ConPos)) (variant "ProbeBuild" (ConNamed (field "heldTo" (TyApp (TyCon "Option") (TyCon "PolicySource"))) (field "sourceTarget" (TyCon "String")) (field "extraRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "output" (TyCon "String"))))) ())
(DTypeSig true "runVmProbeCmd" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))
(DFunDef false "runVmProbeCmd" (PWild (PCons (PLit (LString "run")) (PCons (PVar "path") (PCons (PVar "token") (PVar "arguments"))))) (EMatch (EApp (EApp (EApp (EVar "executeVmProbe") (EVar "path")) (EVar "token")) (EVar "arguments")) (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "runAbort") (EBinOp "++" (ELit (LString "VM test probe: ")) (EVar "reason"))))))
(DFunDef false "runVmProbeCmd" ((PVar "sources") (PCons (PLit (LString "build-held")) (PCons (PVar "file") (PCons (PVar "text") (PCons (PVar "entry") (PCons (PVar "output") (PCons (PVar "target") (PVar "roots")))))))) (EBlock (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EApp (EVar "installedRoot") (ELit LUnit)) (ELit (LString "/stdlib")))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "heldEntryTrust") (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "allowed") (EIf (EFieldAccess (EVar "trust") "etTrusted") (EListLit (ELit (LString "--allow-internal"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "runInvocation") (ERecordCreate "ProbeBuild" ((fa "heldTo" (EApp (EVar "Some") (ERecordCreate "PolicySource" ((fa "psFile" (EVar "file")) (fa "psText" (EVar "text")))))) (fa "sourceTarget" (EVar "target")) (fa "extraRoots" (EVar "roots")) (fa "output" (EVar "output"))))) (EVar "sources")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "--engine")) (ELit (LString "vm"))) (EVar "allowed")) (EListLit (EVar "entry")))))))
(DFunDef false "runVmProbeCmd" ((PVar "sources") (PCons (PLit (LString "build")) (PCons (PVar "entry") (PCons (PVar "output") (PCons (PVar "target") (PVar "roots")))))) (EApp (EApp (EApp (EVar "runInvocation") (ERecordCreate "ProbeBuild" ((fa "heldTo" (EVar "None")) (fa "sourceTarget" (EVar "target")) (fa "extraRoots" (EVar "roots")) (fa "output" (EVar "output"))))) (EVar "sources")) (EListLit (ELit (LString "--engine")) (ELit (LString "vm")) (ELit (LString "--allow-internal")) (EVar "entry"))))
(DFunDef false "runVmProbeCmd" (PWild PWild) (EApp (EVar "runAbort") (ELit (LString "medaka test --vm-probe: invalid worker arguments"))))
(DTypeSig true "runRunCmd" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))
(DFunDef false "runRunCmd" () (EApp (EVar "runInvocation") (EVar "UserRun")))
(DTypeSig true "readPolicyFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "readPolicyFile" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the policy ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "reason")))) (ELit (LString ""))))) (DoExpr (ELit (LString "")))))))
(DData Private "RunSlotFacts" () ((variant "RunSlotFacts" (ConNamed (field "slotFlags" (TyApp (TyCon "List") (TyCon "String"))) (field "slotPolicy" (TyApp (TyCon "Option") (TyCon "String"))) (field "slotTarget" (TyCon "String")) (field "slotStdlib" (TyCon "String")) (field "slotRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "slotSourcesMatch" (TyCon "Bool")) (field "slotPrelude" (TyCon "PreludeInputs")) (field "slotModules" (TyApp (TyCon "List") (TyCon "LoadedDecls"))) (field "slotTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "slotClasses" (TyCon "TrustClasses")) (field "slotFlatStdlib" (TyCon "Bool")) (field "slotOwnedStdlib" (TyApp (TyCon "List") (TyCon "String"))) (field "slotSiblings" (TyApp (TyCon "List") (TyCon "SiblingPair")))))) ())
(DTypeSig false "replayedRun" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "replayedRun" (PWild) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STAGE_COUNTS"))) (ELit (LString ""))) (ELit (LString ""))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_VM_LINK_REPORT"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_VM_LISTING"))) (ELit (LString ""))) (ELit (LString "")))) (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile")))) (EBinOp "==" (EUnOp "!" (EVar "staleLinesReported")) (ELit (LInt 0)))))
(DTypeSig false "runSlot" (TyFun (TyCon "RunSlotFacts") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "runSlot" ((PVar "facts")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runCacheDir") (ELit LUnit))) (ELam ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "binaryIdentity") (ELit LUnit))) (ELam ((PVar "binary")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "moduleField")) (EFieldAccess (EVar "facts") "slotModules"))) (ELam ((PVar "modules")) (EIf (EApp (EVar "replayedRun") (ELit LUnit)) (EApp (EVar "Some") (ETuple (EVar "dir") (EApp (EVar "runCacheKey") (EListLit (EVar "binary") (EApp (EVar "framedFields") (EFieldAccess (EVar "facts") "slotFlags")) (EApp (EVar "framedFields") (EMatch (EFieldAccess (EVar "facts") "slotPolicy") (arm (PCon "Some" (PVar "text")) () (EListLit (EVar "text"))) (arm (PCon "None") () (EListLit)))) (EFieldAccess (EVar "facts") "slotTarget") (EFieldAccess (EVar "facts") "slotStdlib") (EApp (EVar "framedFields") (EFieldAccess (EVar "facts") "slotRoots")) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_VM_LINK"))) (ELit (LString ""))) (EApp (EVar "boolField") (EApp (EVar "interfacesDisabled") (ELit LUnit))) (EApp (EVar "boolField") (EFieldAccess (EVar "facts") "slotSourcesMatch")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EFieldAccess (EVar "facts") "slotPrelude") "pnRuntimeSrc")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EFieldAccess (EVar "facts") "slotPrelude") "pnCoreSrc")) (EApp (EVar "framedFields") (EVar "modules")) (EApp (EVar "framedFields") (EFieldAccess (EVar "facts") "slotTrusted")) (EApp (EVar "classesField") (EFieldAccess (EVar "facts") "slotClasses")) (EApp (EVar "boolField") (EFieldAccess (EVar "facts") "slotFlatStdlib")) (EApp (EVar "framedFields") (EFieldAccess (EVar "facts") "slotOwnedStdlib")) (EApp (EVar "framedFields") (EApp (EApp (EVar "flatMap") (ELam ((PVar "pair")) (EListLit (EFieldAccess (EVar "pair") "spSibling") (EFieldAccess (EVar "pair") "spSubject")))) (EFieldAccess (EVar "facts") "slotSiblings"))))))) (EVar "None")))))))))
(DTypeSig false "moduleField" (TyFun (TyCon "LoadedDecls") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "moduleField" ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (EApp (EVar "framedFields") (EListLit (EFieldAccess (EVar "m") "modId") (EFieldAccess (EVar "m") "path") (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "path")) (EVar "src")))))) (EApp (EVar "loadedSourceOf") (EFieldAccess (EVar "m") "path"))))
(DTypeSig false "boolField" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "boolField" ((PVar "flag")) (EIf (EVar "flag") (ELit (LString "1")) (ELit (LString "0"))))
(DTypeSig false "classesField" (TyFun (TyCon "TrustClasses") (TyCon "String")))
(DFunDef false "classesField" ((PCon "TrustClasses" (PVar "entry") (PVar "dependencies"))) (EBlock (DoLet false false (PVar "entryClass") (EMatch (EVar "entry") (arm (PCon "TrustOwnProject") () (ELit (LString "own"))) (arm (PCon "TrustDependency") () (ELit (LString "dependency"))) (arm (PCon "TrustNoProject") () (ELit (LString "none"))) (arm (PCon "TrustWorkingDirectory") () (ELit (LString "cwd"))) (arm (PCon "TrustNoFile") () (ELit (LString "text"))) (arm (PCon "TrustHeld") () (ELit (LString "held"))))) (DoExpr (EApp (EVar "framedFields") (EBinOp "::" (EVar "entryClass") (EApp (EVar "omKeys") (EVar "dependencies")))))))
(DTypeSig false "keptRun" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "CachedRun")))))
(DFunDef false "keptRun" ((PVar "slot")) (EApp (EApp (EVar "$core.andThen") (EVar "slot")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "dir") (PVar "key")) () (EApp (EApp (EVar "readCachedRun") (EVar "dir")) (EVar "key")))))))
(DTypeSig false "runKept" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CachedRun") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))
(DFunDef false "runKept" ((PVar "confine") (PVar "arguments") (PVar "kept")) (EBlock (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "kept") "warnings") (ELit (LString ""))) (EApp (EVar "ePutStr") (EFieldAccess (EVar "kept") "warnings")) (ELit LUnit))) (DoLet false false (PVar "prepared") (ERecordCreate "PreparedVm" ((fa "entry" (EFieldAccess (EVar "kept") "entry")) (fa "bytes" (EFieldAccess (EVar "kept") "object"))))) (DoExpr (EApp (EVar "confine") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared")) (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "runAbort") (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))))))))
(DTypeSig false "keepRun" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "keepRun" ((PCon "None") PWild PWild) (ELit LUnit))
(DFunDef false "keepRun" ((PCon "Some" (PTuple (PVar "dir") (PVar "key"))) (PVar "warnings") (PVar "prepared")) (EIf (EBinOp "==" (EUnOp "!" (EVar "staleLinesReported")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "writeCachedRun") (EVar "dir")) (EVar "key")) (ERecordCreate "CachedRun" ((fa "entry" (EFieldAccess (EVar "prepared") "entry")) (fa "warnings" (EVar "warnings")) (fa "object" (EFieldAccess (EVar "prepared") "bytes"))))) (ELit LUnit)))
(DTypeSig false "remarkPolicy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "remarkPolicy" ((PVar "entry") (PVar "policy")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "policyRemarks") (EVar "absolute")) (EVar "entry")) (EVar "policy")) (EApp (EApp (EVar "ledReadRemarks") (EVar "absolute")) (EVar "policy"))) (EApp (EApp (EApp (EVar "machineRemarks") (EVar "absolute")) (EApp (EVar "machinePlaces") (ELit LUnit))) (EVar "policy")))))))
(DTypeSig true "remarkJudged" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "RunPolicy") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "remarkJudged" ((PVar "entry") (PVar "modules") (PVar "policy")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "policyRemarks") (EVar "absolute")) (EApp (EVar "Some") (EVar "entry"))) (EVar "policy")) (EApp (EApp (EVar "ledReadRemarks") (EVar "absolute")) (EVar "policy"))) (EApp (EApp (EVar "labelRemarks") (EVar "modules")) (EVar "policy")))))))
(DTypeSig false "remarkLoaded" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "remarkLoaded" ((PVar "entry") (PVar "paths") (PVar "policy")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "/=" (EApp (EVar "absolute") (EVar "path")) (EApp (EVar "absolute") (EVar "entry"))))) (EVar "paths"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "loadedRemarks") (EVar "absolute")) (EVar "others")) (EVar "policy"))))))
(DTypeSig false "manifestsOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "manifestsOf" ((PVar "roots")) (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EVar "unique") (EApp (EApp (EVar "map") (ELam ((PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka.toml"))))) (EVar "roots")))))
(DExtern false "medakaConfineRun" (TyFun (TyCon "String") (TyEffect ((atom "FFI" "c")) None (TyCon "String"))))
(DTypeSig false "confineRun" (TyFun (TyCon "RunPolicy") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "confineRun" ((PVar "policy")) (EMatch (EApp (EVar "policyProfile") (EVar "policy")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "profile")) () (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "medakaConfineRun") (EVar "profile"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "outcome") (ELit (LString ""))) (EBinOp "==" (EVar "outcome") (ELit (LString "elsewhere")))) (ELit LUnit) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "none"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: this kernel has no Landlock, so it cannot hold the run and the programs it starts to `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "old"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: this kernel's Landlock is older than Linux 6.2 and cannot keep a started program from emptying a file, so it cannot hold the run to `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "filter"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: nothing here installs a system call filter (valgrind is running the program, or the kernel has no seccomp), so the kernel cannot hold the run and the programs it starts to `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "processor"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: Medaka has no system call filter for this processor, so it cannot hold the run and the programs it starts to `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "deep"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the kernel stacks sixteen profiles and this run is started inside that many, so it cannot add `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: the kernel did not take the profile of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "outcome"))) (ELit (LString "")))))))))))))))
(DExtern false "medakaConfineTemp" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "String"))))
(DTypeSig false "prepareRunTemp" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "prepareRunTemp" ((PLit LUnit)) (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "medakaConfineTemp") (ELit LUnit))) (DoExpr (EIf (EBinOp "/=" (EVar "outcome") (ELit (LString ""))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the run got no temporary directory of its own: ")) (EApp (EVar "$core.display") (EVar "outcome"))) (ELit (LString "; `TMPDIR` names where it is made, and `--no-confine` runs the program without one")))) (ELit LUnit)))))
(DTypeSig false "runInvocation" (TyFun (TyCon "RunInvocation") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))
(DFunDef false "runInvocation" ((PVar "invocation") (PVar "sourcesMatch") (PVar "argv")) (EBlock (DoLet false false (PVar "run") (EApp (EApp (EApp (EVar "prepareInvocation") (EVar "invocation")) (EVar "sourcesMatch")) (EVar "argv"))) (DoExpr (EApp (EVar "run") (ELit LUnit)))))
(DTypeSig false "prepareInvocation" (TyFun (TyCon "RunInvocation") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))
(DFunDef false "prepareInvocation" ((PVar "invocation") (PVar "sourcesMatch") (PVar "argv")) (EBlock (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoExpr (EApp (EVar "setOpCounting") (EVar "perfOn"))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--json"))) (EVar "argv"))) (DoLet false false (PVar "engine") (EMatch (EApp (EVar "runEngine") (EVar "argv")) (arm (PCon "Ok" (PVar "engine")) () (EVar "engine")) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EVar "runAbort") (EVar "reason"))) (DoExpr (EVar "EvalEngine")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "perfSinkOn")) (EBinOp "&&" (EVar "jsonMode") (EVar "perfOn")))) (DoLet false true (PVar "rejected") (ELam ((PVar "message")) (ELam (PWild) (EApp (EVar "runAbort") (EVar "message"))))) (DoLet false true (PVar "rejectedJson") (ELam ((PVar "files")) (ELam (PWild) (EApp (EVar "runAbortJson") (EVar "files"))))) (DoExpr (EMatch (EApp (EVar "runArgvFilter") (EVar "argv")) (arm (PList) () (EApp (EVar "rejected") (ELit (LString "usage: medaka run [--json] [--allow-internal] [--release] [--target <profile>] [--engine eval|vm] [--policy <file> [--no-confine]] <file.mdk | -> [args...]")))) (arm (PCons (PVar "target") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "target") (ELit (LString "-"))) (EBinOp ">" (EApp (EVar "stringLength") (EVar "target")) (ELit (LInt 0)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "target")) (ELit (LString "-")))))) (EApp (EVar "rejected") (EApp (EApp (EVar "unknownFlagMessage") (EVar "runArgSpec")) (EVar "target")))) (arm (PCons (PVar "target") PWild) ((GBool (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "target"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "target"))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "target")))))) (EMatch (ETuple (EVar "jsonMode") (EApp (EVar "readTargetE") (EVar "target"))) (arm (PTuple (PCon "True") (PCon "Err" (PVar "why"))) () (EApp (EVar "rejectedJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EApp (EVar "sourceReadDiag") (EVar "target")) (EVar "why"))))))))) (arm PWild () (EApp (EVar "rejected") (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (ELit (LString "error: no such file: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))))))) (arm (PCons (PVar "target") PWild) ((GBool (EBinOp "==" (EVar "target") (EVar "stdinEntry")))) (EApp (EVar "rejected") (ELit (LString "error: `<stdin>` is not a file; use `medaka run -` to read the program from standard input")))) (arm (PCons (PVar "rawTarget") (PVar "progArgs")) () (EBlock (DoLet false false (PVar "isStdin") (EBinOp "||" (EBinOp "==" (EVar "rawTarget") (ELit (LString "-"))) (EBinOp "==" (EVar "rawTarget") (EVar "stdinPath")))) (DoLet false false (PVar "target") (EIf (EVar "isStdin") (EVar "stdinEntry") (EApp (EVar "typedFile") (EVar "rawTarget")))) (DoLet false false (PVar "stdinText") (EIf (EVar "isStdin") (EApp (EVar "orExit") (EApp (EVar "readStdinProgram") (ELit LUnit))) (ELit (LString "")))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EApp (EVar "runTargetFlag") (EVar "argv"))) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "extra") (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EListLit)) (arm (PRec "ProbeBuild" ((rf "extraRoots" None)) false) () (EVar "extraRoots")))) (DoLet false false (PVar "roots") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EVar "extra")) (EListLit (EVar "stdlibDir")))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--allow-internal"))) (EVar "argv"))) (DoLet false false (PVar "policy") (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ERecordCreate "PolicySource" ((fa "psFile" (EVar "path")) (fa "psText" (EApp (EVar "readPolicyFile") (EVar "path"))))))) (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EVar "runPolicyFlag") (EVar "argv")))))) (arm (PRec "ProbeBuild" ((rf "heldTo" None)) false) () (EVar "heldTo")))) (DoLet false false (PVar "terms") (ERecordCreate "RunTerms" ((fa "profile" (EApp (EVar "runProfile") (EUnOp "!" (EVar "selectedProfile")))) (fa "policy" (EApp (EApp (EVar "map") (ELam ((PVar "source")) (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "error: the policy ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EApp (EVar "readPolicy") (EFieldAccess (EVar "source") "psFile")) (EFieldAccess (EVar "source") "psText")))))) (EVar "policy"))) (fa "vm" (EMatch (EVar "engine") (arm (PCon "VmEngine") () (EVar "True")) (arm (PCon "EvalEngine") () (EVar "False")))) (fa "asker" (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EVar "RunVerb")) (arm (PRec "ProbeBuild" ((rf "output" None)) false) () (EVar "TestVerb"))))))) (DoExpr (EMatch (ETuple (EVar "invocation") (EApp (EApp (EVar "misplacedFlagNote") (EVar "rawTarget")) (EVar "progArgs"))) (arm (PTuple (PCon "UserRun") (PCon "Some" (PVar "note"))) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))) (arm PWild () (ELit LUnit)))) (DoExpr (EMatch (ETuple (EVar "invocation") (EFieldAccess (EVar "terms") "policy")) (arm (PTuple (PCon "UserRun") (PCon "Some" (PVar "held"))) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EApp (EVar "remarkPolicy") (EIf (EVar "isStdin") (EVar "None") (EApp (EVar "Some") (EVar "target")))) (EVar "held"))) (arm PWild () (ELit LUnit)))) (DoLet false false (PVar "unconfined") (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--no-confine"))) (EVar "argv"))) (DoExpr (EMatch (EFieldAccess (EVar "terms") "policy") (arm (PCon "None") ((GBool (EVar "unconfined"))) (EApp (EVar "runAbort") (ELit (LString "medaka run: `--no-confine` goes with `--policy <file>`: without a policy the kernel is given nothing")))) (arm PWild () (ELit LUnit)))) (DoExpr (EMatch (ETuple (EVar "invocation") (EFieldAccess (EVar "terms") "policy")) (arm (PTuple (PCon "UserRun") (PCon "Some" PWild)) ((GBool (EApp (EVar "not") (EVar "unconfined")))) (EApp (EVar "prepareRunTemp") (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoLet false false (PVar "confine") (EMatch (ETuple (EVar "invocation") (EFieldAccess (EVar "terms") "policy")) (arm (PTuple (PCon "UserRun") (PCon "Some" (PVar "held"))) ((GBool (EApp (EVar "not") (EVar "unconfined")))) (ELam (PWild) (EApp (EVar "confineRun") (EVar "held")))) (arm PWild () (ELam (PWild) (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "progArgsRef")) (EVar "progArgs"))) (DoLet false false (PVar "prelude") (EApp (EVar "orExit") (EApp (EVar "readPreludeSources") (EVar "stdlibDir")))) (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoLet false false (PVar "tsrc") (EIf (EVar "isStdin") (EVar "stdinText") (EApp (EVar "readFileSafe") (EVar "target")))) (DoLet false false (PVar "readEntry") (EApp (EVar "stdinReadOverride") (EVar "stdinText"))) (DoLet false false (PVar "notice") (EApp (EVar "noticeOnce") (ELam ((PVar "msg")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "runAbort")) (EVar "None")) (EApp (EVar "Some") (EVar "msg")))))) (DoLet false false (PVar "parseModule") (EApp (EApp (EApp (EVar "stdlibModuleParser") (EApp (EVar "not") (EVar "jsonMode"))) (EVar "notice")) (EVar "prelude"))) (DoLet false false (PVar "cacheable") (EMatch (ETuple (EVar "invocation") (EVar "engine")) (arm (PTuple (PCon "UserRun") (PCon "VmEngine")) () (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EVar "jsonMode") (EVar "perfOn")) (EVar "isStdin")))) (arm PWild () (EVar "False")))) (DoLet false false (PVar "parts") (EApp (EVar "newPartLoad") (ELit LUnit))) (DoLet false false (PVar "probeParser") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "cacheable") (EApp (EVar "isSome") (EApp (EVar "runCacheDir") (ELit LUnit)))) (EApp (EVar "replayedRun") (ELit LUnit))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stdlibPartParser") (EIf (EApp (EVar "isSome") (EVar "policy")) (EVar "HeadsPart") (EVar "ImportsPart"))) (EVar "noStoredHeads")) (EVar "target")) (EVar "parts")) (EVar "notice")) (EVar "prelude")) (EVar "parseModule"))) (DoLet false true (PVar "loadWith") (ELam ((PVar "parser")) (ELam ((PVar "read")) (ELam ((PVar "first")) (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EVar "parser")) (EVar "read")) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EBlock (DoExpr (EApp (EApp (EVar "reportShippedHeaders") (EApp (EVar "deferredInto") (EVar "jsonMode"))) (EVar "prelude"))) (DoExpr (EMatch (EApp (EVar "readTargetE") (EVar "target")) (arm (PCon "Err" (PVar "why")) ((GBool (EBinOp "&&" (EVar "jsonMode") (EApp (EVar "not") (EVar "isStdin"))))) (EApp (EVar "runAbortJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EApp (EVar "sourceReadDiag") (EVar "target")) (EVar "why"))))))))) (arm (PCon "Err" (PCon "Some" (PVar "reason"))) ((GBool (EApp (EVar "fileExists") (EVar "target")))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka run: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm PWild () (ELit LUnit)))) (DoExpr (EIf (EVar "jsonMode") (EBlock (DoLet false false (PVar "failed") (EApp (EApp (EApp (EApp (EApp (EVar "loadFailureDiags") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))) (DoExpr (EApp (EVar "runAbortJson") (EListLit (ERecordUpdate (EVar "failed") ((fa "diags" (EApp (EApp (EVar "map") (EApp (EApp (EVar "withModulesHelp") (EVar "stdlibDir")) (EVar "lerr"))) (EFieldAccess (EVar "failed") "diags"))))))))) (EApp (EVar "runAbort") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))))) (DoExpr (EApp (EVar "panic") (ELit (LString "unreachable")))))) (arm (PCon "Ok" (PTuple (PVar "mp") (PVar "notes"))) () (EBlock (DoExpr (EIf (EBinOp "&&" (EVar "first") (EApp (EVar "not") (EVar "jsonMode"))) (EApp (EVar "emitOverrideNotes") (EVar "notes")) (ELit LUnit))) (DoExpr (EVar "mp"))))))))) (DoLet false false (PVar "probed") (EApp (EApp (EApp (EVar "loadWith") (EVar "probeParser")) (EVar "readEntry")) (EVar "True"))) (DoLet false false (PVar "probedMods") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "probed"))) (DoExpr (EMatch (ETuple (EVar "invocation") (EApp (EVar "last") (EVar "probedMods"))) (arm (PTuple (PRec "ProbeBuild" ((rf "sourceTarget" None)) false) (PCon "Some" (PTuple (PVar "mid") PWild))) () (EApp (EApp (EApp (EVar "noteStandIn") (EVar "stdlibDir")) (EVar "mid")) (EVar "sourceTarget"))) (arm PWild () (ELit LUnit)))) (DoLet false false (PVar "pathMap") (EApp (EApp (EVar "map") (EVar "idAndPath")) (EVar "probed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "pathMap"))) (DoExpr (EMatch (ETuple (EVar "invocation") (EFieldAccess (EVar "terms") "policy")) (arm (PTuple (PCon "UserRun") (PCon "Some" (PVar "held"))) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "remarkLoaded") (EVar "target")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "pathMap")) (EApp (EVar "manifestsOf") (EVar "roots")))) (EVar "held"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EApp (EApp (EVar "labelRemarks") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EApp (EVar "moduleNameOf") (EVar "mid")) (EVar "decls")))) (EVar "probedMods"))) (EVar "held")))))) (arm PWild () (ELit LUnit)))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "entry")) (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "preludeModuleId")))) (EApp (EVar "last") (EVar "probedMods"))) (EApp (EApp (EApp (EApp (EApp (EVar "refuseMain") (EVar "target")) (EVar "jsonMode")) (EApp (EVar "last") (EVar "probedMods"))) (EVar "runAbort")) (EVar "runAbortJson")) (ELit LUnit))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EMatch (EVar "policy") (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "probedMods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "probedMods"))))) (DoLet false false (PVar "standsFor") (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EVar "None")) (arm (PRec "ProbeBuild" ((rf "sourceTarget" None)) false) () (EApp (EVar "Some") (EVar "sourceTarget"))))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "scratchOwnership") (EVar "stdlibDir")) (EVar "standsFor")) (EVar "probedMods")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "probedMods")))) (DoLet false false (PVar "siblings") (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "probed"))) (arm (PRec "ProbeBuild" ((rf "sourceTarget" None)) false) () (EApp (EApp (EApp (EVar "siblingPairsAt") (EVar "sourceTarget")) (EVar "roots")) (EVar "probed"))))) (DoLet false false (PVar "slot") (EIf (EVar "cacheable") (EApp (EVar "runSlot") (ERecordCreate "RunSlotFacts" ((fa "slotFlags" (EApp (EApp (EVar "take") (EBinOp "-" (EBinOp "-" (EApp (EVar "length") (EVar "argv")) (EApp (EVar "length") (EVar "progArgs"))) (ELit (LInt 1)))) (EVar "argv"))) (fa "slotPolicy" (EApp (EApp (EVar "map") (ELam ((PVar "source")) (EFieldAccess (EVar "source") "psText"))) (EVar "policy"))) (fa "slotTarget" (EVar "target")) (fa "slotStdlib" (EVar "stdlibDir")) (fa "slotRoots" (EVar "roots")) (fa "slotSourcesMatch" (EVar "sourcesMatch")) (fa "slotPrelude" (EVar "prelude")) (fa "slotModules" (EVar "probed")) (fa "slotTrusted" (EVar "trusted")) (fa "slotClasses" (EVar "classes")) (fa "slotFlatStdlib" (EVar "flatStdlib")) (fa "slotOwnedStdlib" (EVar "ownedStdlib")) (fa "slotSiblings" (EVar "siblings"))))) (EVar "None"))) (DoExpr (EMatch (EApp (EVar "keptRun") (EVar "slot")) (arm (PCon "Some" (PVar "kept")) () (ELam (PWild) (EApp (EApp (EApp (EVar "runKept") (EVar "confine")) (EVar "progArgs")) (EVar "kept")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "modsWithPath") (EIf (EApp (EVar "isEmpty") (EApp (EVar "partialPaths") (EVar "parts"))) (EVar "probed") (EApp (EApp (EApp (EVar "loadWith") (EApp (EApp (EVar "wholeAfter") (EVar "parts")) (EVar "parseModule"))) (EApp (EApp (EVar "readAsLoaded") (EVar "probed")) (EVar "readEntry"))) (EVar "False")))) (DoLet false false (PVar "mods") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (DoLet false false (PVar "rtD") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreD") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (DoLet false false (PVar "modsD") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "ds"))) (ETuple (EVar "mid") (EApp (EApp (EVar "desugarIn") (EVar "mid")) (EVar "ds"))))) (EVar "mods"))) (DoExpr (EApp (EApp (EVar "takeShippedPrelude") (EApp (EVar "deferredInto") (EVar "jsonMode"))) (EVar "prelude"))) (DoLet false false (PVar "inputs") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "preludeDriveInputs") (EUnOp "!" (EVar "selectedProfile"))) (EVar "rsrc")) (EVar "csrc")) (EVar "flatStdlib")) (EVar "ownedStdlib")) (EVar "siblings"))) (DoLet false false (PVar "link") (EApp (EApp (EApp (EVar "runLinkVerdict") (EVar "engine")) (EVar "stdlibDir")) (ELam (PWild) (EIf (EBinOp "&&" (EVar "sourcesMatch") (EApp (EVar "not") (EApp (EVar "interfacesDisabled") (ELit LUnit)))) (EApp (EApp (EVar "packageSourceDigests") (EVar "prelude")) (EVar "modsWithPath")) (EVar "None"))))) (DoLet false false (PVar "drive") (EApp (EVar "runDriveFor") (ERecordCreate "DriveFacts" ((fa "dfEngine" (EVar "engine")) (fa "dfLink" (EVar "link")) (fa "dfJson" (EVar "jsonMode")) (fa "dfInterfaces" (EApp (EVar "not") (EApp (EVar "interfacesDisabled") (ELit LUnit)))) (fa "dfStdlibImport" (EApp (EApp (EApp (EVar "loadsStdlibModule") (EVar "stdlibDir")) (EVar "ownedStdlib")) (EVar "modsWithPath"))))))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedRun") (EVar "runAbort")) (EVar "drive")) (EVar "prelude")) (EVar "ownedStdlib")) (EVar "modsWithPath")) (EVar "modsD"))) (DoLet false false (PVar "perfTLoad") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "load"))) (EBinOp "-" (EVar "perfTLoad") (EVar "perfT0"))) (EVar "target"))) (DoLet false false (PVar "program") (EApp (EApp (EVar "frontNamedProgram") (EVar "modsWithPath")) (EVar "modsD"))) (DoLet false false (PVar "executionDriver") (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (ELit (LString "runMain")))))) (DoLet false true (PVar "frontOf") (ELam ((PVar "drove")) (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateRun") (EVar "runAbort")) (EVar "drove")) (EFieldAccess (EVar "seeded") "slIds")) (EVar "d")) (EVar "executionDriver")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EVar "inputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EIf (EBinOp "==" (EVar "drove") (EVar "ServeStdlib")) (EApp (EApp (EVar "CheckServedLibraries") (EVar "seeded")) (EVar "noStoredModules")) (EVar "NeverDriveRejected"))) (fa "fiProgram" (EVar "program"))))))) (DoLet false false (PVar "front") (EApp (EVar "frontOf") (EVar "drive"))) (DoLet false false (PVar "report") (EFieldAccess (EVar "front") "foReport")) (DoLet false false (PVar "programFrom") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedRunProgram") (EVar "pathMap")) (EVar "rtD")) (EFieldAccess (EVar "inputs") "diSibling")) (EVar "executionDriver")) (ELam ((PVar "domains")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "policyFileBounds") (EVar "domains"))) (EFieldAccess (EVar "terms") "policy")))) (ETuple (EVar "coreD") (EVar "modsD")))) (DoLet false false (PVar "options") (ERecordCreate "RunOptions" ((fa "engine" (EVar "engine")) (fa "saveProbe" (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EVar "None")) (arm (PRec "ProbeBuild" ((rf "output" None)) false) () (EApp (EVar "Some") (EApp (EVar "saveVmProbe") (EVar "output")))))) (fa "keep" (EApp (EVar "keepRun") (EVar "slot"))) (fa "confine" (EVar "confine")) (fa "perfSince" (EIf (EBinOp "&&" (EVar "perfOn") (EApp (EVar "not") (EVar "jsonMode"))) (EApp (EVar "Some") (EVar "perfT0")) (EVar "None"))) (fa "stdlibRoot" (EVar "stdlibDir")) (fa "arguments" (EUnOp "!" (EVar "progArgsRef"))) (fa "target" (EVar "target")) (fa "jsonMode" (EVar "jsonMode")) (fa "link" (EVar "link")) (fa "served" (EApp (EApp (EApp (EVar "servedFor") (EVar "drive")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "eaStdlibDecls"))) (EFieldAccess (EVar "front") "foDriven")))) (ELam (PWild) (EApp (EVar "programFrom") (EApp (EVar "frontOf") (EVar "CheckAll"))))))))) (DoLet false true (PVar "execute") (ELam ((PVar "warnings")) (EBlock (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "allocCheck") (EApp (EVar "allocSnap") (ELit LUnit))) (DoLet false false (PVar "opCheck") (EApp (EVar "opSnap") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfTLoad"))) (EVar "target"))) (DoExpr (EMatch (EApp (EVar "programFrom") (EVar "front")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "rejected") (EVar "msg"))) (arm (PCon "Ok" (PVar "executed")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishRun") (EVar "options")) (EVar "executed")) (EApp (EVar "last") (EVar "mods"))) (EVar "warnings")) (EVar "runAbort")) (EVar "runAbortJson")) (EApp (EApp (EApp (EVar "runEvalPerf") (EVar "perfOn")) (EVar "target")) (EApp (EApp (EApp (EApp (EVar "PerfMarks") (EVar "perfT0")) (EVar "perfTCheck")) (EVar "allocCheck")) (EVar "opCheck")))))))))) (DoExpr (EMatch (EVar "modsWithPath") (arm (PList (PVar "only")) () (EBlock (DoLet false false (PVar "tsrc") (EIf (EVar "isStdin") (EVar "stdinText") (EApp (EVar "readFileSafe") (EVar "target")))) (DoLet false false (PVar "diags") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags")) (EFieldAccess (EVar "front") "foDriven")) (arm (PTuple (PList) (PCon "Some" (PVar "analysis"))) () (EBlock (DoLet false false (PVar "residual") (EFieldAccess (EFieldAccess (EVar "analysis") "eaElab") "erResidual")) (DoExpr (EMatch (EApp (EVar "isNone") (EFieldAccess (EVar "report") "trChecked")) (arm (PCon "True") () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "rejectedJson") (EApp (EApp (EApp (EVar "residualFiles") (EVar "target")) (EVar "pathMap")) (EVar "residual")))) (arm (PCon "False") () (EApp (EVar "rejected") (EApp (EApp (EApp (EVar "residualOrGeneric") (EVar "pathMap")) (EVar "target")) (EVar "residual")))))) (arm (PCon "False") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTargetGate") (EVar "terms")) (EVar "jsonMode")) (ELam ((PVar "t")) (EVar "t"))) (EVar "target")) (EVar "pathMap")) (EVar "mods")) (EVar "analysis"))) (DoExpr (EApp (EVar "execute") (EApp (EApp (EApp (EVar "filesWithWarnings") (EVar "tsrc")) (EFieldAccess (EVar "only") "path")) (EVar "diags")))))))))) (arm (PTuple (PVar "errs") PWild) () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "rejectedJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (EVar "tsrc")) (fa "diags" (EVar "diags"))))))) (arm (PCon "False") () (EApp (EVar "rejected") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "tsrc"))) (EFieldAccess (EVar "only") "path"))) (EVar "errs"))))))))))) (arm PWild () (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "rejectedJson") (EApp (EApp (EVar "map") (EApp (EVar "relFileDiags") (EVar "root"))) (EApp (EVar "resolveErrorFiles") (EFieldAccess (EVar "front") "foDiags"))))) (arm (PCon "False") () (EApp (EVar "rejected") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))))) (arm (PCon "Some" (PVar "analysis")) () (EBlock (DoLet false false (PVar "residual") (EFieldAccess (EFieldAccess (EVar "analysis") "eaElab") "erResidual")) (DoLet false false (PVar "foreignOf") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "foreignFiles") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "modsWithPath")))) (DoExpr (EMatch (EApp (EApp (EVar "locatedProjectDiags") (EVar "foreignOf")) (EFieldAccess (EVar "front") "foDiags")) (arm (PTuple (PCon "Some" (PVar "errText")) PWild PWild) () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EApp (EVar "relFileDiags") (EVar "root"))) (EApp (EApp (EVar "filter") (EVar "hasDiags")) (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EFieldAccess (EVar "front") "foDiags"))))) (DoExpr (EApp (EVar "rejectedJson") (EVar "files"))))) (arm (PCon "False") () (EApp (EVar "rejected") (EVar "errText"))))) (arm (PTuple (PCon "None") (PVar "projWarns") PWild) () (EMatch (EApp (EVar "isNone") (EFieldAccess (EVar "report") "trChecked")) (arm (PCon "True") () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "rejectedJson") (EApp (EApp (EVar "map") (EApp (EVar "relFileDiags") (EVar "root"))) (EApp (EApp (EApp (EVar "residualFiles") (EVar "target")) (EVar "pathMap")) (EVar "residual"))))) (arm (PCon "False") () (EApp (EVar "rejected") (EApp (EApp (EApp (EVar "residualOrGeneric") (EVar "pathMap")) (EVar "target")) (EVar "residual")))))) (arm (PCon "False") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTargetGate") (EVar "terms")) (EVar "jsonMode")) (EApp (EVar "relFileDiags") (EVar "root"))) (EVar "target")) (EVar "pathMap")) (EVar "mods")) (EVar "analysis"))) (DoExpr (EApp (EVar "execute") (EVar "projWarns")))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true) (mem "runEngine" false) (mem "runArgvFilter" false) (mem "runTargetFlag" false) (mem "runFlagGiven" false) (mem "runPolicyFlag" false) (mem "misplacedFlagNote" false))))
(DUse false (UseGroup ("tools" "run_finish") ((mem "finishRun" false) (mem "refuseMain" false) (mem "RunOptions" true) (mem "checkedRunProgram" false))))
(DUse false (UseGroup ("tools" "run_cache") ((mem "CachedRun" true) (mem "runCacheDir" false) (mem "runCacheKey" false) (mem "framedFields" false) (mem "binaryIdentity" false) (mem "readCachedRun" false) (mem "writeCachedRun" false) (mem "machinePlaces" false))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "PreparedVm" true) (mem "runPreparedVm" false))))
(DUse false (UseGroup ("tools" "vm_test_probe") ((mem "executeVmProbe" false) (mem "saveVmProbe" false))))
(DUse false (UseGroup ("tools" "run_drive") ((mem "RunDrive" true) (mem "DriveFacts" true) (mem "runDriveFor" false) (mem "runLinkVerdict" false) (mem "servedFor" false) (mem "seedRun" false) (mem "elaborateRun" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "SyntaxPart" true))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "reportStaleLine" false) (mem "interfacesDisabled" false) (mem "stdlibModuleParser" false) (mem "stdlibPartParser" false) (mem "readAsLoaded" false) (mem "noticeOnce" false) (mem "newPartLoad" false) (mem "wholeAfter" false) (mem "noStoredHeads" false) (mem "partialPaths" false) (mem "loadsStdlibModule" false) (mem "packageSourceDigests" false) (mem "preludeSourceHash" false) (mem "staleLinesReported" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinNl" false) (mem "endsWith" false) (mem "lookupAssoc" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClasses" true) (mem "TrustClass" true))))
(DUse false (UseGroup ("support" "opcount") ((mem "setOpCounting" false) (mem "opSnap" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false) (mem "emitPhaseAO" false) (mem "allocSnap" false) (mem "emitTotal" false) (mem "perfArm" false) (mem "emitAbortTotal" false) (mem "perfSinkOn" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "runProfile" false) (mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "RunTerms" true) (mem "RunAsker" true) (mem "runRefusal" false) (mem "ppTargetDiag" false) (mem "foldTargetDiags" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "PolicySource" true))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "RunPolicy" false) (mem "labelRemarks" false) (mem "readPolicy" false) (mem "policyFileBounds" false) (mem "policyRemarks" false) (mem "ledReadRemarks" false) (mem "loadedRemarks" false) (mem "machineRemarks" false) (mem "absoluteIn" false) (mem "policyProfile" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "unknownFlagMessage" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "SiblingPair" true))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesUsing" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false) (mem "readStdinProgram" false) (mem "stdinReadOverride" false) (mem "typedFile" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "idAndDecls" false) (mem "idAndPath" false) (mem "moduleNameOf" false) (mem "LoadedDecls" true) (mem "loadedSourceOf" false) (mem "loadedSourceDigest" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "projectTrust" false) (mem "heldTrust" false) (mem "foreignFiles" false) (mem "heldEntryTrust" false) (mem "stdlibOwnership" false) (mem "scratchOwnership" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "noteStandIn" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readTargetE" false) (mem "stdinPath" false) (mem "unreadableLine" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "loadFailureDiags" false) (mem "loadFailureText" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "hasDiags" false) (mem "preludeDriveInputs" false) (mem "frontEnd" false) (mem "frontNamedProgram" false) (mem "FrontInput" true) (mem "FrontPolicy" true) (mem "FrontOutput" true) (mem "noStoredModules" false) (mem "Diag" true) (mem "Severity" true) (mem "mkDiag" false) (mem "emitOverrideNotes" false) (mem "siblingPairsOf" false) (mem "diagIsError" false) (mem "diagIsWarn" false) (mem "sourceReadDiag" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "diagOfTypeError" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "ppDiagBuckets" false) (mem "srcLinesArr" false) (mem "readFileSafe" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "flushRunEnvelope" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "readDiagSrc" false) (mem "residualOrGeneric" false) (mem "relFileDiags" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainEntryError" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "siblingPairsAt" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "withModulesHelp" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "modulePathMap" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "pendingRunDiags" false))))
(DUse false (UseGroup ("eval" "host_externs") ((mem "progArgsRef" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "EntryAnalysis" true))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "deferredInto" false) (mem "takeShippedPrelude" false) (mem "reportShippedHeaders" false) (mem "dieMsg" false) (mem "runAbort" false) (mem "orExit" false) (mem "locatedProjectDiags" false))))
(DTypeSig true "runHelpText" (TyCon "String"))
(DFunDef false "runHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka run — Type-check and run a program (interpreter)\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka run [--json] [--allow-internal] [--release] [--engine eval|vm] [--policy <file> [--no-confine]] <file.mdk | -> [args...]\n")) (ELit (LString "\n")) (ELit (LString "  --json            emit the Diag JSON envelope on stderr instead of human\n")) (ELit (LString "                    text, for a runtime panic, a program that cannot be read,\n")) (ELit (LString "                    parsed, loaded or checked, or a warning in the program. A clean run emits no\n")) (ELit (LString "                    envelope at all, and the warnings of a library the\n")) (ELit (LString "                    program imports are left to `medaka check --json`.\n")) (ELit (LString "                    A usage error (a bad flag, a policy that cannot be read)\n")) (ELit (LString "                    prints human text on stderr and exits 1 with no envelope.\n")) (ELit (LString "  --engine <name>   vm (default) or eval (tree-walking interpreter)\n")) (ELit (LString "  --policy <file>   hold the run to the policy in <file>: a TOML file whose\n")) (ELit (LString "                    [agent.capabilities] table has one key per effect label\n")) (ELit (LString "                    the program may perform (`Stdout = true`, `Exec = [\"git\"]`).\n")) (ELit (LString "                    A program whose `main` performs more is refused before\n")) (ELit (LString "                    any of it runs, with the effect and the calls that reach\n")) (ELit (LString "                    it. Under a policy that grants `Exec`, `runCommand` and\n")) (ELit (LString "                    `runCommandBatch` start subprocesses; without one, `run`\n")) (ELit (LString "                    refuses a program that reaches them.\n")) (ELit (LString "                    On Linux the kernel is given the policy too (Landlock),\n")) (ELit (LString "                    and holds the run and every program it starts to the\n")) (ELit (LString "                    files, programs and network the policy grants. A kernel\n")) (ELit (LString "                    without Landlock refuses the run. A held run gets a\n")) (ELit (LString "                    temporary directory of its own, which TMPDIR names and\n")) (ELit (LString "                    which is removed when the run ends.\n")) (ELit (LString "  --no-confine      with --policy: do not give the policy to the kernel. The\n")) (ELit (LString "                    run is still checked call by call; a program it starts\n")) (ELit (LString "                    is then held by nothing.\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --target <name>   target profile `main` must also fit; every run is\n")) (ELit (LString "                    checked against eval/run (default: [target] profile in\n")) (ELit (LString "                    medaka.toml)\n")) (ELit (LString "  --release         accepted, ignored — the interpreter has no release mode.\n")) (ELit (LString "                    There is no `build --release`; a native build is always\n")) (ELit (LString "                    optimized. Kept so a `--release` in a shared script does\n")) (ELit (LString "                    not make `medaka run` fail.\n")) (ELit (LString "\n")) (ELit (LString "`run` checks the source and executes it on the bytecode VM by default.\n")) (ELit (LString "Use `medaka build` to compile a native executable for repeated runs.\n")) (ELit (LString "A VM run keeps the bytecode it prepared in the cache directory, so the next\n")) (ELit (LString "run of an unchanged program does not check it again. MEDAKA_NO_RUN_CACHE=1\n")) (ELit (LString "turns that off.\n")) (ELit (LString "\n")) (ELit (LString "Args after <file.mdk> are passed through to the program's own `args`. A\n")) (ELit (LString "`--policy`, `--no-confine` or `--engine` among them is noted on stderr, unless\n")) (ELit (LString "a `--` stands before it.\n")) (ELit (LString "`medaka run -` reads the program from standard input (a heredoc), so the\n")) (ELit (LString "program's own `readAll`/`readLine` see end-of-file; a script that is also a\n")) (ELit (LString "filter must be run from a file. Imports resolve against the current directory.\n")) (ELit (LString "Inline-eval (`-e <expr>`) is NOT supported; use `medaka run -` and a heredoc.\n")))))
(DTypeSig false "runArgSpec" (TyCon "ArgSpec"))
(DFunDef false "runArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "run"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope on stderr"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--release")))) (ELit (LString "accepted and ignored by both interpreters"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile `main` must also fit"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--engine")))) (ELit (LString "eval|vm"))) (ELit (LString "interpreter engine (default: vm)"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "policy the program's effects must fit"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--no-confine")))) (ELit (LString "with --policy, do not give the policy to the kernel"))))))
(DData Private "PerfMarks" () ((variant "PerfMarks" (ConNamed (field "marksStart" (TyCon "Float")) (field "marksCheck" (TyCon "Float")) (field "marksAlloc" (TyCon "Float")) (field "marksOps" (TyCon "Int"))))) ())
(DTypeSig false "runEvalPerf" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "PerfMarks") (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runEvalPerf" ((PVar "perfOn") (PVar "target") (PVar "marks") PWild) (EBlock (DoLet false false (PVar "perfTEval") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPhaseAO") (EVar "perfOn")) (ELit (LString "eval"))) (EBinOp "-" (EVar "perfTEval") (EFieldAccess (EVar "marks") "marksCheck"))) (EBinOp "-" (EApp (EVar "allocSnap") (ELit LUnit)) (EFieldAccess (EVar "marks") "marksAlloc"))) (EVar "target")) (EBinOp "-" (EApp (EVar "opSnap") (ELit LUnit)) (EFieldAccess (EVar "marks") "marksOps")))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTEval") (EFieldAccess (EVar "marks") "marksStart"))))))
(DTypeSig false "runTargetGate" (TyFun (TyCon "RunTerms") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "FileDiags") (TyCon "FileDiags")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "EntryAnalysis") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "runTargetGate" ((PVar "terms") (PVar "jsonMode") (PVar "rel") (PVar "target") (PVar "pathMap") (PVar "mods") (PVar "analysis")) (EBlock (DoLet false false (PVar "startable") (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EApp (EVar "isNone") (EApp (EVar "mainEntryError") (EVar "edecls")))) (arm (PCon "None") () (EVar "False")))) (DoLet false false (PVar "refusal") (EIf (EVar "startable") (EApp (EApp (EApp (EApp (EVar "runRefusal") (EVar "terms")) (EVar "target")) (EVar "pathMap")) (EFieldAccess (EVar "analysis") "eaTarget")) (EListLit))) (DoExpr (EMatch (EVar "refusal") (arm (PList) () (ELit LUnit)) (arm (PVar "ds") () (EBlock (DoLet false false (PVar "src") (EApp (EVar "readFileSafe") (EVar "target"))) (DoExpr (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "runAbortJson") (EApp (EApp (EMethodRef "map") (EVar "rel")) (EApp (EApp (EApp (EApp (EVar "foldTargetDiags") (EVar "target")) (EVar "src")) (EVar "ds")) (EListLit))))) (arm (PCon "False") () (EApp (EVar "runAbort") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppTargetDiag") (EVar "target")) (EVar "src"))) (EVar "ds")))))))))))))
(DTypeSig false "runAbortJson" (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runAbortJson" ((PVar "files")) (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingRunDiags")) (EApp (EApp (EMethodRef "filter") (EVar "hasDiags")) (EVar "files")))) (DoExpr (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig false "resolveErrorFiles" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags")))))
(DFunDef false "resolveErrorFiles" ((PList)) (EListLit))
(DFunDef false "resolveErrorFiles" ((PCons (PTuple PWild (PList)) (PVar "rest"))) (EApp (EVar "resolveErrorFiles") (EVar "rest")))
(DFunDef false "resolveErrorFiles" ((PCons (PTuple (PVar "file") (PVar "diags")) (PVar "rest"))) (EBinOp "::" (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EApp (EVar "readFileSafe") (EVar "file"))) (fa "diags" (EVar "diags")))) (EApp (EVar "resolveErrorFiles") (EVar "rest"))))
(DTypeSig false "genericResidualDiag" (TyFun (TyCon "String") (TyCon "Diag")))
(DFunDef false "genericResidualDiag" ((PVar "target")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "TResidual")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type error in ")) (EVar "target")) (ELit (LString ", detected during elaboration; no located diagnostic is available,"))) (ELit (LString " and `medaka check` may not report it")))) (EVar "None")))
(DTypeSig false "residualFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags")))))))
(DFunDef false "residualFiles" ((PVar "entryFile") PWild (PList)) (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "entryFile")) (fa "source" (EApp (EVar "readFileSafe") (EVar "entryFile"))) (fa "diags" (EListLit (EApp (EVar "genericResidualDiag") (EVar "entryFile"))))))))
(DFunDef false "residualFiles" ((PVar "entryFile") (PVar "pathMap") (PCons (PTuple (PVar "mid") (PVar "d")) (PVar "rest"))) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "optionOr") (EVar "entryFile")) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "pathMap")))) (DoExpr (EBinOp "::" (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EApp (EVar "readFileSafe") (EVar "file"))) (fa "diags" (EListLit (EApp (EVar "diagOfTypeError") (EVar "d")))))) (EApp (EApp (EApp (EVar "residualFiles") (EVar "entryFile")) (EVar "pathMap")) (EVar "rest"))))))
(DTypeSig false "filesWithWarnings" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "FileDiags"))))))
(DFunDef false "filesWithWarnings" ((PVar "src") (PVar "file") (PVar "diags")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EVar "diags")) (arm (PList) () (EListLit)) (arm (PVar "ws") () (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "file")) (fa "source" (EVar "src")) (fa "diags" (EVar "ws"))))))))
(DData Private "RunInvocation" () ((variant "UserRun" (ConPos)) (variant "ProbeBuild" (ConNamed (field "heldTo" (TyApp (TyCon "Option") (TyCon "PolicySource"))) (field "sourceTarget" (TyCon "String")) (field "extraRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "output" (TyCon "String"))))) ())
(DTypeSig true "runVmProbeCmd" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))
(DFunDef false "runVmProbeCmd" (PWild (PCons (PLit (LString "run")) (PCons (PVar "path") (PCons (PVar "token") (PVar "arguments"))))) (EMatch (EApp (EApp (EApp (EVar "executeVmProbe") (EVar "path")) (EVar "token")) (EVar "arguments")) (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "runAbort") (EBinOp "++" (ELit (LString "VM test probe: ")) (EVar "reason"))))))
(DFunDef false "runVmProbeCmd" ((PVar "sources") (PCons (PLit (LString "build-held")) (PCons (PVar "file") (PCons (PVar "text") (PCons (PVar "entry") (PCons (PVar "output") (PCons (PVar "target") (PVar "roots")))))))) (EBlock (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EApp (EVar "installedRoot") (ELit LUnit)) (ELit (LString "/stdlib")))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "heldEntryTrust") (EVar "target")) (EVar "stdlibDir"))) (DoLet false false (PVar "allowed") (EIf (EFieldAccess (EVar "trust") "etTrusted") (EListLit (ELit (LString "--allow-internal"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "runInvocation") (ERecordCreate "ProbeBuild" ((fa "heldTo" (EApp (EVar "Some") (ERecordCreate "PolicySource" ((fa "psFile" (EVar "file")) (fa "psText" (EVar "text")))))) (fa "sourceTarget" (EVar "target")) (fa "extraRoots" (EVar "roots")) (fa "output" (EVar "output"))))) (EVar "sources")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "--engine")) (ELit (LString "vm"))) (EVar "allowed")) (EListLit (EVar "entry")))))))
(DFunDef false "runVmProbeCmd" ((PVar "sources") (PCons (PLit (LString "build")) (PCons (PVar "entry") (PCons (PVar "output") (PCons (PVar "target") (PVar "roots")))))) (EApp (EApp (EApp (EVar "runInvocation") (ERecordCreate "ProbeBuild" ((fa "heldTo" (EVar "None")) (fa "sourceTarget" (EVar "target")) (fa "extraRoots" (EVar "roots")) (fa "output" (EVar "output"))))) (EVar "sources")) (EListLit (ELit (LString "--engine")) (ELit (LString "vm")) (ELit (LString "--allow-internal")) (EVar "entry"))))
(DFunDef false "runVmProbeCmd" (PWild PWild) (EApp (EVar "runAbort") (ELit (LString "medaka test --vm-probe: invalid worker arguments"))))
(DTypeSig true "runRunCmd" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))
(DFunDef false "runRunCmd" () (EApp (EVar "runInvocation") (EVar "UserRun")))
(DTypeSig true "readPolicyFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "readPolicyFile" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the policy ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "reason")))) (ELit (LString ""))))) (DoExpr (ELit (LString "")))))))
(DData Private "RunSlotFacts" () ((variant "RunSlotFacts" (ConNamed (field "slotFlags" (TyApp (TyCon "List") (TyCon "String"))) (field "slotPolicy" (TyApp (TyCon "Option") (TyCon "String"))) (field "slotTarget" (TyCon "String")) (field "slotStdlib" (TyCon "String")) (field "slotRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "slotSourcesMatch" (TyCon "Bool")) (field "slotPrelude" (TyCon "PreludeInputs")) (field "slotModules" (TyApp (TyCon "List") (TyCon "LoadedDecls"))) (field "slotTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "slotClasses" (TyCon "TrustClasses")) (field "slotFlatStdlib" (TyCon "Bool")) (field "slotOwnedStdlib" (TyApp (TyCon "List") (TyCon "String"))) (field "slotSiblings" (TyApp (TyCon "List") (TyCon "SiblingPair")))))) ())
(DTypeSig false "replayedRun" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "replayedRun" (PWild) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STAGE_COUNTS"))) (ELit (LString ""))) (ELit (LString ""))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_VM_LINK_REPORT"))) (ELit (LString ""))) (ELit (LString "")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_VM_LISTING"))) (ELit (LString ""))) (ELit (LString "")))) (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile")))) (EBinOp "==" (EUnOp "!" (EVar "staleLinesReported")) (ELit (LInt 0)))))
(DTypeSig false "runSlot" (TyFun (TyCon "RunSlotFacts") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "runSlot" ((PVar "facts")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runCacheDir") (ELit LUnit))) (ELam ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "binaryIdentity") (ELit LUnit))) (ELam ((PVar "binary")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "moduleField")) (EFieldAccess (EVar "facts") "slotModules"))) (ELam ((PVar "modules")) (EIf (EApp (EVar "replayedRun") (ELit LUnit)) (EApp (EVar "Some") (ETuple (EVar "dir") (EApp (EVar "runCacheKey") (EListLit (EVar "binary") (EApp (EVar "framedFields") (EFieldAccess (EVar "facts") "slotFlags")) (EApp (EVar "framedFields") (EMatch (EFieldAccess (EVar "facts") "slotPolicy") (arm (PCon "Some" (PVar "text")) () (EListLit (EVar "text"))) (arm (PCon "None") () (EListLit)))) (EFieldAccess (EVar "facts") "slotTarget") (EFieldAccess (EVar "facts") "slotStdlib") (EApp (EVar "framedFields") (EFieldAccess (EVar "facts") "slotRoots")) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_VM_LINK"))) (ELit (LString ""))) (EApp (EVar "boolField") (EApp (EVar "interfacesDisabled") (ELit LUnit))) (EApp (EVar "boolField") (EFieldAccess (EVar "facts") "slotSourcesMatch")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EFieldAccess (EVar "facts") "slotPrelude") "pnRuntimeSrc")) (EApp (EVar "preludeSourceHash") (EFieldAccess (EFieldAccess (EVar "facts") "slotPrelude") "pnCoreSrc")) (EApp (EVar "framedFields") (EVar "modules")) (EApp (EVar "framedFields") (EFieldAccess (EVar "facts") "slotTrusted")) (EApp (EVar "classesField") (EFieldAccess (EVar "facts") "slotClasses")) (EApp (EVar "boolField") (EFieldAccess (EVar "facts") "slotFlatStdlib")) (EApp (EVar "framedFields") (EFieldAccess (EVar "facts") "slotOwnedStdlib")) (EApp (EVar "framedFields") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "pair")) (EListLit (EFieldAccess (EVar "pair") "spSibling") (EFieldAccess (EVar "pair") "spSubject")))) (EFieldAccess (EVar "facts") "slotSiblings"))))))) (EVar "None")))))))))
(DTypeSig false "moduleField" (TyFun (TyCon "LoadedDecls") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "moduleField" ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (EApp (EVar "framedFields") (EListLit (EFieldAccess (EVar "m") "modId") (EFieldAccess (EVar "m") "path") (EApp (EApp (EVar "loadedSourceDigest") (EFieldAccess (EVar "m") "path")) (EVar "src")))))) (EApp (EVar "loadedSourceOf") (EFieldAccess (EVar "m") "path"))))
(DTypeSig false "boolField" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "boolField" ((PVar "flag")) (EIf (EVar "flag") (ELit (LString "1")) (ELit (LString "0"))))
(DTypeSig false "classesField" (TyFun (TyCon "TrustClasses") (TyCon "String")))
(DFunDef false "classesField" ((PCon "TrustClasses" (PVar "entry") (PVar "dependencies"))) (EBlock (DoLet false false (PVar "entryClass") (EMatch (EVar "entry") (arm (PCon "TrustOwnProject") () (ELit (LString "own"))) (arm (PCon "TrustDependency") () (ELit (LString "dependency"))) (arm (PCon "TrustNoProject") () (ELit (LString "none"))) (arm (PCon "TrustWorkingDirectory") () (ELit (LString "cwd"))) (arm (PCon "TrustNoFile") () (ELit (LString "text"))) (arm (PCon "TrustHeld") () (ELit (LString "held"))))) (DoExpr (EApp (EVar "framedFields") (EBinOp "::" (EVar "entryClass") (EApp (EVar "omKeys") (EVar "dependencies")))))))
(DTypeSig false "keptRun" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "CachedRun")))))
(DFunDef false "keptRun" ((PVar "slot")) (EApp (EApp (EVar "$core.andThen") (EVar "slot")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "dir") (PVar "key")) () (EApp (EApp (EVar "readCachedRun") (EVar "dir")) (EVar "key")))))))
(DTypeSig false "runKept" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CachedRun") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))
(DFunDef false "runKept" ((PVar "confine") (PVar "arguments") (PVar "kept")) (EBlock (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "kept") "warnings") (ELit (LString ""))) (EApp (EVar "ePutStr") (EFieldAccess (EVar "kept") "warnings")) (ELit LUnit))) (DoLet false false (PVar "prepared") (ERecordCreate "PreparedVm" ((fa "entry" (EFieldAccess (EVar "kept") "entry")) (fa "bytes" (EFieldAccess (EVar "kept") "object"))))) (DoExpr (EApp (EVar "confine") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared")) (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "runAbort") (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))))))))
(DTypeSig false "keepRun" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "keepRun" ((PCon "None") PWild PWild) (ELit LUnit))
(DFunDef false "keepRun" ((PCon "Some" (PTuple (PVar "dir") (PVar "key"))) (PVar "warnings") (PVar "prepared")) (EIf (EBinOp "==" (EUnOp "!" (EVar "staleLinesReported")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "writeCachedRun") (EVar "dir")) (EVar "key")) (ERecordCreate "CachedRun" ((fa "entry" (EFieldAccess (EVar "prepared") "entry")) (fa "warnings" (EVar "warnings")) (fa "object" (EFieldAccess (EVar "prepared") "bytes"))))) (ELit LUnit)))
(DTypeSig false "remarkPolicy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "remarkPolicy" ((PVar "entry") (PVar "policy")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "policyRemarks") (EVar "absolute")) (EVar "entry")) (EVar "policy")) (EApp (EApp (EVar "ledReadRemarks") (EVar "absolute")) (EVar "policy"))) (EApp (EApp (EApp (EVar "machineRemarks") (EVar "absolute")) (EApp (EVar "machinePlaces") (ELit LUnit))) (EVar "policy")))))))
(DTypeSig true "remarkJudged" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "RunPolicy") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "remarkJudged" ((PVar "entry") (PVar "modules") (PVar "policy")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "policyRemarks") (EVar "absolute")) (EApp (EVar "Some") (EVar "entry"))) (EVar "policy")) (EApp (EApp (EVar "ledReadRemarks") (EVar "absolute")) (EVar "policy"))) (EApp (EApp (EVar "labelRemarks") (EVar "modules")) (EVar "policy")))))))
(DTypeSig false "remarkLoaded" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "remarkLoaded" ((PVar "entry") (PVar "paths") (PVar "policy")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "/=" (EApp (EVar "absolute") (EVar "path")) (EApp (EVar "absolute") (EVar "entry"))))) (EVar "paths"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "loadedRemarks") (EVar "absolute")) (EVar "others")) (EVar "policy"))))))
(DTypeSig false "manifestsOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "manifestsOf" ((PVar "roots")) (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (ELam ((PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka.toml"))))) (EVar "roots")))))
(DExtern false "medakaConfineRun" (TyFun (TyCon "String") (TyEffect ((atom "FFI" "c")) None (TyCon "String"))))
(DTypeSig false "confineRun" (TyFun (TyCon "RunPolicy") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "confineRun" ((PVar "policy")) (EMatch (EApp (EVar "policyProfile") (EVar "policy")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "profile")) () (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "medakaConfineRun") (EVar "profile"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "outcome") (ELit (LString ""))) (EBinOp "==" (EVar "outcome") (ELit (LString "elsewhere")))) (ELit LUnit) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "none"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: this kernel has no Landlock, so it cannot hold the run and the programs it starts to `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "old"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: this kernel's Landlock is older than Linux 6.2 and cannot keep a started program from emptying a file, so it cannot hold the run to `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "filter"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: nothing here installs a system call filter (valgrind is running the program, or the kernel has no seccomp), so the kernel cannot hold the run and the programs it starts to `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "processor"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: Medaka has no system call filter for this processor, so it cannot hold the run and the programs it starts to `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EIf (EBinOp "==" (EVar "outcome") (ELit (LString "deep"))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the kernel stacks sixteen profiles and this run is started inside that many, so it cannot add `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`; `--no-confine` runs the program checked call by call alone")))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: the kernel did not take the profile of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "outcome"))) (ELit (LString "")))))))))))))))
(DExtern false "medakaConfineTemp" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "String"))))
(DTypeSig false "prepareRunTemp" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))
(DFunDef false "prepareRunTemp" ((PLit LUnit)) (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "medakaConfineTemp") (ELit LUnit))) (DoExpr (EIf (EBinOp "/=" (EVar "outcome") (ELit (LString ""))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the run got no temporary directory of its own: ")) (EApp (EVar "$core.display") (EVar "outcome"))) (ELit (LString "; `TMPDIR` names where it is made, and `--no-confine` runs the program without one")))) (ELit LUnit)))))
(DTypeSig false "runInvocation" (TyFun (TyCon "RunInvocation") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))
(DFunDef false "runInvocation" ((PVar "invocation") (PVar "sourcesMatch") (PVar "argv")) (EBlock (DoLet false false (PVar "run") (EApp (EApp (EApp (EVar "prepareInvocation") (EVar "invocation")) (EVar "sourcesMatch")) (EVar "argv"))) (DoExpr (EApp (EVar "run") (ELit LUnit)))))
(DTypeSig false "prepareInvocation" (TyFun (TyCon "RunInvocation") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO" (atom "FFI" "c")) None (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))
(DFunDef false "prepareInvocation" ((PVar "invocation") (PVar "sourcesMatch") (PVar "argv")) (EBlock (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoExpr (EApp (EVar "setOpCounting") (EVar "perfOn"))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--json"))) (EVar "argv"))) (DoLet false false (PVar "engine") (EMatch (EApp (EVar "runEngine") (EVar "argv")) (arm (PCon "Ok" (PVar "engine")) () (EVar "engine")) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EVar "runAbort") (EVar "reason"))) (DoExpr (EVar "EvalEngine")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "perfSinkOn")) (EBinOp "&&" (EVar "jsonMode") (EVar "perfOn")))) (DoLet false true (PVar "rejected") (ELam ((PVar "message")) (ELam (PWild) (EApp (EVar "runAbort") (EVar "message"))))) (DoLet false true (PVar "rejectedJson") (ELam ((PVar "files")) (ELam (PWild) (EApp (EVar "runAbortJson") (EVar "files"))))) (DoExpr (EMatch (EApp (EVar "runArgvFilter") (EVar "argv")) (arm (PList) () (EApp (EVar "rejected") (ELit (LString "usage: medaka run [--json] [--allow-internal] [--release] [--target <profile>] [--engine eval|vm] [--policy <file> [--no-confine]] <file.mdk | -> [args...]")))) (arm (PCons (PVar "target") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "target") (ELit (LString "-"))) (EBinOp ">" (EApp (EVar "stringLength") (EVar "target")) (ELit (LInt 0)))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "target")) (ELit (LString "-")))))) (EApp (EVar "rejected") (EApp (EApp (EVar "unknownFlagMessage") (EVar "runArgSpec")) (EVar "target")))) (arm (PCons (PVar "target") PWild) ((GBool (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "target"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "target"))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "target")))))) (EMatch (ETuple (EVar "jsonMode") (EApp (EVar "readTargetE") (EVar "target"))) (arm (PTuple (PCon "True") (PCon "Err" (PVar "why"))) () (EApp (EVar "rejectedJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EApp (EVar "sourceReadDiag") (EVar "target")) (EVar "why"))))))))) (arm PWild () (EApp (EVar "rejected") (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (ELit (LString "error: no such file: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))))))) (arm (PCons (PVar "target") PWild) ((GBool (EBinOp "==" (EVar "target") (EVar "stdinEntry")))) (EApp (EVar "rejected") (ELit (LString "error: `<stdin>` is not a file; use `medaka run -` to read the program from standard input")))) (arm (PCons (PVar "rawTarget") (PVar "progArgs")) () (EBlock (DoLet false false (PVar "isStdin") (EBinOp "||" (EBinOp "==" (EVar "rawTarget") (ELit (LString "-"))) (EBinOp "==" (EVar "rawTarget") (EVar "stdinPath")))) (DoLet false false (PVar "target") (EIf (EVar "isStdin") (EVar "stdinEntry") (EApp (EVar "typedFile") (EVar "rawTarget")))) (DoLet false false (PVar "stdinText") (EIf (EVar "isStdin") (EApp (EVar "orExit") (EApp (EVar "readStdinProgram") (ELit LUnit))) (ELit (LString "")))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EApp (EVar "runTargetFlag") (EVar "argv"))) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "extra") (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EListLit)) (arm (PRec "ProbeBuild" ((rf "extraRoots" None)) false) () (EVar "extraRoots")))) (DoLet false false (PVar "roots") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EVar "extra")) (EListLit (EVar "stdlibDir")))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--allow-internal"))) (EVar "argv"))) (DoLet false false (PVar "policy") (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ERecordCreate "PolicySource" ((fa "psFile" (EVar "path")) (fa "psText" (EApp (EVar "readPolicyFile") (EVar "path"))))))) (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EVar "runPolicyFlag") (EVar "argv")))))) (arm (PRec "ProbeBuild" ((rf "heldTo" None)) false) () (EVar "heldTo")))) (DoLet false false (PVar "terms") (ERecordCreate "RunTerms" ((fa "profile" (EApp (EVar "runProfile") (EUnOp "!" (EVar "selectedProfile")))) (fa "policy" (EApp (EApp (EMethodRef "map") (ELam ((PVar "source")) (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "error: the policy ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EApp (EVar "readPolicy") (EFieldAccess (EVar "source") "psFile")) (EFieldAccess (EVar "source") "psText")))))) (EVar "policy"))) (fa "vm" (EMatch (EVar "engine") (arm (PCon "VmEngine") () (EVar "True")) (arm (PCon "EvalEngine") () (EVar "False")))) (fa "asker" (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EVar "RunVerb")) (arm (PRec "ProbeBuild" ((rf "output" None)) false) () (EVar "TestVerb"))))))) (DoExpr (EMatch (ETuple (EVar "invocation") (EApp (EApp (EVar "misplacedFlagNote") (EVar "rawTarget")) (EVar "progArgs"))) (arm (PTuple (PCon "UserRun") (PCon "Some" (PVar "note"))) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))) (arm PWild () (ELit LUnit)))) (DoExpr (EMatch (ETuple (EVar "invocation") (EFieldAccess (EVar "terms") "policy")) (arm (PTuple (PCon "UserRun") (PCon "Some" (PVar "held"))) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EApp (EVar "remarkPolicy") (EIf (EVar "isStdin") (EVar "None") (EApp (EVar "Some") (EVar "target")))) (EVar "held"))) (arm PWild () (ELit LUnit)))) (DoLet false false (PVar "unconfined") (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--no-confine"))) (EVar "argv"))) (DoExpr (EMatch (EFieldAccess (EVar "terms") "policy") (arm (PCon "None") ((GBool (EVar "unconfined"))) (EApp (EVar "runAbort") (ELit (LString "medaka run: `--no-confine` goes with `--policy <file>`: without a policy the kernel is given nothing")))) (arm PWild () (ELit LUnit)))) (DoExpr (EMatch (ETuple (EVar "invocation") (EFieldAccess (EVar "terms") "policy")) (arm (PTuple (PCon "UserRun") (PCon "Some" PWild)) ((GBool (EApp (EVar "not") (EVar "unconfined")))) (EApp (EVar "prepareRunTemp") (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoLet false false (PVar "confine") (EMatch (ETuple (EVar "invocation") (EFieldAccess (EVar "terms") "policy")) (arm (PTuple (PCon "UserRun") (PCon "Some" (PVar "held"))) ((GBool (EApp (EVar "not") (EVar "unconfined")))) (ELam (PWild) (EApp (EVar "confineRun") (EVar "held")))) (arm PWild () (ELam (PWild) (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "progArgsRef")) (EVar "progArgs"))) (DoLet false false (PVar "prelude") (EApp (EVar "orExit") (EApp (EVar "readPreludeSources") (EVar "stdlibDir")))) (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoLet false false (PVar "tsrc") (EIf (EVar "isStdin") (EVar "stdinText") (EApp (EVar "readFileSafe") (EVar "target")))) (DoLet false false (PVar "readEntry") (EApp (EVar "stdinReadOverride") (EVar "stdinText"))) (DoLet false false (PVar "notice") (EApp (EVar "noticeOnce") (ELam ((PVar "msg")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "runAbort")) (EVar "None")) (EApp (EVar "Some") (EVar "msg")))))) (DoLet false false (PVar "parseModule") (EApp (EApp (EApp (EVar "stdlibModuleParser") (EApp (EVar "not") (EVar "jsonMode"))) (EVar "notice")) (EVar "prelude"))) (DoLet false false (PVar "cacheable") (EMatch (ETuple (EVar "invocation") (EVar "engine")) (arm (PTuple (PCon "UserRun") (PCon "VmEngine")) () (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EVar "jsonMode") (EVar "perfOn")) (EVar "isStdin")))) (arm PWild () (EVar "False")))) (DoLet false false (PVar "parts") (EApp (EVar "newPartLoad") (ELit LUnit))) (DoLet false false (PVar "probeParser") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "cacheable") (EApp (EVar "isSome") (EApp (EVar "runCacheDir") (ELit LUnit)))) (EApp (EVar "replayedRun") (ELit LUnit))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stdlibPartParser") (EIf (EApp (EVar "isSome") (EVar "policy")) (EVar "HeadsPart") (EVar "ImportsPart"))) (EVar "noStoredHeads")) (EVar "target")) (EVar "parts")) (EVar "notice")) (EVar "prelude")) (EVar "parseModule"))) (DoLet false true (PVar "loadWith") (ELam ((PVar "parser")) (ELam ((PVar "read")) (ELam ((PVar "first")) (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EVar "parser")) (EVar "read")) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EBlock (DoExpr (EApp (EApp (EVar "reportShippedHeaders") (EApp (EVar "deferredInto") (EVar "jsonMode"))) (EVar "prelude"))) (DoExpr (EMatch (EApp (EVar "readTargetE") (EVar "target")) (arm (PCon "Err" (PVar "why")) ((GBool (EBinOp "&&" (EVar "jsonMode") (EApp (EVar "not") (EVar "isStdin"))))) (EApp (EVar "runAbortJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EApp (EVar "sourceReadDiag") (EVar "target")) (EVar "why"))))))))) (arm (PCon "Err" (PCon "Some" (PVar "reason"))) ((GBool (EApp (EVar "fileExists") (EVar "target")))) (EApp (EVar "runAbort") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka run: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm PWild () (ELit LUnit)))) (DoExpr (EIf (EVar "jsonMode") (EBlock (DoLet false false (PVar "failed") (EApp (EApp (EApp (EApp (EApp (EVar "loadFailureDiags") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))) (DoExpr (EApp (EVar "runAbortJson") (EListLit (ERecordUpdate (EVar "failed") ((fa "diags" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "withModulesHelp") (EVar "stdlibDir")) (EVar "lerr"))) (EFieldAccess (EVar "failed") "diags"))))))))) (EApp (EVar "runAbort") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr"))))) (DoExpr (EApp (EVar "panic") (ELit (LString "unreachable")))))) (arm (PCon "Ok" (PTuple (PVar "mp") (PVar "notes"))) () (EBlock (DoExpr (EIf (EBinOp "&&" (EVar "first") (EApp (EVar "not") (EVar "jsonMode"))) (EApp (EVar "emitOverrideNotes") (EVar "notes")) (ELit LUnit))) (DoExpr (EVar "mp"))))))))) (DoLet false false (PVar "probed") (EApp (EApp (EApp (EVar "loadWith") (EVar "probeParser")) (EVar "readEntry")) (EVar "True"))) (DoLet false false (PVar "probedMods") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "probed"))) (DoExpr (EMatch (ETuple (EVar "invocation") (EApp (EVar "last") (EVar "probedMods"))) (arm (PTuple (PRec "ProbeBuild" ((rf "sourceTarget" None)) false) (PCon "Some" (PTuple (PVar "mid") PWild))) () (EApp (EApp (EApp (EVar "noteStandIn") (EVar "stdlibDir")) (EVar "mid")) (EVar "sourceTarget"))) (arm PWild () (ELit LUnit)))) (DoLet false false (PVar "pathMap") (EApp (EApp (EMethodRef "map") (EVar "idAndPath")) (EVar "probed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "pathMap"))) (DoExpr (EMatch (ETuple (EVar "invocation") (EFieldAccess (EVar "terms") "policy")) (arm (PTuple (PCon "UserRun") (PCon "Some" (PVar "held"))) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "remarkLoaded") (EVar "target")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "pathMap")) (EApp (EVar "manifestsOf") (EVar "roots")))) (EVar "held"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "warning: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EApp (EApp (EVar "labelRemarks") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EApp (EVar "moduleNameOf") (EVar "mid")) (EVar "decls")))) (EVar "probedMods"))) (EVar "held")))))) (arm PWild () (ELit LUnit)))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "entry")) (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "preludeModuleId")))) (EApp (EVar "last") (EVar "probedMods"))) (EApp (EApp (EApp (EApp (EApp (EVar "refuseMain") (EVar "target")) (EVar "jsonMode")) (EApp (EVar "last") (EVar "probedMods"))) (EVar "runAbort")) (EVar "runAbortJson")) (ELit LUnit))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EMatch (EVar "policy") (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "probedMods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "probedMods"))))) (DoLet false false (PVar "standsFor") (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EVar "None")) (arm (PRec "ProbeBuild" ((rf "sourceTarget" None)) false) () (EApp (EVar "Some") (EVar "sourceTarget"))))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "scratchOwnership") (EVar "stdlibDir")) (EVar "standsFor")) (EVar "probedMods")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "probedMods")))) (DoLet false false (PVar "siblings") (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "probed"))) (arm (PRec "ProbeBuild" ((rf "sourceTarget" None)) false) () (EApp (EApp (EApp (EVar "siblingPairsAt") (EVar "sourceTarget")) (EVar "roots")) (EVar "probed"))))) (DoLet false false (PVar "slot") (EIf (EVar "cacheable") (EApp (EVar "runSlot") (ERecordCreate "RunSlotFacts" ((fa "slotFlags" (EApp (EApp (EVar "take") (EBinOp "-" (EBinOp "-" (EApp (EMethodRef "length") (EVar "argv")) (EApp (EMethodRef "length") (EVar "progArgs"))) (ELit (LInt 1)))) (EVar "argv"))) (fa "slotPolicy" (EApp (EApp (EMethodRef "map") (ELam ((PVar "source")) (EFieldAccess (EVar "source") "psText"))) (EVar "policy"))) (fa "slotTarget" (EVar "target")) (fa "slotStdlib" (EVar "stdlibDir")) (fa "slotRoots" (EVar "roots")) (fa "slotSourcesMatch" (EVar "sourcesMatch")) (fa "slotPrelude" (EVar "prelude")) (fa "slotModules" (EVar "probed")) (fa "slotTrusted" (EVar "trusted")) (fa "slotClasses" (EVar "classes")) (fa "slotFlatStdlib" (EVar "flatStdlib")) (fa "slotOwnedStdlib" (EVar "ownedStdlib")) (fa "slotSiblings" (EVar "siblings"))))) (EVar "None"))) (DoExpr (EMatch (EApp (EVar "keptRun") (EVar "slot")) (arm (PCon "Some" (PVar "kept")) () (ELam (PWild) (EApp (EApp (EApp (EVar "runKept") (EVar "confine")) (EVar "progArgs")) (EVar "kept")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "modsWithPath") (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "partialPaths") (EVar "parts"))) (EVar "probed") (EApp (EApp (EApp (EVar "loadWith") (EApp (EApp (EVar "wholeAfter") (EVar "parts")) (EVar "parseModule"))) (EApp (EApp (EVar "readAsLoaded") (EVar "probed")) (EVar "readEntry"))) (EVar "False")))) (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (DoLet false false (PVar "rtD") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreD") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (DoLet false false (PVar "modsD") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "ds"))) (ETuple (EVar "mid") (EApp (EApp (EVar "desugarIn") (EVar "mid")) (EVar "ds"))))) (EVar "mods"))) (DoExpr (EApp (EApp (EVar "takeShippedPrelude") (EApp (EVar "deferredInto") (EVar "jsonMode"))) (EVar "prelude"))) (DoLet false false (PVar "inputs") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "preludeDriveInputs") (EUnOp "!" (EVar "selectedProfile"))) (EVar "rsrc")) (EVar "csrc")) (EVar "flatStdlib")) (EVar "ownedStdlib")) (EVar "siblings"))) (DoLet false false (PVar "link") (EApp (EApp (EApp (EVar "runLinkVerdict") (EVar "engine")) (EVar "stdlibDir")) (ELam (PWild) (EIf (EBinOp "&&" (EVar "sourcesMatch") (EApp (EVar "not") (EApp (EVar "interfacesDisabled") (ELit LUnit)))) (EApp (EApp (EVar "packageSourceDigests") (EVar "prelude")) (EVar "modsWithPath")) (EVar "None"))))) (DoLet false false (PVar "drive") (EApp (EVar "runDriveFor") (ERecordCreate "DriveFacts" ((fa "dfEngine" (EVar "engine")) (fa "dfLink" (EVar "link")) (fa "dfJson" (EVar "jsonMode")) (fa "dfInterfaces" (EApp (EVar "not") (EApp (EVar "interfacesDisabled") (ELit LUnit)))) (fa "dfStdlibImport" (EApp (EApp (EApp (EVar "loadsStdlibModule") (EVar "stdlibDir")) (EVar "ownedStdlib")) (EVar "modsWithPath"))))))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedRun") (EVar "runAbort")) (EVar "drive")) (EVar "prelude")) (EVar "ownedStdlib")) (EVar "modsWithPath")) (EVar "modsD"))) (DoLet false false (PVar "perfTLoad") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "load"))) (EBinOp "-" (EVar "perfTLoad") (EVar "perfT0"))) (EVar "target"))) (DoLet false false (PVar "program") (EApp (EApp (EVar "frontNamedProgram") (EVar "modsWithPath")) (EVar "modsD"))) (DoLet false false (PVar "executionDriver") (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (ELit (LString "runMain")))))) (DoLet false true (PVar "frontOf") (ELam ((PVar "drove")) (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateRun") (EVar "runAbort")) (EVar "drove")) (EFieldAccess (EVar "seeded") "slIds")) (EVar "d")) (EVar "executionDriver")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EVar "inputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EIf (EBinOp "==" (EVar "drove") (EVar "ServeStdlib")) (EApp (EApp (EVar "CheckServedLibraries") (EVar "seeded")) (EVar "noStoredModules")) (EVar "NeverDriveRejected"))) (fa "fiProgram" (EVar "program"))))))) (DoLet false false (PVar "front") (EApp (EVar "frontOf") (EVar "drive"))) (DoLet false false (PVar "report") (EFieldAccess (EVar "front") "foReport")) (DoLet false false (PVar "programFrom") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedRunProgram") (EVar "pathMap")) (EVar "rtD")) (EFieldAccess (EVar "inputs") "diSibling")) (EVar "executionDriver")) (ELam ((PVar "domains")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "policyFileBounds") (EVar "domains"))) (EFieldAccess (EVar "terms") "policy")))) (ETuple (EVar "coreD") (EVar "modsD")))) (DoLet false false (PVar "options") (ERecordCreate "RunOptions" ((fa "engine" (EVar "engine")) (fa "saveProbe" (EMatch (EVar "invocation") (arm (PCon "UserRun") () (EVar "None")) (arm (PRec "ProbeBuild" ((rf "output" None)) false) () (EApp (EVar "Some") (EApp (EVar "saveVmProbe") (EVar "output")))))) (fa "keep" (EApp (EVar "keepRun") (EVar "slot"))) (fa "confine" (EVar "confine")) (fa "perfSince" (EIf (EBinOp "&&" (EVar "perfOn") (EApp (EVar "not") (EVar "jsonMode"))) (EApp (EVar "Some") (EVar "perfT0")) (EVar "None"))) (fa "stdlibRoot" (EVar "stdlibDir")) (fa "arguments" (EUnOp "!" (EVar "progArgsRef"))) (fa "target" (EVar "target")) (fa "jsonMode" (EVar "jsonMode")) (fa "link" (EVar "link")) (fa "served" (EApp (EApp (EApp (EVar "servedFor") (EVar "drive")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "eaStdlibDecls"))) (EFieldAccess (EVar "front") "foDriven")))) (ELam (PWild) (EApp (EVar "programFrom") (EApp (EVar "frontOf") (EVar "CheckAll"))))))))) (DoLet false true (PVar "execute") (ELam ((PVar "warnings")) (EBlock (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "allocCheck") (EApp (EVar "allocSnap") (ELit LUnit))) (DoLet false false (PVar "opCheck") (EApp (EVar "opSnap") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfTLoad"))) (EVar "target"))) (DoExpr (EMatch (EApp (EVar "programFrom") (EVar "front")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "rejected") (EVar "msg"))) (arm (PCon "Ok" (PVar "executed")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishRun") (EVar "options")) (EVar "executed")) (EApp (EVar "last") (EVar "mods"))) (EVar "warnings")) (EVar "runAbort")) (EVar "runAbortJson")) (EApp (EApp (EApp (EVar "runEvalPerf") (EVar "perfOn")) (EVar "target")) (EApp (EApp (EApp (EApp (EVar "PerfMarks") (EVar "perfT0")) (EVar "perfTCheck")) (EVar "allocCheck")) (EVar "opCheck")))))))))) (DoExpr (EMatch (EVar "modsWithPath") (arm (PList (PVar "only")) () (EBlock (DoLet false false (PVar "tsrc") (EIf (EVar "isStdin") (EVar "stdinText") (EApp (EVar "readFileSafe") (EVar "target")))) (DoLet false false (PVar "diags") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EMatch (ETuple (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags")) (EFieldAccess (EVar "front") "foDriven")) (arm (PTuple (PList) (PCon "Some" (PVar "analysis"))) () (EBlock (DoLet false false (PVar "residual") (EFieldAccess (EFieldAccess (EVar "analysis") "eaElab") "erResidual")) (DoExpr (EMatch (EApp (EVar "isNone") (EFieldAccess (EVar "report") "trChecked")) (arm (PCon "True") () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "rejectedJson") (EApp (EApp (EApp (EVar "residualFiles") (EVar "target")) (EVar "pathMap")) (EVar "residual")))) (arm (PCon "False") () (EApp (EVar "rejected") (EApp (EApp (EApp (EVar "residualOrGeneric") (EVar "pathMap")) (EVar "target")) (EVar "residual")))))) (arm (PCon "False") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTargetGate") (EVar "terms")) (EVar "jsonMode")) (ELam ((PVar "t")) (EVar "t"))) (EVar "target")) (EVar "pathMap")) (EVar "mods")) (EVar "analysis"))) (DoExpr (EApp (EVar "execute") (EApp (EApp (EApp (EVar "filesWithWarnings") (EVar "tsrc")) (EFieldAccess (EVar "only") "path")) (EVar "diags")))))))))) (arm (PTuple (PVar "errs") PWild) () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "rejectedJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (EVar "tsrc")) (fa "diags" (EVar "diags"))))))) (arm (PCon "False") () (EApp (EVar "rejected") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "tsrc"))) (EFieldAccess (EVar "only") "path"))) (EVar "errs"))))))))))) (arm PWild () (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "rejectedJson") (EApp (EApp (EMethodRef "map") (EApp (EVar "relFileDiags") (EVar "root"))) (EApp (EVar "resolveErrorFiles") (EFieldAccess (EVar "front") "foDiags"))))) (arm (PCon "False") () (EApp (EVar "rejected") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))))) (arm (PCon "Some" (PVar "analysis")) () (EBlock (DoLet false false (PVar "residual") (EFieldAccess (EFieldAccess (EVar "analysis") "eaElab") "erResidual")) (DoLet false false (PVar "foreignOf") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "foreignFiles") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "modsWithPath")))) (DoExpr (EMatch (EApp (EApp (EVar "locatedProjectDiags") (EVar "foreignOf")) (EFieldAccess (EVar "front") "foDiags")) (arm (PTuple (PCon "Some" (PVar "errText")) PWild PWild) () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EBlock (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EApp (EVar "relFileDiags") (EVar "root"))) (EApp (EApp (EMethodRef "filter") (EVar "hasDiags")) (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EFieldAccess (EVar "front") "foDiags"))))) (DoExpr (EApp (EVar "rejectedJson") (EVar "files"))))) (arm (PCon "False") () (EApp (EVar "rejected") (EVar "errText"))))) (arm (PTuple (PCon "None") (PVar "projWarns") PWild) () (EMatch (EApp (EVar "isNone") (EFieldAccess (EVar "report") "trChecked")) (arm (PCon "True") () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "rejectedJson") (EApp (EApp (EMethodRef "map") (EApp (EVar "relFileDiags") (EVar "root"))) (EApp (EApp (EApp (EVar "residualFiles") (EVar "target")) (EVar "pathMap")) (EVar "residual"))))) (arm (PCon "False") () (EApp (EVar "rejected") (EApp (EApp (EApp (EVar "residualOrGeneric") (EVar "pathMap")) (EVar "target")) (EVar "residual")))))) (arm (PCon "False") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTargetGate") (EVar "terms")) (EVar "jsonMode")) (EApp (EVar "relFileDiags") (EVar "root"))) (EVar "target")) (EVar "pathMap")) (EVar "mods")) (EVar "analysis"))) (DoExpr (EApp (EVar "execute") (EVar "projWarns")))))))))))))))))))))))))
