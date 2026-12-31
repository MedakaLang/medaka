# META
source_lines=455
stages=DESUGAR,MARK
# SOURCE
-- `medaka check-policy` and `medaka manifest`: the verbs that read an entry's inferred
-- effect row, over the one load and analysis both answer from.  The verdict and the
-- manifest text are `tools/check_policy.mdk`.

import types.tc_drive.{DriveInputs(..)}
import support.diag_codes.{DiagCode(..)}
import driver.cli_args.{requireArgs}
import tools.run_cmd.{readPolicyFile, remarkJudged}
import driver.cli_diagnostics.{takeShippedPrelude, dieMsg, orExit, unstaged}
import types.capability_manifest.{
  EntryKey(..), ManifestSelector(..), InvocationProtocol(..)
}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import driver.linked_manifest.{noteLinked, withLinkedLibraries}
import driver.interface_files.{PreludeInputs(..)}
import support.util.{envOr, joinWith}
import support.stage_count.{stageExit}
import support.display_text.{displayText}
import list.{head}
import driver.profile_select.{carryVerbProfile}
import types.target_profile.{selectedProfile}
import tools.target_gate.{entryRowRefusal}
import args.{
  ArgSpec, Args(..), spec, switch, value, flag, lastValue, flagValues,
  withStrictDash
}
import frontend.ast.{Decl(..)}
import frontend.desugar_cache.{desugaredPrelude, preludeGeneration}
import frontend.desugar.{desugarIn}
import tools.target_parse.{parseTargetResult, targetExamples}
import tools.test_manifest.{testsRefusal, testsSource}
import driver.load_records.{LoadedDecls(..), idAndDecls, idAndPath}
import driver.loader.{loadProgramFilesLocatedE}
import driver.entry_file.{heldSourceOverride}
import driver.source_read.{readKeptTarget}
import driver.search_roots.{targetSearchRoots}
import driver.module_trust.{heldTrust, stdlibOwnership}
import driver.front_gate.{loadFailureText}
import driver.diagnostics.{
  frontEnd, FrontProgram(..), FrontInput(..), FrontPolicy(..), siblingPairsOf
}
import driver.stdlib_exports.{stdlibExportsReader}
import driver.diag_text.{readFileSafe, ppDiagBuckets}
import driver.diag_report.{
  joinedOrNone, readDiagSrc, renderFileErrors, residualOrGeneric
}
import driver.main_shape.{mainEntryError, ppMainEntryError}
import types.publish.{tcCode}
import types.typecheck.{driveInputsFor}
import driver.main_autoprint.{executedMainInputs, valueMainCandidate}
import eval.eval.{modulePathMap}
import eval.abort.{currentEvalFile}
import tools.test_options.{Report(..)}
import tools.run_policy.{absoluteIn, manifestRemarks}
import tools.check_policy.{
  runCheckPolicy, PolicyAsked(..), PolicyOutcome(..), Sample(..), sampleReport,
  sampleRunEnv, samplePolicyEnv, askedPolicy, runManifest, runTestsManifest,
  analyzeProgramReport, EntryAnalysis(..)
}

-- ── check-policy ───────────────────────────────────────────────────────────
-- Parse `--allow L1,L2,… | --policy FILE / --fn name / <file>`, load and analyze the
-- target as `manifest` does (`analyzeTarget`), read the named fn's inferred
-- effect row, and accept (+ run on a sample request) or reject (+ print the
-- call chain) per the policy.  We print the report and exit 0 (accept) / 1
-- (reject).  Defaults are allow "Cache,Log" and fn "transform".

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
      value ["--target"] "NAME" "target profile the row is read under",
    ])

export
runCheckPolicyCmd : List String -> <IO> Unit
runCheckPolicyCmd argv0 =
  let a = requireArgs policyArgSpec argv0
  -- Last wins on each value, the first positional is the file, and the
  -- defaults are the documented ones (Cache,Log / transform).
  let entry = entryAsked a "transform"
  let refuse msg =
    ePutStrLn "medaka check-policy: \{msg}"
    stageExit 1
  match (head a.positionals, flagValues "--allow" a, flagValues "--policy" a)
    (None, _, _) =>
      ePutStrLn
        "usage: medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]"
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
        entry
    (Some target, allow, _) =>
      let labels = match allow
        [named] => named
        _ => "Cache,Log"
      checkPolicyOf
        target
        (["--allow", labels], None)
        (AllowLabels labels)
        entry

-- The function whose row `manifest` or `check-policy` reads, and the profile
-- `--target` names.
data EntryAsked = EntryAsked { enFn : String, enProfile : Option String }

-- What the flags [a] ask of a verb whose `--fn` defaults to [fallback].
entryAsked : Args -> String -> EntryAsked
entryAsked a fallback = EntryAsked {
  enFn = optionOr fallback (lastValue "--fn" a),
  enProfile = lastValue "--target" a,
}

-- The flags that ask another command for the profile [entry] was asked under.
profileFlags : EntryAsked -> List String
profileFlags entry = match entry.enProfile
  Some name => ["--target", name]
  None => []

-- Judges the function [entry] names in [target] against the policy [asked],
-- which the flags of [given] state: the sample run is this command again with
-- them, and with the text of a policy file, where one was read, in
-- `samplePolicyEnv`.
checkPolicyOf : String ->
  (List String, Option String) ->
  PolicyAsked ->
  EntryAsked ->
  <IO> Unit
checkPolicyOf target (given, text) asked entry =
  let fn = entry.enFn
  match analyzeTarget "check-policy" target entry
    Err diags if diags == "no '\{fn}' entry found" =>
      dieMsg
        "rejected. \{diags}; `--fn <name>` names the function to check, `transform` by default"
    -- A target that does not check has no row to judge: the refusal carries
    -- the diagnostics.  They are `check`'s but for an internal primitive the
    -- program's own `medaka.toml` allows, which `check` accepts.
    Err diags =>
      ePutStrLn "rejected. compiler analysis failed before policy evaluation:"
      dieMsg diags
    Ok analysis =>
      -- A policy file is read as a run reads it, so what a run would say of
      -- its lines is said here, once: not again by the sample run.
      match (asked, askedPolicy asked)
        (PolicyFile _ _, Ok policy) if envOr sampleRunEnv "" /= target =>
          remarkJudged target analysis.eaTarget.tiModules policy
        _ => ()
      judgedPolicy
        target
        (given ++ profileFlags entry)
        text
        fn
        (runCheckPolicy analysis asked fn)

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
analyzeTarget : String ->
  String ->
  EntryAsked ->
  <IO> Result String EntryAnalysis
