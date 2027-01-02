# META
source_lines=669
stages=DESUGAR,MARK
# SOURCE
-- `medaka check`: its flags, the load and front-end run of its target, the text and
-- JSON reports, and their exit codes.  The front end is `driver/diagnostics.mdk`, what
-- a check serves or stores `driver/check_plan.mdk`, many targets `driver/check_many.mdk`.

import types.tc_drive.{DriveInputs(..)}
import driver.cli_args.{requireArgs}
import driver.judge_text.{judgeText}
import driver.check_plan.{
  CheckPlan(..), PlannedCheck(..), StoreAsk(..), librariesPlan, planFront,
  storePlan
}
import driver.edited_first.{checkEditedFirst, editedFirstEntry, endEditedFirst}
import driver.check_many.{
  CheckFlags(..), runCheckManyTargets, runCheckProjectCmd
}
import driver.cli_diagnostics.{
  dieMsg, emitWarningLines, locatedProjectDiags, loadCheckPrelude,
  cjSourceReadJson
}
import tools.check.{checkModulesReport}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import driver.interface_files.{
  reportStaleLine, seedCheckedNotice, seedNamedLibraries, stdlibModuleParser,
  stdlibPartParser, readAsLoaded, noticeOnce, newPartLoad, loadAfter,
  PartLoad(..), servedHeadsUnlessProfile, noStoredHeads, PreludeInputs(..)
}
import types.prelude_decls.{SyntaxPart(..)}
import driver.module_store.{checkStoreOfEnv, storedHeads}
import support.util.{initList, joinNl, splitNl, startsWith, schemeLineName}
import support.stage_count.{stageExit}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omFromNames}
import support.path.{joinPath}
import support.display_text.{displayText}
import support.timer.{
  perfEnabled, now, emitPhase, emitTotal, perfArm, emitAbortTotal
}
import list.{last}
import driver.profile_select.{carryVerbProfile}
import types.target_profile.{selectedProfile}
import tools.target_check.{ppTargetDiag}
import tools.target_gate.{checkTargetJson, checkTargetRefusal}
import args.{
  ArgSpec, Args(..), spec, switch, value, flag, lastValue, withStrictDash
}
import frontend.ast.{letBindName, Decl(..), ExternDecl(..), Loc(..)}
import frontend.resolve_trust.{moduleTrusted}
import driver.load_records.{LoadedDecls(..), idAndDecls}
import driver.loader.{loadProgramFilesUsing}
import driver.entry_file.{heldSourceOverride, typedFile}
import driver.source_read.{readTargetE, readKeptTarget}
import driver.search_roots.{targetSearchRoots}
import driver.module_trust.{foreignFiles, projectTrust, stdlibOwnership}
import driver.front_gate.{loadFailureText, loadFailureTextBy}
import driver.diagnostics.{
  CheckDrive(..), CheckDump(..), FrontProgram(..), FrontOutput(..), Diag(..),
  emitOverrideNotes, siblingPairsOf, diagIsError, diagIsWarn
}
import driver.diag_text.{ppDiagCliLines, ppDiagBuckets, srcLinesArr}
import driver.diag_report.{renderFileWarnings}
import driver.main_shape.{mainShapeWarnings}
import driver.check_json.{
  CheckFiles(..), entryBucket, loadJudgement, checkJsonFileParts, CheckJson(..),
  ppCheckJson
}
import types.typecheck.{driveInputsFor}
import tools.test_options.{Report(..)}
import tools.mcp_check.{checkChangedText}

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
export
checkHelpText : String
checkHelpText = stringConcat [
  "medaka check — Type-check files without running them\n", "\n", "Usage:\n",
  "  medaka check [--types | --quiet] [--allow-internal] <file.mdk | dir>...\n",
  "  medaka check --json [--allow-internal] <file.mdk>\n",
  "  medaka check --changed [--since <rev>]\n", "\n",
  "  --json            emit the {\"files\":[...]} structured-diagnostics\n",
  "                    envelope instead of human text\n",
  "  --types           show the full inferred-scheme dump, prelude included\n",
  "                    (default: only your own top-level bindings; no effect\n",
  "                    under --json — the envelope carries diagnostics, not\n",
  "                    scheme dumps)\n",
  "  --quiet           print no scheme: only the diagnostics and the line that\n",
  "                    says the check passed\n",
  "  --allow-internal  permit internal-only externs outside stdlib/\n",
  "  --target <name>   refuse a program whose `main` performs a label this\n",
  "                    target profile does not grant (default: [target] in\n",
  "                    medaka.toml, else no target check)\n",
  "  --changed         check the .mdk files under this directory that differ\n",
  "                    from the last commit or are untracked, each with the\n",
  "                    files of its project that depend on it, every file\n",
  "                    of a project whose medaka.toml changed, and the\n",
  "                    files that import one that is gone; takes no file\n",
  "                    and no other flag than --since\n",
  "  --since <rev>     with --changed: the commit to compare with (default:\n",
  "                    HEAD, or the empty tree in a repository that has no\n",
  "                    commit yet)\n", "\n",
  "Several files and directories are checked in one process, which is much\n",
  "faster than a call for each, with a verdict line for each file; the exit is\n",
  "1 when any has an error.\n", "\n",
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
      switch ["--quiet"] "print the diagnostics and the verdict alone",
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
runCheckChangedCmd : Option String -> <IO> Unit
runCheckChangedCmd since =
  let stdlibDir = joinPath (installedRoot ()) "stdlib"
  let answer = do
    prelude <- readPreludeSources stdlibDir
    let _ = loadCheckPrelude prelude
    checkChangedText prelude since
  match answer
    Err why => dieMsg "medaka check --changed: \{why}"
    Ok (text, hasError) =>
      putStrLn text
      if hasError then stageExit 1

export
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
  let quiet = flag "--quiet" a
  let schemes =
    if quiet then NoSchemes else if typesMode then AllSchemes else OwnSchemes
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
      || quiet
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
    _ if quiet && (jsonMode || typesMode) =>
      let other = if jsonMode then "--json" else "--types"
      ePutStrLn "medaka check: --quiet and \{other} do not combine"
      stageExit 1
    _ if changedMode => runCheckChangedCmd since
    [] if not jsonMode => runCheckProjectCmd manyFlags
    [target] if not jsonMode
      && isOk (listDir target) => runCheckManyTargets manyFlags [target]
    _ :: _ :: _ if not jsonMode => runCheckManyTargets manyFlags a.positionals
    [typed] =>
      let target = typedFile typed
      perfArm perfT0
      let root = installedRoot ()
      let stdlibDir = root ++ "/stdlib"
      carryVerbProfile dieMsg (lastValue "--target" a) stdlibDir target
      let roots = targetSearchRoots stdlibDir target
      match readPreludeSources stdlibDir
        Err msg => dieMsg msg
        Ok prelude =>
          loadCheckPrelude prelude
          let notice =
            noticeOnce (msg => reportStaleLine dieMsg None (Some msg))
          let parseModule = stdlibModuleParser True notice prelude
          -- A file that does not parse is checked again for its other errors, and
          -- a stale line is said once.
          let seedLibraries owned loaded =
            let (served, stale) = seedCheckedNotice prelude owned loaded
            each notice (toList stale)
            served
          if jsonMode then
            -- The envelope has no field for the schemes `--types` asks for, so
            -- stderr says that the flag does nothing and stdout stays the
            -- envelope.
            let _ =
              if typesMode then
                ePutStrLn
                  "medaka check: --types has no effect under --json; the envelope carries no scheme dump"
            runCheckJsonCmd
              CheckFiles {
                cfParse = parseModule,
                cfRead = _ => None,
                cfSeed = seedLibraries,
                cfHeads = servedHeadsUnlessProfile,
                cfTrace = None,
              }
              perfOn
              perfT0
              allowInternal
              prelude
              target
          else match readKeptTarget "check" target
            Err msg => dieMsg msg
            -- Load with parseLocated (real ELoc spans), mirroring `run`
            -- (line ~678): plain loadProgram uses placeholder-loc `parse`,
            -- which collapses every span to 1:0, so an import-bearing
            -- file's Unbound-variable diagnostic pointed at the import
            -- line instead of the actual use site.
            Ok read =>
              let (second, tsrc) = editedFirstEntry target read
              -- The load and plan of a check of [text] as the target: the file as it
              -- is, or when [judging] a text in its place (`TextJudge`).
              let planOf judging text =
                let held = heldSourceOverride target text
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
                let planned (first, notes) =
                  if not judging then emitOverrideNotes notes
                  let mods = map idAndDecls first
                  let (trusted, classes) =
                    projectTrust target roots stdlibDir mods
                  -- Who may stamp an FFI declaration: by the stdlib's root alone,
                  -- where `trusted` also follows `--allow-internal`.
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
                          notice
                          store.stCompiler
                          prelude
                          ownedStdlib
                          first
                      if all (m => omHasKey m.modId named) (initList first) then
                        librariesPlan inputs libraries parts again first
                      else
                        if not second && not judging then
                          checkEditedFirst
                            allowInternal
                            target
                            named
                            inputs
                            parts
                            !missed
                            first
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
                        (seedLibraries ownedStdlib first)
                        parts
                        again
                        first
                  PlannedCheck {
                    pcPlan = plan,
                    pcInputs = inputs,
                    pcTrusted = trusted,
                    pcClasses = classes,
                  }
                map
                  planned
                  (loadProgramFilesUsing headsParser held target roots)
              let frontOf checked =
                planFront checked allowInternal roots prelude target
              -- Another file is judged as a verb without this one's store judges it.
              let judge path text =
                if path /= target then
                  judgeText stdlibDir path text
                else match planOf True text
                  Err lerr => loadJudgement stdlibDir text target lerr
                  Ok checked =>
                    option
                      []
                      (entry => entryBucket entry (frontOf checked).foDiags)
                      (last checked.pcPlan.ckLoaded)
              match planOf False tsrc
                Err lerr =>
                  dieMsg (loadFailureTextBy judge stdlibDir tsrc target lerr)
                Ok checked =>
                  let plan = checked.pcPlan
                  let perfTLoad = now ()
                  emitPhase perfOn "load" (perfTLoad - perfT0) target
                  checkRoute
                    second
                    (_ => foreignFiles target roots stdlibDir plan.ckLoaded)
                    plan
                    (frontOf checked)
                    schemes
                    CheckEntry {
                      typed = target,
                      text = tsrc,
                      prelude = prelude,
                    }
                  let perfTCheck = now ()
                  emitPhase perfOn "check" (perfTCheck - perfTLoad) target
                  emitTotal perfOn (perfTCheck - perfT0)
    _ =>
      ePutStrLn
        "usage: medaka check [--json | --types | --quiet] [--allow-internal] [--target <profile>] [<file.mdk> | <dir> ...]; --json takes one file.mdk"
      stageExit 1

-- One run of the front end (`checkFrontDrive`), then the report by module count.
-- `mods` is in dependency order, the entry last; [target] is the path the errors
-- name.
--
-- A clean program's schemes are printed for the user's own bindings alone
-- (`userSchemeLines`), and with `--types` for the prelude's too.  The filter is here
-- and not in `runCheck` or `checkModulesEntryLines`, whose whole dump the probe
-- entries print.  With `--quiet` none is, and the last line counts them still.
--
-- `trusted` (`projectTrust`) holds for every module count, so a stdlib file checked
-- on its own may call its internal externs.
checkRoute : Bool ->
  (Unit -> <IO> OrdMap Unit) ->
  CheckPlan ->
  FrontOutput CheckDump ->
  Schemes ->
  CheckEntry ->
  <IO> Unit
checkRoute second foreignOf plan front schemes entry =
  endEditedFirst second
  match plan.ckProgram
    FrontFile file | FrontNamedFile _ file =>
      checkFileReport schemes entry file.path file.decls front
    FrontGraph mods _ => checkProjectReport foreignOf schemes entry mods front

-- The schemes a clean check prints: those of the file's own bindings, the prelude's
-- too (`--types`), or none (`--quiet`).
data Schemes = OwnSchemes | AllSchemes | NoSchemes deriving (Eq)

-- The file one check is of: as it was typed, its text, and the prelude it is
-- checked against.
data CheckEntry = CheckEntry {
  typed : String,
  text : String,
  prelude : PreludeInputs,
}

-- `check`'s single-file report over its front-end run.  `file` is the
-- entry as the loader spells it, which a diagnostic names.
checkFileReport : Schemes ->
  CheckEntry ->
  String ->
  List Decl ->
  FrontOutput CheckDump ->
  <IO> Unit
checkFileReport schemes entry file decls front =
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
      -- The target check reads the drive that produced the report, so there
      -- is no later elaboration to order the report ahead of.
      let _ = match front.foDriven
        Some d => checkTargetGate entry d.cdDrive
        None => ()
      match schemes
        AllSchemes => putStrLn (displayText dump)
        OwnSchemes => putStrLn (displayText filtered)
        NoSchemes => ()
      -- A last line that says the check passed, since a file whose bindings the
      -- dump does not name prints nothing else.  `--types` prints the dump alone.
      if schemes /= AllSchemes then putStrLn (checkOkLine entry.typed filtered)
      -- The main-shape warning reads the raw entry decls alone, so its first
      -- three (ignored) parameters are passed empty.
      let mainWarns = mainShapeWarnings [] [] [] decls
      emitLocatedWarnings entry.text file (warns ++ mainWarns)
      ()
    _ =>
      emitAbortTotal ()
      ePutStrLn
        (joinNl (map (ppDiagCliLines (srcLinesArr entry.text) file) errs))
      stageExit 1

-- `check`'s multi-module report over its front-end run.  RESOLVE-phase errors
-- (e.g. importing a name a module does not export — PrivateNameAccess) go to
-- STDERR + exit 1, mirroring the single-file arm's channel discipline
-- (errors→stderr).  #41: each module's resolve errors are attributed to its OWN
-- file, not a single `target` fallback that mislabels every imported-module
-- error as the entry file.
checkProjectReport : (Unit -> <IO> OrdMap Unit) ->
  Schemes ->
  CheckEntry ->
  List LoadedDecls ->
  FrontOutput CheckDump ->
  <IO> Unit
checkProjectReport foreignOf schemes entry mods front = match front.foDriven
  None => dieMsg (ppDiagBuckets front.foDiags)
  Some dump => match locatedProjectDiags foreignOf front.foDiags
    -- The errors of every module, located as `--json` locates them, on stderr
    -- (docs/ops/CLI-CONFORMANCE.md C4).
    (Some errText, _, _) =>
      emitAbortTotal ()
      ePutStrLn errText
      stageExit 1
    (None, projWarns, hiddenCount) =>
      -- The schemes go to stdout and every warning to stderr, located in its
      -- own module's file, as the single-file arm does.
      let report = stripWarningLines (checkModulesReport front.foReport)
      checkTargetGate entry dump.cdDrive
      if schemes /= NoSchemes then putStrLn (displayText report)
      putStrLn (checkOkLine entry.typed report)
      emitWarningLines (flatMap renderFileWarnings projWarns)
      -- A clean-looking report must not stand for warnings it left out.
      emitHiddenDiagNote hiddenCount
      -- The main-shape warning reads the entry module's raw decls alone, so its
      -- first three (ignored) parameters are passed empty.
      let mainWarns = match last (map idAndDecls mods)
        Some (_, edecls) => mainShapeWarnings [] [] [] edecls
        None => []
      emitLocatedWarnings entry.text entry.typed mainWarns

-- ── main shape ──────────────────────────────────────────────────────────────
-- `check`'s warning (`mainShapeWarnings`) and `run`/`build`'s refusal
-- (`mainEntryError`) live in `compiler/driver/main_shape.mdk`, beside the
-- section comment that states which verb reports which shape.

-- ── the target check ────────────────────────────────────────────────────────
-- `check`'s refusal of a program its typecheck accepted, when a profile is
-- selected: the refusal is the verdict, so it replaces the clean report.
checkTargetGate : CheckEntry -> CheckDrive -> <IO> Unit
checkTargetGate entry drive =
  match checkTargetRefusal entry.prelude entry.typed drive.cdPaths drive
    [] => ()
    ds =>
      emitAbortTotal ()
      ePutStrLn (joinNl (map (ppTargetDiag entry.typed entry.text) ds))
      stageExit 1

-- ── check --json ───────────────────────────────────────────────────────────
-- Keys are in alphabetical order:
--   file entry:   file, diagnostics
--   diagnostic:   message, range, severity, source
--   range:        end, start
--   position:     character, line

-- `medaka check --json`: prints {"files":[{"file":<path>,"diagnostics":[...]}]} and
-- exits 1 when a diagnostic is an error.  The check is `checkJsonFileParts`
-- (driver/check_json.mdk), which the medaka_check tool of `medaka mcp` runs too;
-- on a clean program the target profile's refusal joins it (`checkTargetJson`).
--
-- The target is read first, so that a path that cannot be read is reported as that
-- and not as an unknown module.  The load and the rendering take the text read here
-- (`cfRead`), so it is read once.
runCheckJsonCmd : CheckFiles ->
  Bool ->
  Float ->
  Bool ->
  PreludeInputs ->
  String ->
  <IO> Unit
runCheckJsonCmd files perfOn perfT0 allowInternal prelude target =
  match readTargetE target
    Err e =>
      emitAbortTotal ()
      let why =
        if isOk (listDir target) then
          Some
            "it is a directory, and `--json` takes one .mdk file; `medaka check \{target}` checks every file in it"
        else
          e
      println (cjSourceReadJson target why)
      stageExit 1
    Ok tsrc =>
      let held = { files | cfRead = heldSourceOverride target tsrc }
      let (cj, hasErr, drive) =
        checkJsonFileParts held allowInternal prelude target
      let refused =
        if hasErr then
          None
        else
          checkTargetJson checkTargetRefusal prelude target cj drive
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

-- The line a clean check ends with.  `filtered` is the dump printed above it, whose
-- lines are counted, so the number is of what the reader sees.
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "check_plan") ((mem "CheckPlan" true) (mem "PlannedCheck" true) (mem "StoreAsk" true) (mem "librariesPlan" false) (mem "planFront" false) (mem "storePlan" false))))
(DUse false (UseGroup ("driver" "edited_first") ((mem "checkEditedFirst" false) (mem "editedFirstEntry" false) (mem "endEditedFirst" false))))
(DUse false (UseGroup ("driver" "check_many") ((mem "CheckFlags" true) (mem "runCheckManyTargets" false) (mem "runCheckProjectCmd" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "emitWarningLines" false) (mem "locatedProjectDiags" false) (mem "loadCheckPrelude" false) (mem "cjSourceReadJson" false))))
(DUse false (UseGroup ("tools" "check") ((mem "checkModulesReport" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "reportStaleLine" false) (mem "seedCheckedNotice" false) (mem "seedNamedLibraries" false) (mem "stdlibModuleParser" false) (mem "stdlibPartParser" false) (mem "readAsLoaded" false) (mem "noticeOnce" false) (mem "newPartLoad" false) (mem "loadAfter" false) (mem "PartLoad" true) (mem "servedHeadsUnlessProfile" false) (mem "noStoredHeads" false) (mem "PreludeInputs" true))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "SyntaxPart" true))))
(DUse false (UseGroup ("driver" "module_store") ((mem "checkStoreOfEnv" false) (mem "storedHeads" false))))
(DUse false (UseGroup ("support" "util") ((mem "initList" false) (mem "joinNl" false) (mem "splitNl" false) (mem "startsWith" false) (mem "schemeLineName" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false) (mem "emitTotal" false) (mem "perfArm" false) (mem "emitAbortTotal" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "ppTargetDiag" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "checkTargetJson" false) (mem "checkTargetRefusal" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "flag" false) (mem "lastValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "letBindName" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "moduleTrusted" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesUsing" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "heldSourceOverride" false) (mem "typedFile" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readTargetE" false) (mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "foreignFiles" false) (mem "projectTrust" false) (mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "loadFailureText" false) (mem "loadFailureTextBy" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckDrive" true) (mem "CheckDump" true) (mem "FrontProgram" true) (mem "FrontOutput" true) (mem "Diag" true) (mem "emitOverrideNotes" false) (mem "siblingPairsOf" false) (mem "diagIsError" false) (mem "diagIsWarn" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "ppDiagBuckets" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "renderFileWarnings" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckFiles" true) (mem "entryBucket" false) (mem "loadJudgement" false) (mem "checkJsonFileParts" false) (mem "CheckJson" true) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true))))
(DUse false (UseGroup ("tools" "mcp_check") ((mem "checkChangedText" false))))
(DTypeSig true "checkHelpText" (TyCon "String"))
(DFunDef false "checkHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka check — Type-check files without running them\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka check [--types | --quiet] [--allow-internal] <file.mdk | dir>...\n")) (ELit (LString "  medaka check --json [--allow-internal] <file.mdk>\n")) (ELit (LString "  medaka check --changed [--since <rev>]\n")) (ELit (LString "\n")) (ELit (LString "  --json            emit the {\"files\":[...]} structured-diagnostics\n")) (ELit (LString "                    envelope instead of human text\n")) (ELit (LString "  --types           show the full inferred-scheme dump, prelude included\n")) (ELit (LString "                    (default: only your own top-level bindings; no effect\n")) (ELit (LString "                    under --json — the envelope carries diagnostics, not\n")) (ELit (LString "                    scheme dumps)\n")) (ELit (LString "  --quiet           print no scheme: only the diagnostics and the line that\n")) (ELit (LString "                    says the check passed\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --target <name>   refuse a program whose `main` performs a label this\n")) (ELit (LString "                    target profile does not grant (default: [target] in\n")) (ELit (LString "                    medaka.toml, else no target check)\n")) (ELit (LString "  --changed         check the .mdk files under this directory that differ\n")) (ELit (LString "                    from the last commit or are untracked, each with the\n")) (ELit (LString "                    files of its project that depend on it, every file\n")) (ELit (LString "                    of a project whose medaka.toml changed, and the\n")) (ELit (LString "                    files that import one that is gone; takes no file\n")) (ELit (LString "                    and no other flag than --since\n")) (ELit (LString "  --since <rev>     with --changed: the commit to compare with (default:\n")) (ELit (LString "                    HEAD, or the empty tree in a repository that has no\n")) (ELit (LString "                    commit yet)\n")) (ELit (LString "\n")) (ELit (LString "Several files and directories are checked in one process, which is much\n")) (ELit (LString "faster than a call for each, with a verdict line for each file; the exit is\n")) (ELit (LString "1 when any has an error.\n")) (ELit (LString "\n")) (ELit (LString "A check of one file keeps what it found of each module that checked clean,\n")) (ELit (LString "and the next check does not check that module again while its text and what\n")) (ELit (LString "it reads of its imports are unchanged. The store is check/ under\n")) (ELit (LString "$MEDAKA_CACHE_DIR, else $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka;\n")) (ELit (LString "MEDAKA_CHECK_STORE=<dir> names another, MEDAKA_NO_CHECK_STORE=1 turns it off.\n")))))
(DTypeSig false "checkArgSpec" (TyCon "ArgSpec"))
(DFunDef false "checkArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "check"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--types")))) (ELit (LString "show the full inferred-scheme dump"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "print the diagnostics and the verdict alone"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile `main` must fit"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--changed")))) (ELit (LString "check the files that differ from the last commit, with the files that depend on them"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--since")))) (ELit (LString "REV"))) (ELit (LString "with --changed: the commit to compare with")))))))
(DTypeSig false "runCheckChangedCmd" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckChangedCmd" ((PVar "since")) (EBlock (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EApp (EVar "installedRoot") (ELit LUnit))) (ELit (LString "stdlib")))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "checkChangedText") (EVar "prelude")) (EVar "since")))))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check --changed: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "hasError"))) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "text"))) (DoExpr (EIf (EVar "hasError") (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig true "runCheckCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "checkArgSpec")) (EVar "argv"))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoLet false false (PVar "typesMode") (EApp (EApp (EVar "flag") (ELit (LString "--types"))) (EVar "a"))) (DoLet false false (PVar "quiet") (EApp (EApp (EVar "flag") (ELit (LString "--quiet"))) (EVar "a"))) (DoLet false false (PVar "schemes") (EIf (EVar "quiet") (EVar "NoSchemes") (EIf (EVar "typesMode") (EVar "AllSchemes") (EVar "OwnSchemes")))) (DoLet false false (PVar "manyFlags") (ERecordCreate "CheckFlags" ((fa "cfTypes" (EVar "typesMode")) (fa "cfArgs" (EBinOp "++" (EBinOp "++" (EIf (EVar "typesMode") (EListLit (ELit (LString "--types"))) (EListLit)) (EIf (EVar "allowInternal") (EListLit (ELit (LString "--allow-internal"))) (EListLit))) (EMatch (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")) (arm (PCon "Some" (PVar "t")) () (EListLit (ELit (LString "--target")) (EVar "t"))) (arm (PCon "None") () (EListLit)))))))) (DoLet false false (PVar "since") (EApp (EApp (EVar "lastValue") (ELit (LString "--since"))) (EVar "a"))) (DoLet false false (PVar "changedMode") (EApp (EApp (EVar "flag") (ELit (LString "--changed"))) (EVar "a"))) (DoLet false false (PVar "hasOther") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "jsonMode") (EVar "typesMode")) (EVar "quiet")) (EVar "allowInternal")) (EApp (EVar "isSome") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "a") "positionals"))))) (DoExpr (EMatch (EFieldAccess (EVar "a") "positionals") (arm PWild ((GBool (EBinOp "&&" (EApp (EVar "isSome") (EVar "since")) (EApp (EVar "not") (EVar "changedMode"))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --since goes with --changed")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EBinOp "&&" (EVar "changedMode") (EVar "hasOther")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --changed takes no file and no other flag than --since")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EBinOp "&&" (EVar "quiet") (EBinOp "||" (EVar "jsonMode") (EVar "typesMode"))))) (EBlock (DoLet false false (PVar "other") (EIf (EVar "jsonMode") (ELit (LString "--json")) (ELit (LString "--types")))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: --quiet and ")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString " do not combine"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EVar "changedMode"))) (EApp (EVar "runCheckChangedCmd") (EVar "since"))) (arm (PList) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EVar "runCheckProjectCmd") (EVar "manyFlags"))) (arm (PList (PVar "target")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "jsonMode")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "target")))))) (EApp (EApp (EVar "runCheckManyTargets") (EVar "manyFlags")) (EListLit (EVar "target")))) (arm (PCons PWild (PCons PWild PWild)) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EApp (EVar "runCheckManyTargets") (EVar "manyFlags")) (EFieldAccess (EVar "a") "positionals"))) (arm (PList (PVar "typed")) () (EBlock (DoLet false false (PVar "target") (EApp (EVar "typedFile") (EVar "typed"))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a"))) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoExpr (EApp (EVar "loadCheckPrelude") (EVar "prelude"))) (DoLet false false (PVar "notice") (EApp (EVar "noticeOnce") (ELam ((PVar "msg")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EVar "None")) (EApp (EVar "Some") (EVar "msg")))))) (DoLet false false (PVar "parseModule") (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (DoLet false true (PVar "seedLibraries") (ELam ((PVar "owned")) (ELam ((PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "stale")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EVar "each") (EVar "notice")) (EApp (EVar "toList") (EVar "stale")))) (DoExpr (EVar "served")))))) (DoExpr (EIf (EVar "jsonMode") (EBlock (DoLet false false PWild (EIf (EVar "typesMode") (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --types has no effect under --json; the envelope carries no scheme dump"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runCheckJsonCmd") (ERecordCreate "CheckFiles" ((fa "cfParse" (EVar "parseModule")) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (EVar "seedLibraries")) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (EVar "perfOn")) (EVar "perfT0")) (EVar "allowInternal")) (EVar "prelude")) (EVar "target")))) (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "check"))) (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "read")) () (EBlock (DoLet false false (PTuple (PVar "second") (PVar "tsrc")) (EApp (EApp (EVar "editedFirstEntry") (EVar "target")) (EVar "read"))) (DoLet false true (PVar "planOf") (ELam ((PVar "judging")) (ELam ((PVar "text")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "text"))) (DoLet false false (PVar "parts") (EApp (EVar "newPartLoad") (ELit LUnit))) (DoLet false false (PVar "kept") (EMatch (EApp (EVar "checkStoreOfEnv") (ELit LUnit)) (arm (PCon "Ok" (PVar "found")) () (EIf (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EVar "found") (EVar "None"))) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EVar "msg"))) (DoExpr (EVar "None")))))) (DoLet false false (PVar "missed") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "headsParser") (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stdlibPartParser") (EVar "HeadsPart")) (EApp (EApp (EApp (EVar "option") (EVar "noStoredHeads")) (ELam ((PVar "store")) (EApp (EApp (EVar "storedHeads") (EVar "store")) (EVar "missed")))) (EVar "kept"))) (EVar "target")) (EVar "parts")) (EVar "notice")) (EVar "prelude"))) (arm (PCon "Some" PWild) () (EVar "parseModule")))) (DoLet false true (PVar "planned") (ELam ((PTuple (PVar "first") (PVar "notes"))) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "judging")) (EApp (EVar "emitOverrideNotes") (EVar "notes")) (ELit LUnit))) (DoLet false false (PVar "mods") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "first"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "first")))))) (DoLet false true (PVar "again") (ELam ((PVar "keep")) (ELam ((PVar "from")) (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EApp (EApp (EApp (EVar "loadAfter") (EVar "parts")) (EVar "keep")) (EVar "parseModule"))) (EApp (EApp (EVar "readAsLoaded") (EVar "from")) (EVar "held"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (DoExpr (EVar "from")))) (arm (PCon "Ok" (PTuple (PVar "whole") PWild)) () (EVar "whole")))))) (DoLet false false (PVar "plan") (EMatch (EVar "kept") (arm (PCon "Some" (PVar "store")) () (EBlock (DoLet false false (PTuple (PVar "libraries") (PVar "named")) (EApp (EApp (EApp (EApp (EApp (EVar "seedNamedLibraries") (EVar "notice")) (EFieldAccess (EVar "store") "stCompiler")) (EVar "prelude")) (EVar "ownedStdlib")) (EVar "first"))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "named")))) (EApp (EVar "initList") (EVar "first"))) (EApp (EApp (EApp (EApp (EApp (EVar "librariesPlan") (EVar "inputs")) (EVar "libraries")) (EVar "parts")) (EVar "again")) (EVar "first")) (EBlock (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "second")) (EApp (EVar "not") (EVar "judging"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEditedFirst") (EVar "allowInternal")) (EVar "target")) (EVar "named")) (EVar "inputs")) (EVar "parts")) (EUnOp "!" (EVar "missed"))) (EVar "first")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "storePlan") (ERecordCreate "StoreAsk" ((fa "saStore" (EVar "store")) (fa "saPrelude" (EVar "prelude")) (fa "saInputs" (EVar "inputs")) (fa "saLibraries" (EVar "libraries")) (fa "saNamed" (EVar "named")) (fa "saTrusted" (EApp (EApp (EVar "moduleTrusted") (EVar "allowInternal")) (EVar "trusted"))) (fa "saParts" (EVar "parts")) (fa "saMissed" (EVar "missed"))))) (EVar "again")) (EVar "first")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "librariesPlan") (EVar "inputs")) (EApp (EApp (EVar "seedLibraries") (EVar "ownedStdlib")) (EVar "first"))) (EVar "parts")) (EVar "again")) (EVar "first"))))) (DoExpr (ERecordCreate "PlannedCheck" ((fa "pcPlan" (EVar "plan")) (fa "pcInputs" (EVar "inputs")) (fa "pcTrusted" (EVar "trusted")) (fa "pcClasses" (EVar "classes")))))))) (DoExpr (EApp (EApp (EVar "map") (EVar "planned")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EVar "headsParser")) (EVar "held")) (EVar "target")) (EVar "roots")))))))) (DoLet false true (PVar "frontOf") (ELam ((PVar "checked")) (EApp (EApp (EApp (EApp (EApp (EVar "planFront") (EVar "checked")) (EVar "allowInternal")) (EVar "roots")) (EVar "prelude")) (EVar "target")))) (DoLet false true (PVar "judge") (ELam ((PVar "path")) (ELam ((PVar "text")) (EIf (EBinOp "/=" (EVar "path") (EVar "target")) (EApp (EApp (EApp (EVar "judgeText") (EVar "stdlibDir")) (EVar "path")) (EVar "text")) (EMatch (EApp (EApp (EVar "planOf") (EVar "True")) (EVar "text")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EApp (EApp (EApp (EVar "loadJudgement") (EVar "stdlibDir")) (EVar "text")) (EVar "target")) (EVar "lerr"))) (arm (PCon "Ok" (PVar "checked")) () (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "entry")) (EApp (EApp (EVar "entryBucket") (EVar "entry")) (EFieldAccess (EApp (EVar "frontOf") (EVar "checked")) "foDiags")))) (EApp (EVar "last") (EFieldAccess (EFieldAccess (EVar "checked") "pcPlan") "ckLoaded"))))))))) (DoExpr (EMatch (EApp (EApp (EVar "planOf") (EVar "False")) (EVar "tsrc")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EApp (EApp (EVar "loadFailureTextBy") (EVar "judge")) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (arm (PCon "Ok" (PVar "checked")) () (EBlock (DoLet false false (PVar "plan") (EFieldAccess (EVar "checked") "pcPlan")) (DoLet false false (PVar "perfTLoad") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "load"))) (EBinOp "-" (EVar "perfTLoad") (EVar "perfT0"))) (EVar "target"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkRoute") (EVar "second")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "foreignFiles") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EFieldAccess (EVar "plan") "ckLoaded")))) (EVar "plan")) (EApp (EVar "frontOf") (EVar "checked"))) (EVar "schemes")) (ERecordCreate "CheckEntry" ((fa "typed" (EVar "target")) (fa "text" (EVar "tsrc")) (fa "prelude" (EVar "prelude")))))) (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfTLoad"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0"))))))))))))))))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka check [--json | --types | --quiet] [--allow-internal] [--target <profile>] [<file.mdk> | <dir> ...]; --json takes one file.mdk")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "checkRoute" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "CheckPlan") (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyFun (TyCon "Schemes") (TyFun (TyCon "CheckEntry") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "checkRoute" ((PVar "second") (PVar "foreignOf") (PVar "plan") (PVar "front") (PVar "schemes") (PVar "entry")) (EBlock (DoExpr (EApp (EVar "endEditedFirst") (EVar "second"))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "ckProgram") (arm (POr (PCon "FrontFile" (PVar "file")) (PCon "FrontNamedFile" PWild (PVar "file"))) () (EApp (EApp (EApp (EApp (EApp (EVar "checkFileReport") (EVar "schemes")) (EVar "entry")) (EFieldAccess (EVar "file") "path")) (EFieldAccess (EVar "file") "decls")) (EVar "front"))) (arm (PCon "FrontGraph" (PVar "mods") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "checkProjectReport") (EVar "foreignOf")) (EVar "schemes")) (EVar "entry")) (EVar "mods")) (EVar "front")))))))
(DData Private "Schemes" () ((variant "OwnSchemes" (ConPos)) (variant "AllSchemes" (ConPos)) (variant "NoSchemes" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Schemes")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnSchemes") (PCon "OwnSchemes")) () (EVar "True")) (arm (PTuple (PCon "AllSchemes") (PCon "AllSchemes")) () (EVar "True")) (arm (PTuple (PCon "NoSchemes") (PCon "NoSchemes")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Private "CheckEntry" () ((variant "CheckEntry" (ConNamed (field "typed" (TyCon "String")) (field "text" (TyCon "String")) (field "prelude" (TyCon "PreludeInputs"))))) ())
(DTypeSig false "checkFileReport" (TyFun (TyCon "Schemes") (TyFun (TyCon "CheckEntry") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "checkFileReport" ((PVar "schemes") (PVar "entry") (PVar "file") (PVar "decls") (PVar "front")) (EBlock (DoLet false false (PVar "diags") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoLet false false (PVar "errs") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EVar "diags"))) (DoLet false false (PVar "dumpLines") (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "Some" (PVar "d")) () (EFieldAccess (EVar "d") "cdLines")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "dump") (EApp (EVar "stripWarningLines") (EApp (EVar "joinNl") (EVar "dumpLines")))) (DoLet false false (PVar "filtered") (EApp (EApp (EVar "userSchemeLines") (EVar "decls")) (EVar "dump"))) (DoLet false false PWild (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EVar "checkTargetGate") (EVar "entry")) (EFieldAccess (EVar "d") "cdDrive"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EVar "schemes") (arm (PCon "AllSchemes") () (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "dump")))) (arm (PCon "OwnSchemes") () (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "filtered")))) (arm (PCon "NoSchemes") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "/=" (EVar "schemes") (EVar "AllSchemes")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "checkOkLine") (EFieldAccess (EVar "entry") "typed")) (EVar "filtered"))) (ELit LUnit))) (DoLet false false (PVar "mainWarns") (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "emitLocatedWarnings") (EFieldAccess (EVar "entry") "text")) (EVar "file")) (EBinOp "++" (EVar "warns") (EVar "mainWarns")))) (DoExpr (ELit LUnit)))) (arm PWild () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EFieldAccess (EVar "entry") "text"))) (EVar "file"))) (EVar "errs"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "checkProjectReport" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "Schemes") (TyFun (TyCon "CheckEntry") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "checkProjectReport" ((PVar "foreignOf") (PVar "schemes") (PVar "entry") (PVar "mods") (PVar "front")) (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EApp (EVar "dieMsg") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))) (arm (PCon "Some" (PVar "dump")) () (EMatch (EApp (EApp (EVar "locatedProjectDiags") (EVar "foreignOf")) (EFieldAccess (EVar "front") "foDiags")) (arm (PTuple (PCon "Some" (PVar "errText")) PWild PWild) () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "errText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple (PCon "None") (PVar "projWarns") (PVar "hiddenCount")) () (EBlock (DoLet false false (PVar "report") (EApp (EVar "stripWarningLines") (EApp (EVar "checkModulesReport") (EFieldAccess (EVar "front") "foReport")))) (DoExpr (EApp (EApp (EVar "checkTargetGate") (EVar "entry")) (EFieldAccess (EVar "dump") "cdDrive"))) (DoExpr (EIf (EBinOp "/=" (EVar "schemes") (EVar "NoSchemes")) (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "report"))) (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "checkOkLine") (EFieldAccess (EVar "entry") "typed")) (EVar "report")))) (DoExpr (EApp (EVar "emitWarningLines") (EApp (EApp (EVar "flatMap") (EVar "renderFileWarnings")) (EVar "projWarns")))) (DoExpr (EApp (EVar "emitHiddenDiagNote") (EVar "hiddenCount"))) (DoLet false false (PVar "mainWarns") (EMatch (EApp (EVar "last") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods"))) (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "edecls"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "emitLocatedWarnings") (EFieldAccess (EVar "entry") "text")) (EFieldAccess (EVar "entry") "typed")) (EVar "mainWarns")))))))))
(DTypeSig false "checkTargetGate" (TyFun (TyCon "CheckEntry") (TyFun (TyCon "CheckDrive") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkTargetGate" ((PVar "entry") (PVar "drive")) (EMatch (EApp (EApp (EApp (EApp (EVar "checkTargetRefusal") (EFieldAccess (EVar "entry") "prelude")) (EFieldAccess (EVar "entry") "typed")) (EFieldAccess (EVar "drive") "cdPaths")) (EVar "drive")) (arm (PList) () (ELit LUnit)) (arm (PVar "ds") () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppTargetDiag") (EFieldAccess (EVar "entry") "typed")) (EFieldAccess (EVar "entry") "text"))) (EVar "ds"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DTypeSig false "runCheckJsonCmd" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "runCheckJsonCmd" ((PVar "files") (PVar "perfOn") (PVar "perfT0") (PVar "allowInternal") (PVar "prelude") (PVar "target")) (EMatch (EApp (EVar "readTargetE") (EVar "target")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoLet false false (PVar "why") (EIf (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "target"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "it is a directory, and `--json` takes one .mdk file; `medaka check ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` checks every file in it")))) (EVar "e"))) (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "cjSourceReadJson") (EVar "target")) (EVar "why")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "tsrc")) () (EBlock (DoLet false false (PVar "held") (ERecordUpdate (EVar "files") ((fa "cfRead" (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "tsrc")))))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr") (PVar "drive")) (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "held")) (EVar "allowInternal")) (EVar "prelude")) (EVar "target"))) (DoLet false false (PVar "refused") (EIf (EVar "hasErr") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetJson") (EVar "checkTargetRefusal")) (EVar "prelude")) (EVar "target")) (EVar "cj")) (EVar "drive")))) (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0")))) (DoExpr (EMatch (EVar "refused") (arm (PCon "Some" (PVar "refusedCj")) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EVar "ppCheckJson") (EVar "refusedCj")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "println") (EApp (EVar "ppCheckJson") (EVar "cj")))) (DoExpr (EIf (EVar "hasErr") (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))))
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
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("driver" "check_plan") ((mem "CheckPlan" true) (mem "PlannedCheck" true) (mem "StoreAsk" true) (mem "librariesPlan" false) (mem "planFront" false) (mem "storePlan" false))))
(DUse false (UseGroup ("driver" "edited_first") ((mem "checkEditedFirst" false) (mem "editedFirstEntry" false) (mem "endEditedFirst" false))))
(DUse false (UseGroup ("driver" "check_many") ((mem "CheckFlags" true) (mem "runCheckManyTargets" false) (mem "runCheckProjectCmd" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "emitWarningLines" false) (mem "locatedProjectDiags" false) (mem "loadCheckPrelude" false) (mem "cjSourceReadJson" false))))
(DUse false (UseGroup ("tools" "check") ((mem "checkModulesReport" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "reportStaleLine" false) (mem "seedCheckedNotice" false) (mem "seedNamedLibraries" false) (mem "stdlibModuleParser" false) (mem "stdlibPartParser" false) (mem "readAsLoaded" false) (mem "noticeOnce" false) (mem "newPartLoad" false) (mem "loadAfter" false) (mem "PartLoad" true) (mem "servedHeadsUnlessProfile" false) (mem "noStoredHeads" false) (mem "PreludeInputs" true))))
(DUse false (UseGroup ("types" "prelude_decls") ((mem "SyntaxPart" true))))
(DUse false (UseGroup ("driver" "module_store") ((mem "checkStoreOfEnv" false) (mem "storedHeads" false))))
(DUse false (UseGroup ("support" "util") ((mem "initList" false) (mem "joinNl" false) (mem "splitNl" false) (mem "startsWith" false) (mem "schemeLineName" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false) (mem "emitTotal" false) (mem "perfArm" false) (mem "emitAbortTotal" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "ppTargetDiag" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "checkTargetJson" false) (mem "checkTargetRefusal" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "flag" false) (mem "lastValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "letBindName" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "moduleTrusted" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesUsing" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "heldSourceOverride" false) (mem "typedFile" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readTargetE" false) (mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "foreignFiles" false) (mem "projectTrust" false) (mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "loadFailureText" false) (mem "loadFailureTextBy" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckDrive" true) (mem "CheckDump" true) (mem "FrontProgram" true) (mem "FrontOutput" true) (mem "Diag" true) (mem "emitOverrideNotes" false) (mem "siblingPairsOf" false) (mem "diagIsError" false) (mem "diagIsWarn" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "ppDiagBuckets" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "renderFileWarnings" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckFiles" true) (mem "entryBucket" false) (mem "loadJudgement" false) (mem "checkJsonFileParts" false) (mem "CheckJson" true) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "Report" true))))
(DUse false (UseGroup ("tools" "mcp_check") ((mem "checkChangedText" false))))
(DTypeSig true "checkHelpText" (TyCon "String"))
(DFunDef false "checkHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka check — Type-check files without running them\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka check [--types | --quiet] [--allow-internal] <file.mdk | dir>...\n")) (ELit (LString "  medaka check --json [--allow-internal] <file.mdk>\n")) (ELit (LString "  medaka check --changed [--since <rev>]\n")) (ELit (LString "\n")) (ELit (LString "  --json            emit the {\"files\":[...]} structured-diagnostics\n")) (ELit (LString "                    envelope instead of human text\n")) (ELit (LString "  --types           show the full inferred-scheme dump, prelude included\n")) (ELit (LString "                    (default: only your own top-level bindings; no effect\n")) (ELit (LString "                    under --json — the envelope carries diagnostics, not\n")) (ELit (LString "                    scheme dumps)\n")) (ELit (LString "  --quiet           print no scheme: only the diagnostics and the line that\n")) (ELit (LString "                    says the check passed\n")) (ELit (LString "  --allow-internal  permit internal-only externs outside stdlib/\n")) (ELit (LString "  --target <name>   refuse a program whose `main` performs a label this\n")) (ELit (LString "                    target profile does not grant (default: [target] in\n")) (ELit (LString "                    medaka.toml, else no target check)\n")) (ELit (LString "  --changed         check the .mdk files under this directory that differ\n")) (ELit (LString "                    from the last commit or are untracked, each with the\n")) (ELit (LString "                    files of its project that depend on it, every file\n")) (ELit (LString "                    of a project whose medaka.toml changed, and the\n")) (ELit (LString "                    files that import one that is gone; takes no file\n")) (ELit (LString "                    and no other flag than --since\n")) (ELit (LString "  --since <rev>     with --changed: the commit to compare with (default:\n")) (ELit (LString "                    HEAD, or the empty tree in a repository that has no\n")) (ELit (LString "                    commit yet)\n")) (ELit (LString "\n")) (ELit (LString "Several files and directories are checked in one process, which is much\n")) (ELit (LString "faster than a call for each, with a verdict line for each file; the exit is\n")) (ELit (LString "1 when any has an error.\n")) (ELit (LString "\n")) (ELit (LString "A check of one file keeps what it found of each module that checked clean,\n")) (ELit (LString "and the next check does not check that module again while its text and what\n")) (ELit (LString "it reads of its imports are unchanged. The store is check/ under\n")) (ELit (LString "$MEDAKA_CACHE_DIR, else $XDG_CACHE_HOME/medaka, else $HOME/.cache/medaka;\n")) (ELit (LString "MEDAKA_CHECK_STORE=<dir> names another, MEDAKA_NO_CHECK_STORE=1 turns it off.\n")))))
(DTypeSig false "checkArgSpec" (TyCon "ArgSpec"))
(DFunDef false "checkArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "check"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--types")))) (ELit (LString "show the full inferred-scheme dump"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "print the diagnostics and the verdict alone"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--target")))) (ELit (LString "NAME"))) (ELit (LString "target profile `main` must fit"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--changed")))) (ELit (LString "check the files that differ from the last commit, with the files that depend on them"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--since")))) (ELit (LString "REV"))) (ELit (LString "with --changed: the commit to compare with")))))))
(DTypeSig false "runCheckChangedCmd" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckChangedCmd" ((PVar "since")) (EBlock (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EApp (EVar "installedRoot") (ELit LUnit))) (ELit (LString "stdlib")))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "loadCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "checkChangedText") (EVar "prelude")) (EVar "since")))))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check --changed: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "hasError"))) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EVar "text"))) (DoExpr (EIf (EVar "hasError") (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))
(DTypeSig true "runCheckCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCheckCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "checkArgSpec")) (EVar "argv"))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "perfT0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoLet false false (PVar "allowInternal") (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (DoLet false false (PVar "typesMode") (EApp (EApp (EVar "flag") (ELit (LString "--types"))) (EVar "a"))) (DoLet false false (PVar "quiet") (EApp (EApp (EVar "flag") (ELit (LString "--quiet"))) (EVar "a"))) (DoLet false false (PVar "schemes") (EIf (EVar "quiet") (EVar "NoSchemes") (EIf (EVar "typesMode") (EVar "AllSchemes") (EVar "OwnSchemes")))) (DoLet false false (PVar "manyFlags") (ERecordCreate "CheckFlags" ((fa "cfTypes" (EVar "typesMode")) (fa "cfArgs" (EBinOp "++" (EBinOp "++" (EIf (EVar "typesMode") (EListLit (ELit (LString "--types"))) (EListLit)) (EIf (EVar "allowInternal") (EListLit (ELit (LString "--allow-internal"))) (EListLit))) (EMatch (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")) (arm (PCon "Some" (PVar "t")) () (EListLit (ELit (LString "--target")) (EVar "t"))) (arm (PCon "None") () (EListLit)))))))) (DoLet false false (PVar "since") (EApp (EApp (EVar "lastValue") (ELit (LString "--since"))) (EVar "a"))) (DoLet false false (PVar "changedMode") (EApp (EApp (EVar "flag") (ELit (LString "--changed"))) (EVar "a"))) (DoLet false false (PVar "hasOther") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "jsonMode") (EVar "typesMode")) (EVar "quiet")) (EVar "allowInternal")) (EApp (EVar "isSome") (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a")))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "a") "positionals"))))) (DoExpr (EMatch (EFieldAccess (EVar "a") "positionals") (arm PWild ((GBool (EBinOp "&&" (EApp (EVar "isSome") (EVar "since")) (EApp (EVar "not") (EVar "changedMode"))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --since goes with --changed")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EBinOp "&&" (EVar "changedMode") (EVar "hasOther")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --changed takes no file and no other flag than --since")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EBinOp "&&" (EVar "quiet") (EBinOp "||" (EVar "jsonMode") (EVar "typesMode"))))) (EBlock (DoLet false false (PVar "other") (EIf (EVar "jsonMode") (ELit (LString "--json")) (ELit (LString "--types")))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka check: --quiet and ")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString " do not combine"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm PWild ((GBool (EVar "changedMode"))) (EApp (EVar "runCheckChangedCmd") (EVar "since"))) (arm (PList) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EVar "runCheckProjectCmd") (EVar "manyFlags"))) (arm (PList (PVar "target")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "jsonMode")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "target")))))) (EApp (EApp (EVar "runCheckManyTargets") (EVar "manyFlags")) (EListLit (EVar "target")))) (arm (PCons PWild (PCons PWild PWild)) ((GBool (EApp (EVar "not") (EVar "jsonMode")))) (EApp (EApp (EVar "runCheckManyTargets") (EVar "manyFlags")) (EFieldAccess (EVar "a") "positionals"))) (arm (PList (PVar "typed")) () (EBlock (DoLet false false (PVar "target") (EApp (EVar "typedFile") (EVar "typed"))) (DoExpr (EApp (EVar "perfArm") (EVar "perfT0"))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EApp (EApp (EVar "lastValue") (ELit (LString "--target"))) (EVar "a"))) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoExpr (EMatch (EApp (EVar "readPreludeSources") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "prelude")) () (EBlock (DoExpr (EApp (EVar "loadCheckPrelude") (EVar "prelude"))) (DoLet false false (PVar "notice") (EApp (EVar "noticeOnce") (ELam ((PVar "msg")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EVar "None")) (EApp (EVar "Some") (EVar "msg")))))) (DoLet false false (PVar "parseModule") (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "notice")) (EVar "prelude"))) (DoLet false true (PVar "seedLibraries") (ELam ((PVar "owned")) (ELam ((PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "stale")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "notice")) (EApp (EMethodRef "toList") (EVar "stale")))) (DoExpr (EVar "served")))))) (DoExpr (EIf (EVar "jsonMode") (EBlock (DoLet false false PWild (EIf (EVar "typesMode") (EApp (EVar "ePutStrLn") (ELit (LString "medaka check: --types has no effect under --json; the envelope carries no scheme dump"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runCheckJsonCmd") (ERecordCreate "CheckFiles" ((fa "cfParse" (EVar "parseModule")) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (EVar "seedLibraries")) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (EVar "perfOn")) (EVar "perfT0")) (EVar "allowInternal")) (EVar "prelude")) (EVar "target")))) (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "check"))) (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "read")) () (EBlock (DoLet false false (PTuple (PVar "second") (PVar "tsrc")) (EApp (EApp (EVar "editedFirstEntry") (EVar "target")) (EVar "read"))) (DoLet false true (PVar "planOf") (ELam ((PVar "judging")) (ELam ((PVar "text")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "text"))) (DoLet false false (PVar "parts") (EApp (EVar "newPartLoad") (ELit LUnit))) (DoLet false false (PVar "kept") (EMatch (EApp (EVar "checkStoreOfEnv") (ELit LUnit)) (arm (PCon "Ok" (PVar "found")) () (EIf (EApp (EVar "isNone") (EUnOp "!" (EVar "selectedProfile"))) (EVar "found") (EVar "None"))) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EVar "msg"))) (DoExpr (EVar "None")))))) (DoLet false false (PVar "missed") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "headsParser") (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stdlibPartParser") (EVar "HeadsPart")) (EApp (EApp (EApp (EVar "option") (EVar "noStoredHeads")) (ELam ((PVar "store")) (EApp (EApp (EVar "storedHeads") (EVar "store")) (EVar "missed")))) (EVar "kept"))) (EVar "target")) (EVar "parts")) (EVar "notice")) (EVar "prelude"))) (arm (PCon "Some" PWild) () (EVar "parseModule")))) (DoLet false true (PVar "planned") (ELam ((PTuple (PVar "first") (PVar "notes"))) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "judging")) (EApp (EVar "emitOverrideNotes") (EVar "notes")) (ELit LUnit))) (DoLet false false (PVar "mods") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "first"))) (DoLet false false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PTuple (PVar "flatStdlib") (PVar "ownedStdlib")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (DoLet false false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "flatStdlib")) (EVar "ownedStdlib")) ((fa "diSibling" (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "first")))))) (DoLet false true (PVar "again") (ELam ((PVar "keep")) (ELam ((PVar "from")) (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EApp (EApp (EApp (EVar "loadAfter") (EVar "parts")) (EVar "keep")) (EVar "parseModule"))) (EApp (EApp (EVar "readAsLoaded") (EVar "from")) (EVar "held"))) (EVar "target")) (EVar "roots")) (arm (PCon "Err" (PVar "lerr")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EApp (EApp (EApp (EApp (EVar "loadFailureText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (DoExpr (EVar "from")))) (arm (PCon "Ok" (PTuple (PVar "whole") PWild)) () (EVar "whole")))))) (DoLet false false (PVar "plan") (EMatch (EVar "kept") (arm (PCon "Some" (PVar "store")) () (EBlock (DoLet false false (PTuple (PVar "libraries") (PVar "named")) (EApp (EApp (EApp (EApp (EApp (EVar "seedNamedLibraries") (EVar "notice")) (EFieldAccess (EVar "store") "stCompiler")) (EVar "prelude")) (EVar "ownedStdlib")) (EVar "first"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "named")))) (EApp (EVar "initList") (EVar "first"))) (EApp (EApp (EApp (EApp (EApp (EVar "librariesPlan") (EVar "inputs")) (EVar "libraries")) (EVar "parts")) (EVar "again")) (EVar "first")) (EBlock (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "second")) (EApp (EVar "not") (EVar "judging"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkEditedFirst") (EVar "allowInternal")) (EVar "target")) (EVar "named")) (EVar "inputs")) (EVar "parts")) (EUnOp "!" (EVar "missed"))) (EVar "first")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "storePlan") (ERecordCreate "StoreAsk" ((fa "saStore" (EVar "store")) (fa "saPrelude" (EVar "prelude")) (fa "saInputs" (EVar "inputs")) (fa "saLibraries" (EVar "libraries")) (fa "saNamed" (EVar "named")) (fa "saTrusted" (EApp (EApp (EVar "moduleTrusted") (EVar "allowInternal")) (EVar "trusted"))) (fa "saParts" (EVar "parts")) (fa "saMissed" (EVar "missed"))))) (EVar "again")) (EVar "first")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "librariesPlan") (EVar "inputs")) (EApp (EApp (EVar "seedLibraries") (EVar "ownedStdlib")) (EVar "first"))) (EVar "parts")) (EVar "again")) (EVar "first"))))) (DoExpr (ERecordCreate "PlannedCheck" ((fa "pcPlan" (EVar "plan")) (fa "pcInputs" (EVar "inputs")) (fa "pcTrusted" (EVar "trusted")) (fa "pcClasses" (EVar "classes")))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "planned")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (EVar "headsParser")) (EVar "held")) (EVar "target")) (EVar "roots")))))))) (DoLet false true (PVar "frontOf") (ELam ((PVar "checked")) (EApp (EApp (EApp (EApp (EApp (EVar "planFront") (EVar "checked")) (EVar "allowInternal")) (EVar "roots")) (EVar "prelude")) (EVar "target")))) (DoLet false true (PVar "judge") (ELam ((PVar "path")) (ELam ((PVar "text")) (EIf (EBinOp "/=" (EVar "path") (EVar "target")) (EApp (EApp (EApp (EVar "judgeText") (EVar "stdlibDir")) (EVar "path")) (EVar "text")) (EMatch (EApp (EApp (EVar "planOf") (EVar "True")) (EVar "text")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EApp (EApp (EApp (EVar "loadJudgement") (EVar "stdlibDir")) (EVar "text")) (EVar "target")) (EVar "lerr"))) (arm (PCon "Ok" (PVar "checked")) () (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "entry")) (EApp (EApp (EVar "entryBucket") (EVar "entry")) (EFieldAccess (EApp (EVar "frontOf") (EVar "checked")) "foDiags")))) (EApp (EVar "last") (EFieldAccess (EFieldAccess (EVar "checked") "pcPlan") "ckLoaded"))))))))) (DoExpr (EMatch (EApp (EApp (EVar "planOf") (EVar "False")) (EVar "tsrc")) (arm (PCon "Err" (PVar "lerr")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EApp (EApp (EVar "loadFailureTextBy") (EVar "judge")) (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "lerr")))) (arm (PCon "Ok" (PVar "checked")) () (EBlock (DoLet false false (PVar "plan") (EFieldAccess (EVar "checked") "pcPlan")) (DoLet false false (PVar "perfTLoad") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "load"))) (EBinOp "-" (EVar "perfTLoad") (EVar "perfT0"))) (EVar "target"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkRoute") (EVar "second")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "foreignFiles") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EFieldAccess (EVar "plan") "ckLoaded")))) (EVar "plan")) (EApp (EVar "frontOf") (EVar "checked"))) (EVar "schemes")) (ERecordCreate "CheckEntry" ((fa "typed" (EVar "target")) (fa "text" (EVar "tsrc")) (fa "prelude" (EVar "prelude")))))) (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfTLoad"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0"))))))))))))))))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka check [--json | --types | --quiet] [--allow-internal] [--target <profile>] [<file.mdk> | <dir> ...]; --json takes one file.mdk")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "checkRoute" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "CheckPlan") (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyFun (TyCon "Schemes") (TyFun (TyCon "CheckEntry") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "checkRoute" ((PVar "second") (PVar "foreignOf") (PVar "plan") (PVar "front") (PVar "schemes") (PVar "entry")) (EBlock (DoExpr (EApp (EVar "endEditedFirst") (EVar "second"))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "ckProgram") (arm (POr (PCon "FrontFile" (PVar "file")) (PCon "FrontNamedFile" PWild (PVar "file"))) () (EApp (EApp (EApp (EApp (EApp (EVar "checkFileReport") (EVar "schemes")) (EVar "entry")) (EFieldAccess (EVar "file") "path")) (EFieldAccess (EVar "file") "decls")) (EVar "front"))) (arm (PCon "FrontGraph" (PVar "mods") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "checkProjectReport") (EVar "foreignOf")) (EVar "schemes")) (EVar "entry")) (EVar "mods")) (EVar "front")))))))
(DData Private "Schemes" () ((variant "OwnSchemes" (ConPos)) (variant "AllSchemes" (ConPos)) (variant "NoSchemes" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Schemes")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnSchemes") (PCon "OwnSchemes")) () (EVar "True")) (arm (PTuple (PCon "AllSchemes") (PCon "AllSchemes")) () (EVar "True")) (arm (PTuple (PCon "NoSchemes") (PCon "NoSchemes")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Private "CheckEntry" () ((variant "CheckEntry" (ConNamed (field "typed" (TyCon "String")) (field "text" (TyCon "String")) (field "prelude" (TyCon "PreludeInputs"))))) ())
(DTypeSig false "checkFileReport" (TyFun (TyCon "Schemes") (TyFun (TyCon "CheckEntry") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "checkFileReport" ((PVar "schemes") (PVar "entry") (PVar "file") (PVar "decls") (PVar "front")) (EBlock (DoLet false false (PVar "diags") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "front") "foDiags"))) (DoLet false false (PVar "errs") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EVar "diags"))) (DoLet false false (PVar "dumpLines") (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "Some" (PVar "d")) () (EFieldAccess (EVar "d") "cdLines")) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "dump") (EApp (EVar "stripWarningLines") (EApp (EVar "joinNl") (EVar "dumpLines")))) (DoLet false false (PVar "filtered") (EApp (EApp (EVar "userSchemeLines") (EVar "decls")) (EVar "dump"))) (DoLet false false PWild (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EVar "checkTargetGate") (EVar "entry")) (EFieldAccess (EVar "d") "cdDrive"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EVar "schemes") (arm (PCon "AllSchemes") () (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "dump")))) (arm (PCon "OwnSchemes") () (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "filtered")))) (arm (PCon "NoSchemes") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "/=" (EVar "schemes") (EVar "AllSchemes")) (EApp (EVar "putStrLn") (EApp (EApp (EVar "checkOkLine") (EFieldAccess (EVar "entry") "typed")) (EVar "filtered"))) (ELit LUnit))) (DoLet false false (PVar "mainWarns") (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "emitLocatedWarnings") (EFieldAccess (EVar "entry") "text")) (EVar "file")) (EBinOp "++" (EVar "warns") (EVar "mainWarns")))) (DoExpr (ELit LUnit)))) (arm PWild () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EFieldAccess (EVar "entry") "text"))) (EVar "file"))) (EVar "errs"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "checkProjectReport" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "Schemes") (TyFun (TyCon "CheckEntry") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "checkProjectReport" ((PVar "foreignOf") (PVar "schemes") (PVar "entry") (PVar "mods") (PVar "front")) (EMatch (EFieldAccess (EVar "front") "foDriven") (arm (PCon "None") () (EApp (EVar "dieMsg") (EApp (EVar "ppDiagBuckets") (EFieldAccess (EVar "front") "foDiags")))) (arm (PCon "Some" (PVar "dump")) () (EMatch (EApp (EApp (EVar "locatedProjectDiags") (EVar "foreignOf")) (EFieldAccess (EVar "front") "foDiags")) (arm (PTuple (PCon "Some" (PVar "errText")) PWild PWild) () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "errText"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PTuple (PCon "None") (PVar "projWarns") (PVar "hiddenCount")) () (EBlock (DoLet false false (PVar "report") (EApp (EVar "stripWarningLines") (EApp (EVar "checkModulesReport") (EFieldAccess (EVar "front") "foReport")))) (DoExpr (EApp (EApp (EVar "checkTargetGate") (EVar "entry")) (EFieldAccess (EVar "dump") "cdDrive"))) (DoExpr (EIf (EBinOp "/=" (EVar "schemes") (EVar "NoSchemes")) (EApp (EVar "putStrLn") (EApp (EVar "displayText") (EVar "report"))) (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "checkOkLine") (EFieldAccess (EVar "entry") "typed")) (EVar "report")))) (DoExpr (EApp (EVar "emitWarningLines") (EApp (EApp (EDictApp "flatMap") (EVar "renderFileWarnings")) (EVar "projWarns")))) (DoExpr (EApp (EVar "emitHiddenDiagNote") (EVar "hiddenCount"))) (DoLet false false (PVar "mainWarns") (EMatch (EApp (EVar "last") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods"))) (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "edecls"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "emitLocatedWarnings") (EFieldAccess (EVar "entry") "text")) (EFieldAccess (EVar "entry") "typed")) (EVar "mainWarns")))))))))
(DTypeSig false "checkTargetGate" (TyFun (TyCon "CheckEntry") (TyFun (TyCon "CheckDrive") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkTargetGate" ((PVar "entry") (PVar "drive")) (EMatch (EApp (EApp (EApp (EApp (EVar "checkTargetRefusal") (EFieldAccess (EVar "entry") "prelude")) (EFieldAccess (EVar "entry") "typed")) (EFieldAccess (EVar "drive") "cdPaths")) (EVar "drive")) (arm (PList) () (ELit LUnit)) (arm (PVar "ds") () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppTargetDiag") (EFieldAccess (EVar "entry") "typed")) (EFieldAccess (EVar "entry") "text"))) (EVar "ds"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DTypeSig false "runCheckJsonCmd" (TyFun (TyCon "CheckFiles") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyFun (TyCon "Bool") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "runCheckJsonCmd" ((PVar "files") (PVar "perfOn") (PVar "perfT0") (PVar "allowInternal") (PVar "prelude") (PVar "target")) (EMatch (EApp (EVar "readTargetE") (EVar "target")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoLet false false (PVar "why") (EIf (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "target"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "it is a directory, and `--json` takes one .mdk file; `medaka check ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "` checks every file in it")))) (EVar "e"))) (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "cjSourceReadJson") (EVar "target")) (EVar "why")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "tsrc")) () (EBlock (DoLet false false (PVar "held") (ERecordUpdate (EVar "files") ((fa "cfRead" (EApp (EApp (EVar "heldSourceOverride") (EVar "target")) (EVar "tsrc")))))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr") (PVar "drive")) (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "held")) (EVar "allowInternal")) (EVar "prelude")) (EVar "target"))) (DoLet false false (PVar "refused") (EIf (EVar "hasErr") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetJson") (EVar "checkTargetRefusal")) (EVar "prelude")) (EVar "target")) (EVar "cj")) (EVar "drive")))) (DoLet false false (PVar "perfTCheck") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "check"))) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0"))) (EVar "target"))) (DoExpr (EApp (EApp (EVar "emitTotal") (EVar "perfOn")) (EBinOp "-" (EVar "perfTCheck") (EVar "perfT0")))) (DoExpr (EMatch (EVar "refused") (arm (PCon "Some" (PVar "refusedCj")) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EVar "ppCheckJson") (EVar "refusedCj")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EVar "ppCheckJson") (EVar "cj")))) (DoExpr (EIf (EVar "hasErr") (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))))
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