analyzeTarget verb target entry = andThen
  (analyzeEntries verb target entry.enProfile [entry.enFn] (src => src))
  (analysis =>
    match entryRowRefusal entry.enFn target !modulePathMap analysis.eaTarget
      Some refusal => Err refusal
      None => Ok analysis)

-- `analyzeTarget` for the functions [fns] of the target as [rewritten] gives
-- its text: the file as it is, or with functions written after it that the
-- file does not hold (`tools/test_manifest.mdk`).  Every other module is read
-- from disk.
analyzeEntries : String ->
  String ->
  Option String ->
  List String ->
  (String -> String) ->
  <IO> Result String EntryAnalysis
analyzeEntries verb target profile fns rewritten =
  let root = installedRoot ()
  let stdlibDir = root ++ "/stdlib"
  carryVerbProfile dieMsg profile stdlibDir target
  let roots = targetSearchRoots stdlibDir target
  -- An unreadable prelude or target is not an analysis result: exit here.
  let prelude = orExit (readPreludeSources stdlibDir)
  let tsrc = rewritten (orExit (readKeptTarget verb target))
  match loadProgramFilesLocatedE (heldSourceOverride target tsrc) target roots
    Err lerr => Err (loadFailureText stdlibDir tsrc target lerr)
    Ok modsWithPath =>
      andThen
        (analyzeLoaded prelude target roots stdlibDir fns modsWithPath)
        (withLinkedLibraries stdlibDir target)

-- The drive's inputs for the entry `fn`.  `main` is the binding `run` and a
-- built binary execute, so its manifest is asked for as they judge it: a `main`
-- that is a value other than `Unit` is printed, and the print is charged.
entryInputs : List String ->
  List (String, List Decl) ->
  DriveInputs ->
  DriveInputs
entryInputs ["main"] modsD inputs =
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
  List String ->
  List LoadedDecls ->
  <IO> Result String EntryAnalysis
analyzeLoaded prelude target roots stdlibDir fns modsWithPath =
  let rsrc = prelude.pnRuntimeSrc
  let csrc = prelude.pnCoreSrc
  let mods = map idAndDecls modsWithPath
  let pathMap = map idAndPath modsWithPath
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
          fns
          modsD
          { driveInputsFor !selectedProfile flatStdlib ownedStdlib |
            diSibling = siblingPairsOf roots modsWithPath,
            diManifestRequests =
              map (fn => EntryOverPrelude fn HostInvocation) fns,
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
      let errors = flatMap renderFileErrors (map readDiagSrc front.foDiags)
      match joinedOrNone errors
        Some errText => Err errText
        None =>
          if isNone
            front.foReport.trChecked then match front.foReport.trResidual
            missing@(_ :: _) if all
              (p => tcCode (snd p) == TManifestEntry)
              missing => Err "no '\{joinWith "', '" fns}' entry found"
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

-- As in check-policy, `--fn=main` would otherwise become the filename.
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as the target
-- file; it is rejected as an unknown flag, like `--x`.
manifestArgSpec : ArgSpec
manifestArgSpec =
  withStrictDash
    (spec "manifest" [
      value ["--fn"] "NAME" "the function whose effect row is emitted",
      switch ["--tests"] "emit what the file's tests perform between them",
      value ["--target"] "NAME" "target profile the row is read under",
    ])

export
runManifestCmd : List String -> <IO> Unit
runManifestCmd argv0 =
  let a = requireArgs manifestArgSpec argv0
  match (head a.positionals, flag "--tests" a, lastValue "--fn" a)
    (None, _, _) =>
      dieMsg
        "usage: medaka manifest <file.mdk> [--fn name | --tests] [--target <profile>]"
    (Some _, True, Some _) =>
      dieMsg
        "medaka manifest: --tests reads the file's tests and --fn one function; give one of them"
    (Some target, True, None) =>
      printTestsManifest target (lastValue "--target" a)
    (Some target, False, _) => printManifest target (entryAsked a "main")

-- `medaka manifest --tests`: what the tests of [target] perform between them.
-- Each `test` block, property and doctest example is checked as a function
-- written after the file's own text (`testsSource`) and never run, and the
-- manifests of those functions are joined.  A file `check` refuses, or a test
-- that does not typecheck, is refused as `manifest` refuses a target, with the
-- test each named function stands for.
printTestsManifest : String -> Option String -> <IO> Unit
printTestsManifest target profile =
  let tsrc = orExit (readKeptTarget "manifest" target)
  match parseTargetResult tsrc
    -- The load below reports a file that does not parse, located.
    Err _ =>
      printManifest target EntryAsked { enFn = "main", enProfile = profile }
    Ok decls =>
      let tests = testsSource tsrc decls (targetExamples tsrc)
      let fns = map (e => e.teName) tests.tsEntries
      let analysed = andThen
        (analyzeEntries "manifest" target profile fns (_ => tests.tsSource))
        (analysis => runTestsManifest analysis fns)
      match analysed
        Ok toml =>
          putStr toml
          remarkManifest target toml
        Err refusal =>
          -- What is wrong with the file itself is reported on its own text: in
          -- [tests] it stands a second time, below the file's last line.
          match analyzeEntries "manifest" target profile [] (_ => tsrc)
            Err own => dieMsg own
            Ok _ => dieMsg (testsRefusal tests refusal)

-- `medaka manifest` loads and analyzes the target exactly as `medaka check`
-- does (`analyzeTarget`), refusing on anything `check` would refuse — an
-- ill-typed target or import, an unresolvable import, or a missing `--fn`
-- binding — all to STDERR at exit 1, nothing on stdout.
printManifest : String -> EntryAsked -> <IO> Unit
printManifest target entry =
  let fn = entry.enFn
  match analyzeTarget "manifest" target entry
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
          noteLinked analysis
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("tools" "run_cmd") ((mem "readPolicyFile" false) (mem "remarkJudged" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "takeShippedPrelude" false) (mem "dieMsg" false) (mem "orExit" false) (mem "unstaged" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestSelector" true) (mem "InvocationProtocol" true))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "linked_manifest") ((mem "noteLinked" false) (mem "withLinkedLibraries" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinWith" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "entryRowRefusal" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "flag" false) (mem "lastValue" false) (mem "flagValues" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "parseTargetResult" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("tools" "test_manifest") ((mem "testsRefusal" false) (mem "testsSource" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "heldSourceOverride" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "heldTrust" false) (mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "loadFailureText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "frontEnd" false) (mem "FrontProgram" true) (mem "FrontInput" true) (mem "FrontPolicy" true) (mem "siblingPairsOf" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false) (mem "ppDiagBuckets" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "joinedOrNone" false) (mem "readDiagSrc" false) (mem "renderFileErrors" false) (mem "residualOrGeneric" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainEntryError" false) (mem "ppMainEntryError" false))))
(DUse false (UseGroup ("types" "publish") ((mem "tcCode" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedMainInputs" false) (mem "valueMainCandidate" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "modulePathMap" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalFile" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "absoluteIn" false) (mem "manifestRemarks" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "runCheckPolicy" false) (mem "PolicyAsked" true) (mem "PolicyOutcome" true) (mem "Sample" true) (mem "sampleReport" false) (mem "sampleRunEnv" false) (mem "samplePolicyEnv" false) (mem "askedPolicy" false) (mem "runManifest" false) (mem "runTestsManifest" false) (mem "analyzeProgramReport" false) (mem "EntryAnalysis" true))))
(DTypeSig false "policyArgSpec" (TyCon "ArgSpec"))
(DFunDef false "policyArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "check-policy"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--allow")))) (ELit (LString "L1,L2,..."))) (ELit (LString "effect labels the plugin may use"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "the policy file the plugin must fit"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--fn")))) (ELit (LString "NAME"))) (ELit (LString "the function whose effect row is checked"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile the row is read under")))))))
(DTypeSig true "runCheckPolicyCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckPolicyCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "policyArgSpec")) (EVar "argv0"))) (DoLet false false (PVar "entry") (EApp (EApp (EVar "entryAsked") (EVar "a")) (ELit (LString "transform")))) (DoLet false true (PVar "refuse") (ELam ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check-policy: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))) (DoExpr (EMatch (ETuple (EApp (EVar "head") (EFieldAccess (EVar "a") "positionals")) (EApp (EApp (EVar "flagValues") (ELit (LString "--allow"))) (EVar "a")) (EApp (EApp (EVar "flagValues") (ELit (LString "--policy"))) (EVar "a"))) (arm (PTuple (PCon "None") PWild PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple PWild (PCons PWild PWild) (PCons PWild PWild)) () (EApp (EVar "refuse") (ELit (LString "`--allow` and `--policy` each state the whole policy; give one")))) (arm (PTuple PWild PWild (PCons PWild (PCons PWild PWild))) () (EApp (EVar "refuse") (ELit (LString "`--policy` is given more than once; give one policy file")))) (arm (PTuple PWild (PCons PWild (PCons PWild PWild)) PWild) () (EApp (EVar "refuse") (ELit (LString "`--allow` is given more than once; name every label in one, with commas between them")))) (arm (PTuple (PCon "Some" (PVar "target")) PWild (PList (PVar "path"))) () (EBlock (DoLet false false (PVar "text") (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EApp (EVar "envOr") (EVar "samplePolicyEnv")) (ELit (LString ""))) (EApp (EVar "readPolicyFile") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkPolicyOf") (EVar "target")) (ETuple (EListLit (ELit (LString "--policy")) (EVar "path")) (EApp (EVar "Some") (EVar "text")))) (EApp (EApp (EVar "PolicyFile") (EVar "path")) (EVar "text"))) (EVar "entry"))))) (arm (PTuple (PCon "Some" (PVar "target")) (PVar "allow") PWild) () (EBlock (DoLet false false (PVar "labels") (EMatch (EVar "allow") (arm (PList (PVar "named")) () (EVar "named")) (arm PWild () (ELit (LString "Cache,Log"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkPolicyOf") (EVar "target")) (ETuple (EListLit (ELit (LString "--allow")) (EVar "labels")) (EVar "None"))) (EApp (EVar "AllowLabels") (EVar "labels"))) (EVar "entry")))))))))
(DData Private "EntryAsked" () ((variant "EntryAsked" (ConNamed (field "enFn" (TyCon "String")) (field "enProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "entryAsked" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyCon "EntryAsked"))))
(DFunDef false "entryAsked" ((PVar "a") (PVar "fallback")) (ERecordCreate "EntryAsked" ((fa "enFn" (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "lastValue") (ELit (LString "--fn"))) (EVar "a")))) (fa "enProfile" (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a"))))))
(DTypeSig false "profileFlags" (TyFun (TyCon "EntryAsked") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "profileFlags" ((PVar "entry")) (EMatch (EFieldAccess (EVar "entry") "enProfile") (arm (PCon "Some" (PVar "name")) () (EListLit (ELit (LString "--target")) (EVar "name"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "checkPolicyOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "PolicyAsked") (TyFun (TyCon "EntryAsked") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "checkPolicyOf" ((PVar "target") (PTuple (PVar "given") (PVar "text")) (PVar "asked") (PVar "entry")) (EBlock (DoLet false false (PVar "fn") (EFieldAccess (EVar "entry") "enFn")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "analyzeTarget") (ELit (LString "check-policy"))) (EVar "target")) (EVar "entry")) (arm (PCon "Err" (PVar "diags")) ((GBool (EBinOp "==" (EVar "diags") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "' entry found")))))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "diags"))) (ELit (LString "; `--fn <name>` names the function to check, `transform` by default"))))) (arm (PCon "Err" (PVar "diags")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "rejected. compiler analysis failed before policy evaluation:")))) (DoExpr (EApp (EVar "dieMsg") (EVar "diags"))))) (arm (PCon "Ok" (PVar "analysis")) () (EBlock (DoExpr (EMatch (ETuple (EVar "asked") (EApp (EVar "askedPolicy") (EVar "asked"))) (arm (PTuple (PCon "PolicyFile" PWild PWild) (PCon "Ok" (PVar "policy"))) ((GBool (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")))) (EApp (EApp (EApp (EVar "remarkJudged") (EVar "target")) (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiModules")) (EVar "policy"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "judgedPolicy") (EVar "target")) (EBinOp "++" (EVar "given") (EApp (EVar "profileFlags") (EVar "entry")))) (EVar "text")) (EVar "fn")) (EApp (EApp (EApp (EVar "runCheckPolicy") (EVar "analysis")) (EVar "asked")) (EVar "fn"))))))))))
(DTypeSig false "judgedPolicy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PolicyOutcome") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "judgedPolicy" (PWild PWild PWild PWild (PCon "PolicyReject" (PVar "report"))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EApp (EVar "displayText") (EVar "report")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DFunDef false "judgedPolicy" (PWild PWild PWild PWild (PCon "PolicyAccept" (PVar "header") (PCon "NoSample" (PVar "why")))) (EApp (EVar "putStr") (EApp (EVar "displayText") (EBinOp "++" (EVar "header") (EVar "why")))))
(DFunDef false "judgedPolicy" ((PVar "target") (PVar "given") (PVar "text") (PVar "fn") (PCon "PolicyAccept" (PVar "header") (PCon "Sample" (PVar "run")))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "run") (ELit LUnit))))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "displayText") (EVar "header")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoLet false false (PVar "policyText") (EMatch (EVar "text") (arm (PCon "Some" (PVar "read")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "samplePolicyEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "read"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "ended") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sampleRunEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EVar "policyText")) (EListLit (EApp (EVar "executablePath") (ELit LUnit)) (ELit (LString "check-policy")))) (EVar "given")) (EListLit (ELit (LString "--fn")) (EVar "fn") (EVar "target"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "displayText") (EApp (EApp (EApp (EVar "sampleReport") (EVar "target")) (EVar "fn")) (EVar "ended")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "analyzeTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "EntryAsked") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis")))))))
(DFunDef false "analyzeTarget" ((PVar "verb") (PVar "target") (PVar "entry")) (EApp (EApp (EVar "andThen") (EApp (EApp (EApp (EApp (EApp (EVar "analyzeEntries") (EVar "verb")) (EVar "target")) (EFieldAccess (EVar "entry") "enProfile")) (EListLit (EFieldAccess (EVar "entry") "enFn"))) (ELam ((PVar "src")) (EVar "src")))) (ELam ((PVar "analysis")) (EMatch (EApp (EApp (EApp (EApp (EVar "entryRowRefusal") (EFieldAccess (EVar "entry") "enFn")) (EVar "target")) (EUnOp "!" (EVar "modulePathMap"))) (EFieldAccess (EVar "analysis") "eaTarget")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "Err") (EVar "refusal"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "analysis")))))))
(DTypeSig false "analyzeEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis")))))))))
(DFunDef false "analyzeEntries" ((PVar "verb") (PVar "target") (PVar "profile") (PVar "fns") (PVar "rewritten")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "profile")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "prelude") (EApp (EVar "orExit") (EApp (EVar "readPreludeSources") (EVar "stdlibDir")))) (DoLet false false (PVar "tsrc") (EApp (EVar "rewritten") (EApp (EVar "orExit") (EApp (EApp (EVar "readKeptTarget") (EVar "verb")) (EVar "target"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "tsrc"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (arm (PCon "Ok" (PVar "modsWithPath")) () (EApp (EApp (EVar "andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeLoaded") (EVar "prelude")) (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "fns")) (EVar "modsWithPath"))) (EApp (EApp (EVar "withLinkedLibraries") (EVar "stdlibDir")) (EVar "target"))))))))
(DTypeSig false "entryInputs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs")))))
(DFunDef false "entryInputs" ((PList (PLit (LString "main"))) (PVar "modsD") (PVar "inputs")) (EApp (EApp (EApp (EVar "executedMainInputs") (EVar "inputs")) (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (ELit (LString "runMain")))))) (EVar "modsD")))
(DFunDef false "entryInputs" (PWild PWild (PVar "inputs")) (EVar "inputs"))
(DTypeSig false "analyzeLoaded" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis"))))))))))
(DFunDef false "analyzeLoaded" ((PVar "prelude") (PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "fns") (PVar "modsWithPath")) (EBlock (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoLet false false (PVar "mods") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (DoLet false false (PVar "pathMap") (EApp (EApp (EVar "map") (EVar "idAndPath")) (EVar "modsWithPath"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "pathMap"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false PWild (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreD") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (DoLet false false (PVar "modsD") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "ds"))) (ETuple (EVar "mid") (EApp (EApp (EVar "desugarIn") (EVar "mid")) (EVar "ds"))))) (EVar "mods"))) (DoExpr (EApp (EApp (EVar "takeShippedPrelude") (EVar "unstaged")) (EVar "prelude"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EVar "analyzeProgramReport") (EFieldAccess (EVar "d") "fdInputs")) (EApp (EApp (EVar "valueMainCandidate") (EVar "coreD")) (EVar "modsD"))) (EVar "None")) (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EVar "entryInputs") (EVar "fns")) (EVar "modsD")) (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "modsWithPath"))) (fa "diManifestRequests" (EApp (EApp (EVar "map") (ELam ((PVar "fn")) (EApp (EApp (EVar "EntryOverPrelude") (EVar "fn")) (EVar "HostInvocation")))) (EVar "fns"))) (fa "diPreludeKey" (EApp (EVar "Some") (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc")))))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "modsWithPath")) (EVar "modsD"))))))) (DoExpr (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))) (arm (PCon "Some" (PVar "analysis")) () (EBlock (DoLet false false (PVar "residual") (EFieldAccess (EFieldAccess (EVar "analysis") "eaElab") "erResidual")) (DoLet false false (PVar "errors") (EApp (EApp (EVar "flatMap") (EVar "renderFileErrors")) (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EFieldAccess (EVar "front") "foDiags")))) (DoExpr (EMatch (EApp (EVar "joinedOrNone") (EVar "errors")) (arm (PCon "Some" (PVar "errText")) () (EApp (EVar "Err") (EVar "errText"))) (arm (PCon "None") () (EIf (EApp (EVar "isNone") (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trChecked")) (EMatch (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trResidual") (arm (PAs "missing" (PCons PWild PWild)) ((GBool (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "tcCode") (EApp (EVar "snd") (EVar "p"))) (EVar "TManifestEntry")))) (EVar "missing")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "', '"))) (EVar "fns")))) (ELit (LString "' entry found"))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "residualOrGeneric") (EVar "pathMap")) (EVar "target")) (EVar "residual"))))) (EApp (EVar "Ok") (EVar "analysis"))))))))))))
(DTypeSig false "manifestArgSpec" (TyCon "ArgSpec"))
(DFunDef false "manifestArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "manifest"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--fn")))) (ELit (LString "NAME"))) (ELit (LString "the function whose effect row is emitted"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--tests")))) (ELit (LString "emit what the file's tests perform between them"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile the row is read under")))))))
(DTypeSig true "runManifestCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runManifestCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "manifestArgSpec")) (EVar "argv0"))) (DoExpr (EMatch (ETuple (EApp (EVar "head") (EFieldAccess (EVar "a") "positionals")) (EApp (EApp (EVar "flag") (ELit (LString "--tests"))) (EVar "a")) (EApp (EApp (EVar "lastValue") (ELit (LString "--fn"))) (EVar "a"))) (arm (PTuple (PCon "None") PWild PWild) () (EApp (EVar "dieMsg") (ELit (LString "usage: medaka manifest <file.mdk> [--fn name | --tests] [--target <profile>]")))) (arm (PTuple (PCon "Some" PWild) (PCon "True") (PCon "Some" PWild)) () (EApp (EVar "dieMsg") (ELit (LString "medaka manifest: --tests reads the file's tests and --fn one function; give one of them")))) (arm (PTuple (PCon "Some" (PVar "target")) (PCon "True") (PCon "None")) () (EApp (EApp (EVar "printTestsManifest") (EVar "target")) (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (arm (PTuple (PCon "Some" (PVar "target")) (PCon "False") PWild) () (EApp (EApp (EVar "printManifest") (EVar "target")) (EApp (EApp (EVar "entryAsked") (EVar "a")) (ELit (LString "main")))))))))
(DTypeSig false "printTestsManifest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printTestsManifest" ((PVar "target") (PVar "profile")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EVar "orExit") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "manifest"))) (EVar "target")))) (DoExpr (EMatch (EApp (EVar "parseTargetResult") (EVar "tsrc")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "printManifest") (EVar "target")) (ERecordCreate "EntryAsked" ((fa "enFn" (ELit (LString "main"))) (fa "enProfile" (EVar "profile")))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "tests") (EApp (EApp (EApp (EVar "testsSource") (EVar "tsrc")) (EVar "decls")) (EApp (EVar "targetExamples") (EVar "tsrc")))) (DoLet false false (PVar "fns") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "teName"))) (EFieldAccess (EVar "tests") "tsEntries"))) (DoLet false false (PVar "analysed") (EApp (EApp (EVar "andThen") (EApp (EApp (EApp (EApp (EApp (EVar "analyzeEntries") (ELit (LString "manifest"))) (EVar "target")) (EVar "profile")) (EVar "fns")) (ELam (PWild) (EFieldAccess (EVar "tests") "tsSource")))) (ELam ((PVar "analysis")) (EApp (EApp (EVar "runTestsManifest") (EVar "analysis")) (EVar "fns"))))) (DoExpr (EMatch (EVar "analysed") (arm (PCon "Ok" (PVar "toml")) () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "toml"))) (DoExpr (EApp (EApp (EVar "remarkManifest") (EVar "target")) (EVar "toml"))))) (arm (PCon "Err" (PVar "refusal")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "analyzeEntries") (ELit (LString "manifest"))) (EVar "target")) (EVar "profile")) (EListLit)) (ELam (PWild) (EVar "tsrc"))) (arm (PCon "Err" (PVar "own")) () (EApp (EVar "dieMsg") (EVar "own"))) (arm (PCon "Ok" PWild) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "testsRefusal") (EVar "tests")) (EVar "refusal"))))))))))))))
(DTypeSig false "printManifest" (TyFun (TyCon "String") (TyFun (TyCon "EntryAsked") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printManifest" ((PVar "target") (PVar "entry")) (EBlock (DoLet false false (PVar "fn") (EFieldAccess (EVar "entry") "enFn")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "analyzeTarget") (ELit (LString "manifest"))) (EVar "target")) (EVar "entry")) (arm (PCon "Err" (PVar "diags")) () (EApp (EVar "dieMsg") (EVar "diags"))) (arm (PCon "Ok" (PVar "analysis")) () (EBlock (DoLet false false (PVar "refused") (EIf (EBinOp "==" (EVar "fn") (ELit (LString "main"))) (EApp (EVar "mainEntryError") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiEntryDecls")) (EVar "None"))) (DoExpr (EMatch (ETuple (EVar "refused") (EApp (EApp (EVar "runManifest") (EVar "analysis")) (EVar "fn"))) (arm (PTuple (PCon "Some" (PVar "d")) PWild) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "ppMainEntryError") (EApp (EVar "readFileSafe") (EVar "target"))) (EVar "target")) (EVar "d")))) (arm (PTuple (PCon "None") (PCon "Ok" (PVar "toml"))) () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "toml"))) (DoExpr (EApp (EVar "noteLinked") (EVar "analysis"))) (DoExpr (EApp (EApp (EVar "remarkManifest") (EVar "target")) (EVar "toml"))))) (arm (PTuple (PCon "None") (PCon "Err" (PVar "refusal"))) () (EApp (EVar "dieMsg") (EVar "refusal")))))))))))
(DTypeSig false "remarkManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "remarkManifest" ((PVar "target") (PVar "toml")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "manifestRemarks") (EVar "absolute")) (EApp (EVar "Some") (EVar "target"))) (EVar "toml"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("tools" "run_cmd") ((mem "readPolicyFile" false) (mem "remarkJudged" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "takeShippedPrelude" false) (mem "dieMsg" false) (mem "orExit" false) (mem "unstaged" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestSelector" true) (mem "InvocationProtocol" true))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "linked_manifest") ((mem "noteLinked" false) (mem "withLinkedLibraries" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinWith" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "entryRowRefusal" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "flag" false) (mem "lastValue" false) (mem "flagValues" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "parseTargetResult" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("tools" "test_manifest") ((mem "testsRefusal" false) (mem "testsSource" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "heldSourceOverride" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "heldTrust" false) (mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "loadFailureText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "frontEnd" false) (mem "FrontProgram" true) (mem "FrontInput" true) (mem "FrontPolicy" true) (mem "siblingPairsOf" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false) (mem "ppDiagBuckets" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "joinedOrNone" false) (mem "readDiagSrc" false) (mem "renderFileErrors" false) (mem "residualOrGeneric" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainEntryError" false) (mem "ppMainEntryError" false))))
(DUse false (UseGroup ("types" "publish") ((mem "tcCode" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedMainInputs" false) (mem "valueMainCandidate" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "modulePathMap" false))))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalFile" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true))))
(DUse false (UseGroup ("tools" "run_policy") ((mem "absoluteIn" false) (mem "manifestRemarks" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "runCheckPolicy" false) (mem "PolicyAsked" true) (mem "PolicyOutcome" true) (mem "Sample" true) (mem "sampleReport" false) (mem "sampleRunEnv" false) (mem "samplePolicyEnv" false) (mem "askedPolicy" false) (mem "runManifest" false) (mem "runTestsManifest" false) (mem "analyzeProgramReport" false) (mem "EntryAnalysis" true))))
(DTypeSig false "policyArgSpec" (TyCon "ArgSpec"))
(DFunDef false "policyArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "check-policy"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--allow")))) (ELit (LString "L1,L2,..."))) (ELit (LString "effect labels the plugin may use"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--policy")))) (ELit (LString "FILE"))) (ELit (LString "the policy file the plugin must fit"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--fn")))) (ELit (LString "NAME"))) (ELit (LString "the function whose effect row is checked"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile the row is read under")))))))
(DTypeSig true "runCheckPolicyCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckPolicyCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "policyArgSpec")) (EVar "argv0"))) (DoLet false false (PVar "entry") (EApp (EApp (EVar "entryAsked") (EVar "a")) (ELit (LString "transform")))) (DoLet false true (PVar "refuse") (ELam ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check-policy: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))) (DoExpr (EMatch (ETuple (EApp (EVar "head") (EFieldAccess (EVar "a") "positionals")) (EApp (EApp (EVar "flagValues") (ELit (LString "--allow"))) (EVar "a")) (EApp (EApp (EVar "flagValues") (ELit (LString "--policy"))) (EVar "a"))) (arm (PTuple (PCon "None") PWild PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka check-policy <file.mdk> [--allow L1,L2,... | --policy FILE] [--fn name] [--target <profile>]")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple PWild (PCons PWild PWild) (PCons PWild PWild)) () (EApp (EVar "refuse") (ELit (LString "`--allow` and `--policy` each state the whole policy; give one")))) (arm (PTuple PWild PWild (PCons PWild (PCons PWild PWild))) () (EApp (EVar "refuse") (ELit (LString "`--policy` is given more than once; give one policy file")))) (arm (PTuple PWild (PCons PWild (PCons PWild PWild)) PWild) () (EApp (EVar "refuse") (ELit (LString "`--allow` is given more than once; name every label in one, with commas between them")))) (arm (PTuple (PCon "Some" (PVar "target")) PWild (PList (PVar "path"))) () (EBlock (DoLet false false (PVar "text") (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")) (EApp (EApp (EVar "envOr") (EVar "samplePolicyEnv")) (ELit (LString ""))) (EApp (EVar "readPolicyFile") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkPolicyOf") (EVar "target")) (ETuple (EListLit (ELit (LString "--policy")) (EVar "path")) (EApp (EVar "Some") (EVar "text")))) (EApp (EApp (EVar "PolicyFile") (EVar "path")) (EVar "text"))) (EVar "entry"))))) (arm (PTuple (PCon "Some" (PVar "target")) (PVar "allow") PWild) () (EBlock (DoLet false false (PVar "labels") (EMatch (EVar "allow") (arm (PList (PVar "named")) () (EVar "named")) (arm PWild () (ELit (LString "Cache,Log"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkPolicyOf") (EVar "target")) (ETuple (EListLit (ELit (LString "--allow")) (EVar "labels")) (EVar "None"))) (EApp (EVar "AllowLabels") (EVar "labels"))) (EVar "entry")))))))))
(DData Private "EntryAsked" () ((variant "EntryAsked" (ConNamed (field "enFn" (TyCon "String")) (field "enProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "entryAsked" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyCon "EntryAsked"))))
(DFunDef false "entryAsked" ((PVar "a") (PVar "fallback")) (ERecordCreate "EntryAsked" ((fa "enFn" (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "lastValue") (ELit (LString "--fn"))) (EVar "a")))) (fa "enProfile" (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a"))))))
(DTypeSig false "profileFlags" (TyFun (TyCon "EntryAsked") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "profileFlags" ((PVar "entry")) (EMatch (EFieldAccess (EVar "entry") "enProfile") (arm (PCon "Some" (PVar "name")) () (EListLit (ELit (LString "--target")) (EVar "name"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "checkPolicyOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "PolicyAsked") (TyFun (TyCon "EntryAsked") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "checkPolicyOf" ((PVar "target") (PTuple (PVar "given") (PVar "text")) (PVar "asked") (PVar "entry")) (EBlock (DoLet false false (PVar "fn") (EFieldAccess (EVar "entry") "enFn")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "analyzeTarget") (ELit (LString "check-policy"))) (EVar "target")) (EVar "entry")) (arm (PCon "Err" (PVar "diags")) ((GBool (EBinOp "==" (EVar "diags") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "' entry found")))))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "rejected. ")) (EApp (EVar "$core.display") (EVar "diags"))) (ELit (LString "; `--fn <name>` names the function to check, `transform` by default"))))) (arm (PCon "Err" (PVar "diags")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "rejected. compiler analysis failed before policy evaluation:")))) (DoExpr (EApp (EVar "dieMsg") (EVar "diags"))))) (arm (PCon "Ok" (PVar "analysis")) () (EBlock (DoExpr (EMatch (ETuple (EVar "asked") (EApp (EVar "askedPolicy") (EVar "asked"))) (arm (PTuple (PCon "PolicyFile" PWild PWild) (PCon "Ok" (PVar "policy"))) ((GBool (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")))) (EApp (EApp (EApp (EVar "remarkJudged") (EVar "target")) (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiModules")) (EVar "policy"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "judgedPolicy") (EVar "target")) (EBinOp "++" (EVar "given") (EApp (EVar "profileFlags") (EVar "entry")))) (EVar "text")) (EVar "fn")) (EApp (EApp (EApp (EVar "runCheckPolicy") (EVar "analysis")) (EVar "asked")) (EVar "fn"))))))))))
(DTypeSig false "judgedPolicy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PolicyOutcome") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "judgedPolicy" (PWild PWild PWild PWild (PCon "PolicyReject" (PVar "report"))) (EBlock (DoExpr (EApp (EVar "ePutStr") (EApp (EVar "displayText") (EVar "report")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DFunDef false "judgedPolicy" (PWild PWild PWild PWild (PCon "PolicyAccept" (PVar "header") (PCon "NoSample" (PVar "why")))) (EApp (EVar "putStr") (EApp (EVar "displayText") (EBinOp "++" (EVar "header") (EVar "why")))))
(DFunDef false "judgedPolicy" ((PVar "target") (PVar "given") (PVar "text") (PVar "fn") (PCon "PolicyAccept" (PVar "header") (PCon "Sample" (PVar "run")))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "sampleRunEnv")) (ELit (LString ""))) (EVar "target")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "run") (ELit LUnit))))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "displayText") (EVar "header")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit))) (DoLet false false (PVar "policyText") (EMatch (EVar "text") (arm (PCon "Some" (PVar "read")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "samplePolicyEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "read"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "ended") (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sampleRunEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EVar "policyText")) (EListLit (EApp (EVar "executablePath") (ELit LUnit)) (ELit (LString "check-policy")))) (EVar "given")) (EListLit (ELit (LString "--fn")) (EVar "fn") (EVar "target"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "displayText") (EApp (EApp (EApp (EVar "sampleReport") (EVar "target")) (EVar "fn")) (EVar "ended")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "analyzeTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "EntryAsked") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis")))))))
(DFunDef false "analyzeTarget" ((PVar "verb") (PVar "target") (PVar "entry")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EApp (EApp (EApp (EVar "analyzeEntries") (EVar "verb")) (EVar "target")) (EFieldAccess (EVar "entry") "enProfile")) (EListLit (EFieldAccess (EVar "entry") "enFn"))) (ELam ((PVar "src")) (EVar "src")))) (ELam ((PVar "analysis")) (EMatch (EApp (EApp (EApp (EApp (EVar "entryRowRefusal") (EFieldAccess (EVar "entry") "enFn")) (EVar "target")) (EUnOp "!" (EVar "modulePathMap"))) (EFieldAccess (EVar "analysis") "eaTarget")) (arm (PCon "Some" (PVar "refusal")) () (EApp (EVar "Err") (EVar "refusal"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "analysis")))))))
(DTypeSig false "analyzeEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis")))))))))
(DFunDef false "analyzeEntries" ((PVar "verb") (PVar "target") (PVar "profile") (PVar "fns") (PVar "rewritten")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "profile")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "prelude") (EApp (EVar "orExit") (EApp (EVar "readPreludeSources") (EVar "stdlibDir")))) (DoLet false false (PVar "tsrc") (EApp (EVar "rewritten") (EApp (EVar "orExit") (EApp (EApp (EVar "readKeptTarget") (EVar "verb")) (EVar "target"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "tsrc"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (arm (PCon "Ok" (PVar "modsWithPath")) () (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "analyzeLoaded") (EVar "prelude")) (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "fns")) (EVar "modsWithPath"))) (EApp (EApp (EVar "withLinkedLibraries") (EVar "stdlibDir")) (EVar "target"))))))))
(DTypeSig false "entryInputs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "DriveInputs") (TyCon "DriveInputs")))))
(DFunDef false "entryInputs" ((PList (PLit (LString "main"))) (PVar "modsD") (PVar "inputs")) (EApp (EApp (EApp (EVar "executedMainInputs") (EVar "inputs")) (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString "async"))) (fa "binding" (ELit (LString "runMain")))))) (EVar "modsD")))
(DFunDef false "entryInputs" (PWild PWild (PVar "inputs")) (EVar "inputs"))
(DTypeSig false "analyzeLoaded" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryAnalysis"))))))))))
(DFunDef false "analyzeLoaded" ((PVar "prelude") (PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "fns") (PVar "modsWithPath")) (EBlock (DoLet false false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (DoLet false false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc")) (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "modsWithPath"))) (DoLet false false (PVar "pathMap") (EApp (EApp (EMethodRef "map") (EVar "idAndPath")) (EVar "modsWithPath"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "modulePathMap")) (EVar "pathMap"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false PWild (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreD") (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (DoLet false false (PVar "modsD") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "ds"))) (ETuple (EVar "mid") (EApp (EApp (EVar "desugarIn") (EVar "mid")) (EVar "ds"))))) (EVar "mods"))) (DoExpr (EApp (EApp (EVar "takeShippedPrelude") (EVar "unstaged")) (EVar "prelude"))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (ELam ((PVar "d")) (EApp (EApp (EApp (EApp (EVar "analyzeProgramReport") (EFieldAccess (EVar "d") "fdInputs")) (EApp (EApp (EVar "valueMainCandidate") (EVar "coreD")) (EVar "modsD"))) (EVar "None")) (EFieldAccess (EVar "d") "fdResolved")))) (ERecordCreate "FrontInput" ((fa "fiInputs" (EApp (EApp (EApp (EVar "entryInputs") (EVar "fns")) (EVar "modsD")) (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "modsWithPath"))) (fa "diManifestRequests" (EApp (EApp (EMethodRef "map") (ELam ((PVar "fn")) (EApp (EApp (EVar "EntryOverPrelude") (EVar "fn")) (EVar "HostInvocation")))) (EVar "fns"))) (fa "diPreludeKey" (EApp (EVar "Some") (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc")))))))) (fa "fiAllowInternal" (EVar "False")) (fa "fiTrusted" (EVar "trusted")) (fa "fiClasses" (EVar "classes")) (fa "fiRuntimeSrc" (EVar "rsrc")) (fa "fiCoreSrc" (EVar "csrc")) (fa "fiPolicy" (EVar "NeverDriveRejected")) (fa "fiProgram" (EApp (EApp (EVar "FrontGraph") (EVar "modsWithPath")) (EVar "modsD"))))))) (DoExpr (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))) (arm (PCon "Some" (PVar "analysis")) () (EBlock (DoLet false false (PVar "residual") (EFieldAccess (EFieldAccess (EVar "analysis") "eaElab") "erResidual")) (DoLet false false (PVar "errors") (EApp (EApp (EDictApp "flatMap") (EVar "renderFileErrors")) (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EFieldAccess (EVar "front") "foDiags")))) (DoExpr (EMatch (EApp (EVar "joinedOrNone") (EVar "errors")) (arm (PCon "Some" (PVar "errText")) () (EApp (EVar "Err") (EVar "errText"))) (arm (PCon "None") () (EIf (EApp (EVar "isNone") (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trChecked")) (EMatch (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trResidual") (arm (PAs "missing" (PCons PWild PWild)) ((GBool (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "tcCode") (EApp (EVar "snd") (EVar "p"))) (EVar "TManifestEntry")))) (EVar "missing")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "', '"))) (EVar "fns")))) (ELit (LString "' entry found"))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "residualOrGeneric") (EVar "pathMap")) (EVar "target")) (EVar "residual"))))) (EApp (EVar "Ok") (EVar "analysis"))))))))))))
(DTypeSig false "manifestArgSpec" (TyCon "ArgSpec"))
(DFunDef false "manifestArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "manifest"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--fn")))) (ELit (LString "NAME"))) (ELit (LString "the function whose effect row is emitted"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--tests")))) (ELit (LString "emit what the file's tests perform between them"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile the row is read under")))))))
(DTypeSig true "runManifestCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runManifestCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "manifestArgSpec")) (EVar "argv0"))) (DoExpr (EMatch (ETuple (EApp (EVar "head") (EFieldAccess (EVar "a") "positionals")) (EApp (EApp (EVar "flag") (ELit (LString "--tests"))) (EVar "a")) (EApp (EApp (EVar "lastValue") (ELit (LString "--fn"))) (EVar "a"))) (arm (PTuple (PCon "None") PWild PWild) () (EApp (EVar "dieMsg") (ELit (LString "usage: medaka manifest <file.mdk> [--fn name | --tests] [--target <profile>]")))) (arm (PTuple (PCon "Some" PWild) (PCon "True") (PCon "Some" PWild)) () (EApp (EVar "dieMsg") (ELit (LString "medaka manifest: --tests reads the file's tests and --fn one function; give one of them")))) (arm (PTuple (PCon "Some" (PVar "target")) (PCon "True") (PCon "None")) () (EApp (EApp (EVar "printTestsManifest") (EVar "target")) (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (arm (PTuple (PCon "Some" (PVar "target")) (PCon "False") PWild) () (EApp (EApp (EVar "printManifest") (EVar "target")) (EApp (EApp (EVar "entryAsked") (EVar "a")) (ELit (LString "main")))))))))
(DTypeSig false "printTestsManifest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printTestsManifest" ((PVar "target") (PVar "profile")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EVar "orExit") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "manifest"))) (EVar "target")))) (DoExpr (EMatch (EApp (EVar "parseTargetResult") (EVar "tsrc")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "printManifest") (EVar "target")) (ERecordCreate "EntryAsked" ((fa "enFn" (ELit (LString "main"))) (fa "enProfile" (EVar "profile")))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "tests") (EApp (EApp (EApp (EVar "testsSource") (EVar "tsrc")) (EVar "decls")) (EApp (EVar "targetExamples") (EVar "tsrc")))) (DoLet false false (PVar "fns") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "teName"))) (EFieldAccess (EVar "tests") "tsEntries"))) (DoLet false false (PVar "analysed") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EApp (EApp (EApp (EVar "analyzeEntries") (ELit (LString "manifest"))) (EVar "target")) (EVar "profile")) (EVar "fns")) (ELam (PWild) (EFieldAccess (EVar "tests") "tsSource")))) (ELam ((PVar "analysis")) (EApp (EApp (EVar "runTestsManifest") (EVar "analysis")) (EVar "fns"))))) (DoExpr (EMatch (EVar "analysed") (arm (PCon "Ok" (PVar "toml")) () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "toml"))) (DoExpr (EApp (EApp (EVar "remarkManifest") (EVar "target")) (EVar "toml"))))) (arm (PCon "Err" (PVar "refusal")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "analyzeEntries") (ELit (LString "manifest"))) (EVar "target")) (EVar "profile")) (EListLit)) (ELam (PWild) (EVar "tsrc"))) (arm (PCon "Err" (PVar "own")) () (EApp (EVar "dieMsg") (EVar "own"))) (arm (PCon "Ok" PWild) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "testsRefusal") (EVar "tests")) (EVar "refusal"))))))))))))))
(DTypeSig false "printManifest" (TyFun (TyCon "String") (TyFun (TyCon "EntryAsked") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printManifest" ((PVar "target") (PVar "entry")) (EBlock (DoLet false false (PVar "fn") (EFieldAccess (EVar "entry") "enFn")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "analyzeTarget") (ELit (LString "manifest"))) (EVar "target")) (EVar "entry")) (arm (PCon "Err" (PVar "diags")) () (EApp (EVar "dieMsg") (EVar "diags"))) (arm (PCon "Ok" (PVar "analysis")) () (EBlock (DoLet false false (PVar "refused") (EIf (EBinOp "==" (EVar "fn") (ELit (LString "main"))) (EApp (EVar "mainEntryError") (EFieldAccess (EFieldAccess (EVar "analysis") "eaTarget") "tiEntryDecls")) (EVar "None"))) (DoExpr (EMatch (ETuple (EVar "refused") (EApp (EApp (EVar "runManifest") (EVar "analysis")) (EVar "fn"))) (arm (PTuple (PCon "Some" (PVar "d")) PWild) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "ppMainEntryError") (EApp (EVar "readFileSafe") (EVar "target"))) (EVar "target")) (EVar "d")))) (arm (PTuple (PCon "None") (PCon "Ok" (PVar "toml"))) () (EBlock (DoExpr (EApp (EVar "putStr") (EVar "toml"))) (DoExpr (EApp (EVar "noteLinked") (EVar "analysis"))) (DoExpr (EApp (EApp (EVar "remarkManifest") (EVar "target")) (EVar "toml"))))) (arm (PTuple (PCon "None") (PCon "Err" (PVar "refusal"))) () (EApp (EVar "dieMsg") (EVar "refusal")))))))))))
(DTypeSig false "remarkManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "remarkManifest" ((PVar "target") (PVar "toml")) (EBlock (DoLet false false (PVar "absolute") (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "cwd")) () (EApp (EVar "absoluteIn") (EVar "cwd"))) (arm (PCon "Err" PWild) () (ELam ((PVar "path")) (EVar "path"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "remark")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "note: ")) (EApp (EVar "$core.display") (EVar "remark"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "manifestRemarks") (EVar "absolute")) (EApp (EVar "Some") (EVar "target"))) (EVar "toml"))))))
