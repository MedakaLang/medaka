# META
source_lines=584
stages=DESUGAR,MARK
# SOURCE
-- `medaka lint`: its flags, the pairings it refuses, the registry views and the baseline
-- and exemption files.  The engine is `tools/lint_cmd.mdk`.

import driver.cli_args.{requireArgs}
import driver.cli_diagnostics.{dieMsg, emitWarningLines}
import support.util.{joinNl, joinWith, filterList, contains, listLen}
import support.stage_count.{stageExit}
import support.path.{canonicalOrSelf, hostTextAt}
import args.{
  ArgSpec, Args(..), spec, switch, value, flag, flagValue, withStrictDash
}
import driver.diagnostic_value.{
  FileDiags(..), Diag(..), diagIdIsSyntax, Severity(..)
}
import driver.diag_text.{ppDiagOrBare, ppDiagCliSrc}
import driver.diag_json.{cjAllToJson}
import tools.lint.{
  StdlibIndex, StdlibIndexError, indexForRun, allRuleNames, splitLintNames,
  PackageSplit(..), splitByPackages
}
import tools.lint_cache.{storeEntries}
import tools.lint_changed.{ChangedTargets(..), changedTargets, lintChanged}
import tools.lint_baseline.{
  LintExempt, writeBaseline, readLintBaseline, readLintExempt,
  renderLintBaseline
}
import tools.lint_cmd.{
  explainRule, lintCacheCtx, renderRuleRowsJson, renderRuleRowsNames,
  renderRuleRowsText, rulesPageMarkdown, rulesReferenceMarkdown, selectRuleRows,
  runLintJsonCmd, lintFilesToDiagTriples, baselineFileCodes, runProjectReport,
  resolveLintTargets, lintFilesGo, LintRun(..), BaselineSource(..), lintRunOf,
  inactiveInternalRuleUse, settingsFault, faultEntry, namedPaths
}
import support.cli_targets.{lintTargetExists}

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
--   --changed            lint the files that differ from a commit and report only
--                        the findings the change added (lint_changed.mdk)
--   --since=<rev>        with --changed: the commit, HEAD when not given
-- A `medaka-lint.toml` above a target turns --internal, --baseline and --exempt on
-- for it (lint_settings.mdk); a flag that is given replaces what the file says.
-- Target resolution:
--   ≥1 explicit file args   → lint each in order
--   single directory arg    → lint every .mdk under that dir, recursively (sorted)
--   no file arg             → find medaka.toml project root, lint every .mdk under it
--     (note: recursive — subdirectories are walked; dot-entries are skipped)
-- Exit 0 unless a SevError finding exists (only via --deny in v1 report mode).
-- Declaration order is the roster order.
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
      switch
        ["--changed"]
        "report only the findings that the files changed since a commit added",
      value ["--since"] "REV" "with --changed: the commit to compare with",
      switch ["--list-rules"] "list every rule with its metadata",
      switch
        ["--markdown"]
        "with --list-rules: render docs/ops/LINT-RULES.md, or docs/reference/lint-rules.md with --scope=universal",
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

export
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
-- renders a page, so it takes no format flag and no filter but `--scope=universal`,
-- which names the page for users.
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
  "--changed",
  "--since",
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
  let scopes =
    if flagValue "--scope" a == Some "universal" then [] else ["--scope"]
  let bad =
    filter
      (flagGiven a)
      (["--json", "--names", "--ratchet", "--tier"] ++ scopes)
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
    putStr (if isSome (flagValue "--scope" a) then
      rulesReferenceMarkdown
    else
      rulesPageMarkdown)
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
runLintExplain a = match optionOr "" (flagValue "--explain" a)
  "" => dieMsg "medaka lint: --explain needs a rule name"
  name => match explainRule name
    Err msg => dieMsg "medaka lint: \{msg}"
    Ok text => putStrLn text

runLintTargets : Args -> <IO> Unit
runLintTargets a =
  -- `args.mdk` accepts `--deny=a,b` and `--deny a,b` and hands back one value,
  -- which `splitLintNames` splits.  `.githooks/pre-commit:164` uses `--deny=…` and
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
  assertChangedFlagsCoherent a
  let jsonMode = flag "--json" a
  let baselineArg = flagValue "--baseline" a
  let writeBaselineArg = flagValue "--write-baseline" a
  assertBaselineFlagsCoherent baselineArg writeBaselineArg fixMode
  let exemptArg = flagValue "--exempt" a
  let fileArgs = a.positionals
  assertLintTargetsExist fileArgs
  let asked = lintChangedTargets a
  let named = match asked
    Some targets => targets.ctLinted
    None => resolveLintTargets fileArgs
  -- C3 (docs/ops/CLI-CONFORMANCE.md §3): `lint`'s empty-target cell was the
  -- worst of the three — it printed NOTHING and exited 0, so a directory that
  -- resolved to no .mdk files was byte-indistinguishable from a clean lint of a
  -- real corpus.  Converge on the one pair every verb uses: (stderr, 1).  This
  -- sits BEFORE the `--json` branch deliberately: a machine consumer must learn
  -- that its target set was empty too, and an error on stderr leaves stdout's
  -- one-JSON-document rule intact (C4).
  -- A change that touches no `.mdk` file is a clean answer, not a mistyped target.
  if isNone asked then assertLintTargetsNonEmpty named
  -- A baseline stands for every file it was asked of, so one of them left out
  -- refuses it.
  let PackageSplit { lintable = files, refused } =
    if isSome writeBaselineArg then
      PackageSplit { lintable = named, refused = [] }
    else
      splitByPackages named
  let changed = map (targets => { targets | ctLinted = files }) asked
  each (reportRefused jsonMode) refused
  let faulty = map (faultEntry << fst) refused
  assertSettingsRead named
  assertInternalRulesReachable
    (flag "--internal" a)
    (onlyNames ++ denyNames)
    named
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
        putStr (cjAllToJson (faulty ++ map faultEntry faults))
      else
        each (ePutStrLn << lintIndexErrorText) faults
      stageExit 1
    Ok stdlibIdx =>
      runLintWithIndex
        stdlibIdx
        a
        disableNames
        onlyNames
        denyNames
        fixMode
        (if jsonMode then JsonReport faulty else TextReport)
        baselineArg
        writeBaselineArg
        exemptArg
        changed
        files
  if not (isEmpty refused) then stageExit 1

-- A package fault found for the linted paths prints as `medaka check` prints it.
lintIndexErrorText : StdlibIndexError -> String
lintIndexErrorText fault =
  ppDiagOrBare (ppDiagCliSrc fault.source fault.path) fault.diagnostic

-- What a project whose packages are invalid keeps from being linted, after its fault;
-- the fault itself is in the document of a `--json` report.
reportRefused : Bool -> (StdlibIndexError, List String) -> <IO> Unit
reportRefused jsonMode (fault, paths) =
  if not jsonMode then ePutStrLn (lintIndexErrorText fault)
  ePutStrLn
    "medaka lint: not linted, since the packages of the project are not valid (\{fault.path}): \{namedPaths paths}"

-- How a run reports; a `--json` document opens with the entries it is given.
-- lint-disable-next-line rule-clone-type
data ReportFormat = TextReport | JsonReport (List FileDiags)

runLintWithIndex : StdlibIndex ->
  Args ->
  List String ->
  List String ->
  List String ->
  Bool ->
  ReportFormat ->
  Option String ->
  Option String ->
  Option String ->
  Option ChangedTargets ->
  List String ->
  <IO> Unit
runLintWithIndex stdlibIdx a disableNames onlyNames denyNames fixMode format baselineArg writeBaselineArg exemptArg changed files =
  -- The baseline keys on paths relative to the process's working directory (see
  -- lint_baseline.mdk's header), so the anchor is resolved once, here, and
  -- handed down alongside the parsed rows.
  let cwd = canonicalOrSelf "."
  let baseline = loadLintBaselineCtx cwd baselineArg
  let exempt = loadLintExempt cwd exemptArg
  let multiFile = match files
    _ :: _ :: _ => True
    _ => False
  let run = { lintRunOf stdlibIdx disableNames onlyNames denyNames |
    lrInternal = flag "--internal" a,
    lrExempt = exempt,
    lrBaseline = baseline,
    lrFix = fixMode,
    lrUnsafe = flag "--unsafe-fixes" a,
    lrMulti = multiFile,
  }
  if isSome writeBaselineArg then
    runLintWriteBaselineCmd
      { run | lrBaseline = NoBaseline }
      cwd
      (optionOr "" writeBaselineArg)
      files
  else match (format, changed)
    (JsonReport faulty, _) => runLintJsonCmd run faulty files
    (TextReport, Some targets) =>
      let cacheCtx = lintCacheCtx (flag "--cache" a) False
      if lintChanged run cacheCtx targets then stageExit 1
    (TextReport, None) => reportTargets run a files

-- The text report of the files a run names, or `--fix` over them.
reportTargets : LintRun -> Args -> List String -> <IO> Unit
reportTargets run a files =
  let fixMode = run.lrFix
  let multiFile = run.lrMulti
  let cacheCtx = lintCacheCtx (flag "--cache" a) fixMode
  let (perFileErr, entries) = lintFilesGo run cacheCtx files
  -- Project rules only run in the multi-file REPORT path; a single target or
  -- --fix produces nothing (need ≥2 files), keeping single-file output identical.
  let crossErr =
    if multiFile && not fixMode then runProjectReport run entries else False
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

-- `--changed` names the files itself, and its answer is a text report: it neither
-- rewrites files nor prints the `--json` envelope, whose readers take a file's
-- diagnostics for all of them.
assertChangedFlagsCoherent : Args -> <IO> Unit
assertChangedFlagsCoherent a =
  let other = filter (flagGiven a) ["--fix", "--json", "--write-baseline"]
  if not (flag "--changed" a) then
    if isSome (flagValue "--since" a) then
      dieMsg "medaka lint: --since goes with --changed"
  else if not (isEmpty a.positionals) then
    dieMsg "medaka lint: --changed takes no file"
  else if not (isEmpty other) then
    dieMsg
      "medaka lint: \{joinWith ", " other} cannot be combined with --changed"

lintChangedTargets : Args -> <IO> Option ChangedTargets
lintChangedTargets a =
  if not (flag "--changed" a) then
    None
  else match changedTargets (optionOr "HEAD" (flagValue "--since" a))
    Err why =>
      dieMsg "medaka lint --changed: \{why}"
      None
    Ok targets => Some targets

-- `--unsafe-fixes` widens what `--fix` applies; alone it would be accepted and
-- do nothing, which reads as a clean run.
assertUnsafeFixesNeedFix : Args -> <IO> Unit
assertUnsafeFixesNeedFix a =
  if flag "--unsafe-fixes" a && not (flag "--fix" a) then
    dieMsg "medaka lint: --unsafe-fixes requires --fix"

-- An unreadable or malformed baseline is fatal, never an empty one: a baseline
-- that answers "no rows, so nothing exceeds" reports green for every file in the
-- tree (lint_baseline.mdk's invariant).
loadLintBaselineCtx : String -> Option String -> <IO> BaselineSource
loadLintBaselineCtx _ None = SettingsBaseline
loadLintBaselineCtx cwd (Some path) = match readLintBaseline path
  Err msg =>
    dieMsg "medaka lint: \{msg}"
    NoBaseline
  Ok base => GivenBaseline cwd base

-- Same rule for the exemption table: a table that cannot be read or has a row
-- it cannot justify ends the run, rather than exempting nothing.
loadLintExempt : String -> Option String -> <IO> Option LintExempt
loadLintExempt _ None = None
loadLintExempt cwd (Some path) = match readLintExempt allRuleNames cwd path
  Err msg =>
    dieMsg "medaka lint: \{msg}"
    None
  Ok table => Some table

-- `--write-baseline`: regenerate the file from THIS run rather than reporting
-- against it.  Counts are read off the same per-file diagnostic triples the
-- `--json` surface emits, so what gets pinned is exactly what a report would
-- have found — a baseline can never be written from a different derivation than
-- the one that checks it.
runLintWriteBaselineCmd : LintRun ->
  String ->
  String ->
  List String ->
  <IO> Unit
runLintWriteBaselineCmd run cwd out files =
  let triples = lintFilesToDiagTriples run files
  let parseFailures = flatMap lintBaselineParseFailures triples
  if listLen parseFailures > 0 then
    emitWarningLines parseFailures
    stageExit 1
  else
    let perFile = map (t => baselineFileCodes cwd t) triples
    match writeBaseline out (renderLintBaseline perFile)
      Err msg =>
        dieMsg "medaka lint: cannot write `\{out}`: \{hostTextAt out msg}"
      Ok _ =>
        ePutStrLn
          "medaka lint: wrote \{out} from \{intToString (listLen files)} file(s)"

lintBaselineParseFailures : FileDiags -> List String
lintBaselineParseFailures file =
  map
    (ppDiagCliSrc file.source file.path)
    (filter isLintParseDiagnostic file.diags)

isLintParseDiagnostic : Diag -> Bool
isLintParseDiagnostic (Diag _ code _ _ _ _ _) = diagIdIsSyntax code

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
-- An empty value, `--disable=`, splits to `[""]`, which is refused by name.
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

assertSettingsRead : List String -> <IO> Unit
assertSettingsRead files = match settingsFault files
  Some why => dieMsg "medaka lint: \{why}"
  None => ()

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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "emitWarningLines" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinWith" false) (mem "filterList" false) (mem "contains" false) (mem "listLen" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "flag" false) (mem "flagValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "Diag" true) (mem "diagIdIsSyntax" false) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagOrBare" false) (mem "ppDiagCliSrc" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "StdlibIndex" false) (mem "StdlibIndexError" false) (mem "indexForRun" false) (mem "allRuleNames" false) (mem "splitLintNames" false) (mem "PackageSplit" true) (mem "splitByPackages" false))))
(DUse false (UseGroup ("tools" "lint_cache") ((mem "storeEntries" false))))
(DUse false (UseGroup ("tools" "lint_changed") ((mem "ChangedTargets" true) (mem "changedTargets" false) (mem "lintChanged" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "LintExempt" false) (mem "writeBaseline" false) (mem "readLintBaseline" false) (mem "readLintExempt" false) (mem "renderLintBaseline" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "explainRule" false) (mem "lintCacheCtx" false) (mem "renderRuleRowsJson" false) (mem "renderRuleRowsNames" false) (mem "renderRuleRowsText" false) (mem "rulesPageMarkdown" false) (mem "rulesReferenceMarkdown" false) (mem "selectRuleRows" false) (mem "runLintJsonCmd" false) (mem "lintFilesToDiagTriples" false) (mem "baselineFileCodes" false) (mem "runProjectReport" false) (mem "resolveLintTargets" false) (mem "lintFilesGo" false) (mem "LintRun" true) (mem "BaselineSource" true) (mem "lintRunOf" false) (mem "inactiveInternalRuleUse" false) (mem "settingsFault" false) (mem "faultEntry" false) (mem "namedPaths" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "lintTargetExists" false))))
(DTypeSig false "lintArgSpec" (TyCon "ArgSpec"))
(DFunDef false "lintArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "lint"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--fix")))) (ELit (LString "rewrite fixable findings in place"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--unsafe-fixes")))) (ELit (LString "with --fix: also apply fixes that may change behaviour"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--cache")))) (ELit (LString "reuse per-file results for unchanged files"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--disable")))) (ELit (LString "r1,r2,..."))) (ELit (LString "suppress findings from the named rules"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--only")))) (ELit (LString "r1,..."))) (ELit (LString "keep only findings from the named rules"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--deny")))) (ELit (LString "r1,..."))) (ELit (LString "promote findings from the named rules to error"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--baseline")))) (ELit (LString "<file>"))) (ELit (LString "error only where a file's per-rule count exceeds its row in <file>"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--write-baseline")))) (ELit (LString "<file>"))) (ELit (LString "regenerate <file> from this run instead of reporting"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--exempt")))) (ELit (LString "<file>"))) (ELit (LString "drop each listed file's findings of its listed rules"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--changed")))) (ELit (LString "report only the findings that the files changed since a commit added"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--since")))) (ELit (LString "REV"))) (ELit (LString "with --changed: the commit to compare with"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--list-rules")))) (ELit (LString "list every rule with its metadata"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--markdown")))) (ELit (LString "with --list-rules: render docs/ops/LINT-RULES.md, or docs/reference/lint-rules.md with --scope=universal"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--scope")))) (ELit (LString "universal|internal"))) (ELit (LString "with --list-rules: keep one scope"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--ratchet")))) (ELit (LString "gated|baselined"))) (ELit (LString "with --list-rules: keep one ratchet"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--tier")))) (ELit (LString "file|cross"))) (ELit (LString "with --list-rules: keep one rule tier"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--names")))) (ELit (LString "with --list-rules: print only the rule names"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--explain")))) (ELit (LString "<rule>"))) (ELit (LString "print a rule's summary and documentation"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--internal")))) (ELit (LString "run the internal-scope rules on every target, manifest or not")))))))
(DTypeSig true "runLintCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "lintArgSpec")) (EVar "argv0"))) (DoExpr (EIf (EApp (EApp (EVar "flag") (ELit (LString "--list-rules"))) (EVar "a")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "assertRegistryViewFlags") (ELit (LString "--list-rules"))) (EVar "listRulesBannedFlags")) (EVar "a"))) (DoExpr (EApp (EVar "runLintListRules") (EVar "a")))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--explain"))) (EVar "a"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "assertRegistryViewFlags") (ELit (LString "--explain"))) (EVar "explainBannedFlags")) (EVar "a"))) (DoExpr (EApp (EVar "runLintExplain") (EVar "a")))) (EBlock (DoExpr (EApp (EVar "assertNoListOnlyFlags") (EVar "a"))) (DoExpr (EApp (EVar "runLintTargets") (EVar "a")))))))))
(DTypeSig false "lintRunFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lintRunFlags" () (EListLit (ELit (LString "--fix")) (ELit (LString "--unsafe-fixes")) (ELit (LString "--cache")) (ELit (LString "--internal")) (ELit (LString "--disable")) (ELit (LString "--only")) (ELit (LString "--deny")) (ELit (LString "--baseline")) (ELit (LString "--write-baseline")) (ELit (LString "--exempt")) (ELit (LString "--changed")) (ELit (LString "--since"))))
(DTypeSig false "listRulesBannedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "listRulesBannedFlags" () (EBinOp "++" (EListLit (ELit (LString "--explain"))) (EVar "lintRunFlags")))
(DTypeSig false "explainBannedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "explainBannedFlags" () (EBinOp "++" (EListLit (ELit (LString "--json")) (ELit (LString "--markdown")) (ELit (LString "--names")) (ELit (LString "--scope")) (ELit (LString "--ratchet")) (ELit (LString "--tier"))) (EVar "lintRunFlags")))
(DTypeSig false "flagGiven" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "flagGiven" ((PVar "a") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "flag") (EVar "n")) (EVar "a")) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (EVar "n")) (EVar "a")))))
(DTypeSig false "assertRegistryViewFlags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertRegistryViewFlags" ((PVar "mode") (PVar "banned") (PVar "a")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EVar "banned"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "a") "positionals"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " takes no target paths")))) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "bad"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " cannot be combined with "))) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString "")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mode") (ELit (LString "--list-rules"))) (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a"))) (EApp (EVar "assertMarkdownTakesNoFilter") (EVar "a")) (ELit LUnit)))))))
(DTypeSig false "assertMarkdownTakesNoFilter" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertMarkdownTakesNoFilter" ((PVar "a")) (EBlock (DoLet false false (PVar "scopes") (EIf (EBinOp "==" (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a")) (EApp (EVar "Some") (ELit (LString "universal")))) (EListLit) (EListLit (ELit (LString "--scope"))))) (DoLet false false (PVar "bad") (EApp (EApp (EVar "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EBinOp "++" (EListLit (ELit (LString "--json")) (ELit (LString "--names")) (ELit (LString "--ratchet")) (ELit (LString "--tier"))) (EVar "scopes")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "bad"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " cannot be combined with --markdown")))) (ELit LUnit)))))
(DTypeSig false "assertNoListOnlyFlags" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertNoListOnlyFlags" ((PVar "a")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--names"))) (EVar "a"))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a")))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--ratchet"))) (EVar "a")))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--tier"))) (EVar "a")))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --markdown/--names/--scope/--ratchet/--tier require --list-rules"))) (ELit LUnit)))
(DTypeSig false "runLintListRules" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintListRules" ((PVar "a")) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a")) (EApp (EVar "putStr") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a"))) (EVar "rulesReferenceMarkdown") (EVar "rulesPageMarkdown"))) (EBlock (DoLet false false (PVar "picked") (EApp (EApp (EApp (EVar "selectRuleRows") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--ratchet"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--tier"))) (EVar "a")))) (DoExpr (EMatch (EVar "picked") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "rows")) () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a")) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsJson") (EVar "rows"))) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--names"))) (EVar "a")) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsNames") (EVar "rows"))) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsText") (EVar "rows")))))))))))
(DTypeSig false "runLintExplain" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintExplain" ((PVar "a")) (EMatch (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "flagValue") (ELit (LString "--explain"))) (EVar "a"))) (arm (PLit (LString "")) () (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --explain needs a rule name")))) (arm (PVar "name") () (EMatch (EApp (EVar "explainRule") (EVar "name")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStrLn") (EVar "text")))))))
(DTypeSig false "runLintTargets" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintTargets" ((PVar "a")) (EBlock (DoLet false false (PVar "disableNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--disable"))) (EVar "a"))) (DoLet false false (PVar "onlyNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--only"))) (EVar "a"))) (DoLet false false (PVar "denyNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--deny"))) (EVar "a"))) (DoExpr (EApp (EVar "assertLintRuleNames") (EBinOp "++" (EBinOp "++" (EVar "disableNames") (EVar "onlyNames")) (EVar "denyNames")))) (DoLet false false (PVar "fixMode") (EApp (EApp (EVar "flag") (ELit (LString "--fix"))) (EVar "a"))) (DoExpr (EApp (EVar "assertUnsafeFixesNeedFix") (EVar "a"))) (DoExpr (EApp (EVar "assertChangedFlagsCoherent") (EVar "a"))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoLet false false (PVar "baselineArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--baseline"))) (EVar "a"))) (DoLet false false (PVar "writeBaselineArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--write-baseline"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "assertBaselineFlagsCoherent") (EVar "baselineArg")) (EVar "writeBaselineArg")) (EVar "fixMode"))) (DoLet false false (PVar "exemptArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--exempt"))) (EVar "a"))) (DoLet false false (PVar "fileArgs") (EFieldAccess (EVar "a") "positionals")) (DoExpr (EApp (EVar "assertLintTargetsExist") (EVar "fileArgs"))) (DoLet false false (PVar "asked") (EApp (EVar "lintChangedTargets") (EVar "a"))) (DoLet false false (PVar "named") (EMatch (EVar "asked") (arm (PCon "Some" (PVar "targets")) () (EFieldAccess (EVar "targets") "ctLinted")) (arm (PCon "None") () (EApp (EVar "resolveLintTargets") (EVar "fileArgs"))))) (DoExpr (EIf (EApp (EVar "isNone") (EVar "asked")) (EApp (EVar "assertLintTargetsNonEmpty") (EVar "named")) (ELit LUnit))) (DoLet false false (PRec "PackageSplit" ((rf "lintable" (PVar "files")) (rf "refused" None)) false) (EIf (EApp (EVar "isSome") (EVar "writeBaselineArg")) (ERecordCreate "PackageSplit" ((fa "lintable" (EVar "named")) (fa "refused" (EListLit)))) (EApp (EVar "splitByPackages") (EVar "named")))) (DoLet false false (PVar "changed") (EApp (EApp (EVar "map") (ELam ((PVar "targets")) (ERecordUpdate (EVar "targets") ((fa "ctLinted" (EVar "files")))))) (EVar "asked"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "reportRefused") (EVar "jsonMode"))) (EVar "refused"))) (DoLet false false (PVar "faulty") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "faultEntry") (EVar "fst"))) (EVar "refused"))) (DoExpr (EApp (EVar "assertSettingsRead") (EVar "named"))) (DoExpr (EApp (EApp (EApp (EVar "assertInternalRulesReachable") (EApp (EApp (EVar "flag") (ELit (LString "--internal"))) (EVar "a"))) (EBinOp "++" (EVar "onlyNames") (EVar "denyNames"))) (EVar "named"))) (DoLet false false (PVar "indexResult") (EApp (EApp (EApp (EApp (EVar "indexForRun") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "onlyNames")) (EVar "disableNames")) (EVar "files"))) (DoExpr (EMatch (EVar "indexResult") (arm (PCon "Err" (PVar "faults")) () (EBlock (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "putStr") (EApp (EVar "cjAllToJson") (EBinOp "++" (EVar "faulty") (EApp (EApp (EVar "map") (EVar "faultEntry")) (EVar "faults"))))) (EApp (EApp (EVar "each") (EBinOp "<<" (EVar "ePutStrLn") (EVar "lintIndexErrorText"))) (EVar "faults")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "stdlibIdx")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLintWithIndex") (EVar "stdlibIdx")) (EVar "a")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "fixMode")) (EIf (EVar "jsonMode") (EApp (EVar "JsonReport") (EVar "faulty")) (EVar "TextReport"))) (EVar "baselineArg")) (EVar "writeBaselineArg")) (EVar "exemptArg")) (EVar "changed")) (EVar "files"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "refused"))) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))
(DTypeSig false "lintIndexErrorText" (TyFun (TyCon "StdlibIndexError") (TyCon "String")))
(DFunDef false "lintIndexErrorText" ((PVar "fault")) (EApp (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliSrc") (EFieldAccess (EVar "fault") "source")) (EFieldAccess (EVar "fault") "path"))) (EFieldAccess (EVar "fault") "diagnostic")))
(DTypeSig false "reportRefused" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "StdlibIndexError") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "reportRefused" ((PVar "jsonMode") (PTuple (PVar "fault") (PVar "paths"))) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "jsonMode")) (EApp (EVar "ePutStrLn") (EApp (EVar "lintIndexErrorText") (EVar "fault"))) (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: not linted, since the packages of the project are not valid (")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "path"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EApp (EVar "namedPaths") (EVar "paths")))) (ELit (LString "")))))))
(DData Private "ReportFormat" () ((variant "TextReport" (ConPos)) (variant "JsonReport" (ConPos (TyApp (TyCon "List") (TyCon "FileDiags"))))) ())
(DTypeSig false "runLintWithIndex" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "ReportFormat") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "ChangedTargets")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))))))))))))
(DFunDef false "runLintWithIndex" ((PVar "stdlibIdx") (PVar "a") (PVar "disableNames") (PVar "onlyNames") (PVar "denyNames") (PVar "fixMode") (PVar "format") (PVar "baselineArg") (PVar "writeBaselineArg") (PVar "exemptArg") (PVar "changed") (PVar "files")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "baseline") (EApp (EApp (EVar "loadLintBaselineCtx") (EVar "cwd")) (EVar "baselineArg"))) (DoLet false false (PVar "exempt") (EApp (EApp (EVar "loadLintExempt") (EVar "cwd")) (EVar "exemptArg"))) (DoLet false false (PVar "multiFile") (EMatch (EVar "files") (arm (PCons PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (DoLet false false (PVar "run") (ERecordUpdate (EApp (EApp (EApp (EApp (EVar "lintRunOf") (EVar "stdlibIdx")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) ((fa "lrInternal" (EApp (EApp (EVar "flag") (ELit (LString "--internal"))) (EVar "a"))) (fa "lrExempt" (EVar "exempt")) (fa "lrBaseline" (EVar "baseline")) (fa "lrFix" (EVar "fixMode")) (fa "lrUnsafe" (EApp (EApp (EVar "flag") (ELit (LString "--unsafe-fixes"))) (EVar "a"))) (fa "lrMulti" (EVar "multiFile"))))) (DoExpr (EIf (EApp (EVar "isSome") (EVar "writeBaselineArg")) (EApp (EApp (EApp (EApp (EVar "runLintWriteBaselineCmd") (ERecordUpdate (EVar "run") ((fa "lrBaseline" (EVar "NoBaseline"))))) (EVar "cwd")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "writeBaselineArg"))) (EVar "files")) (EMatch (ETuple (EVar "format") (EVar "changed")) (arm (PTuple (PCon "JsonReport" (PVar "faulty")) PWild) () (EApp (EApp (EApp (EVar "runLintJsonCmd") (EVar "run")) (EVar "faulty")) (EVar "files"))) (arm (PTuple (PCon "TextReport") (PCon "Some" (PVar "targets"))) () (EBlock (DoLet false false (PVar "cacheCtx") (EApp (EApp (EVar "lintCacheCtx") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "False"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "lintChanged") (EVar "run")) (EVar "cacheCtx")) (EVar "targets")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit))))) (arm (PTuple (PCon "TextReport") (PCon "None")) () (EApp (EApp (EApp (EVar "reportTargets") (EVar "run")) (EVar "a")) (EVar "files"))))))))
(DTypeSig false "reportTargets" (TyFun (TyCon "LintRun") (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportTargets" ((PVar "run") (PVar "a") (PVar "files")) (EBlock (DoLet false false (PVar "fixMode") (EFieldAccess (EVar "run") "lrFix")) (DoLet false false (PVar "multiFile") (EFieldAccess (EVar "run") "lrMulti")) (DoLet false false (PVar "cacheCtx") (EApp (EApp (EVar "lintCacheCtx") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "fixMode"))) (DoLet false false (PTuple (PVar "perFileErr") (PVar "entries")) (EApp (EApp (EApp (EVar "lintFilesGo") (EVar "run")) (EVar "cacheCtx")) (EVar "files"))) (DoLet false false (PVar "crossErr") (EIf (EBinOp "&&" (EVar "multiFile") (EApp (EVar "not") (EVar "fixMode"))) (EApp (EApp (EVar "runProjectReport") (EVar "run")) (EVar "entries")) (EVar "False"))) (DoLet false false PWild (EMatch (EVar "cacheCtx") (arm (PCon "Some" (PTuple (PVar "cacheDir") (PVar "stamp"))) () (EApp (EApp (EApp (EVar "storeEntries") (EVar "cacheDir")) (EVar "stamp")) (EVar "entries"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EVar "perFileErr") (EVar "crossErr")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))
(DTypeSig false "assertBaselineFlagsCoherent" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertBaselineFlagsCoherent" ((PVar "baselineArg") (PVar "writeArg") (PVar "fixMode")) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "baselineArg")) (EApp (EVar "isSome") (EVar "writeArg"))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --baseline and --write-baseline are mutually exclusive"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "writeArg")) (EVar "fixMode")) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --write-baseline cannot be combined with --fix"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "baselineArg")) (EVar "fixMode")) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --baseline cannot be combined with --fix"))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "assertChangedFlagsCoherent" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertChangedFlagsCoherent" ((PVar "a")) (EBlock (DoLet false false (PVar "other") (EApp (EApp (EVar "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EListLit (ELit (LString "--fix")) (ELit (LString "--json")) (ELit (LString "--write-baseline"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--changed"))) (EVar "a"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--since"))) (EVar "a"))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --since goes with --changed"))) (ELit LUnit)) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "a") "positionals"))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --changed takes no file"))) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "other"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "other")))) (ELit (LString " cannot be combined with --changed")))) (ELit LUnit)))))))
(DTypeSig false "lintChangedTargets" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ChangedTargets")))))
(DFunDef false "lintChangedTargets" ((PVar "a")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--changed"))) (EVar "a"))) (EVar "None") (EMatch (EApp (EVar "changedTargets") (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--since"))) (EVar "a")))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint --changed: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "None")))) (arm (PCon "Ok" (PVar "targets")) () (EApp (EVar "Some") (EVar "targets"))))))
(DTypeSig false "assertUnsafeFixesNeedFix" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertUnsafeFixesNeedFix" ((PVar "a")) (EIf (EBinOp "&&" (EApp (EApp (EVar "flag") (ELit (LString "--unsafe-fixes"))) (EVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--fix"))) (EVar "a")))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --unsafe-fixes requires --fix"))) (ELit LUnit)))
(DTypeSig false "loadLintBaselineCtx" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "BaselineSource")))))
(DFunDef false "loadLintBaselineCtx" (PWild (PCon "None")) (EVar "SettingsBaseline"))
(DFunDef false "loadLintBaselineCtx" ((PVar "cwd") (PCon "Some" (PVar "path"))) (EMatch (EApp (EVar "readLintBaseline") (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EVar "NoBaseline")))) (arm (PCon "Ok" (PVar "base")) () (EApp (EApp (EVar "GivenBaseline") (EVar "cwd")) (EVar "base")))))
(DTypeSig false "loadLintExempt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LintExempt"))))))
(DFunDef false "loadLintExempt" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "loadLintExempt" ((PVar "cwd") (PCon "Some" (PVar "path"))) (EMatch (EApp (EApp (EApp (EVar "readLintExempt") (EVar "allRuleNames")) (EVar "cwd")) (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EVar "None")))) (arm (PCon "Ok" (PVar "table")) () (EApp (EVar "Some") (EVar "table")))))
(DTypeSig false "runLintWriteBaselineCmd" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runLintWriteBaselineCmd" ((PVar "run") (PVar "cwd") (PVar "out") (PVar "files")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EVar "lintFilesToDiagTriples") (EVar "run")) (EVar "files"))) (DoLet false false (PVar "parseFailures") (EApp (EApp (EVar "flatMap") (EVar "lintBaselineParseFailures")) (EVar "triples"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "parseFailures")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EVar "emitWarningLines") (EVar "parseFailures"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EBlock (DoLet false false (PVar "perFile") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "baselineFileCodes") (EVar "cwd")) (EVar "t")))) (EVar "triples"))) (DoExpr (EMatch (EApp (EApp (EVar "writeBaseline") (EVar "out")) (EApp (EVar "renderLintBaseline") (EVar "perFile"))) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "out")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: wrote ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "files"))))) (ELit (LString " file(s)"))))))))))))
(DTypeSig false "lintBaselineParseFailures" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lintBaselineParseFailures" ((PVar "file")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliSrc") (EFieldAccess (EVar "file") "source")) (EFieldAccess (EVar "file") "path"))) (EApp (EApp (EVar "filter") (EVar "isLintParseDiagnostic")) (EFieldAccess (EVar "file") "diags"))))
(DTypeSig false "isLintParseDiagnostic" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isLintParseDiagnostic" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild)) (EApp (EVar "diagIdIsSyntax") (EVar "code")))
(DTypeSig false "lintNamesOf" (TyFun (TyCon "String") (TyFun (TyCon "Args") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lintNamesOf" ((PVar "nm") (PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (EVar "nm")) (EVar "a")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "splitLintNames") (EVar "v")))))
(DTypeSig false "assertLintRuleNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintRuleNames" ((PVar "names")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "allRuleNames"))))) (EVar "names"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "bad")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: unknown rule ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " (known: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "allRuleNames")))) (ELit (LString ")"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))
(DTypeSig false "assertSettingsRead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertSettingsRead" ((PVar "files")) (EMatch (EApp (EVar "settingsFault") (EVar "files")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "assertInternalRulesReachable" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertInternalRulesReachable" ((PVar "internalFlag") (PVar "names") (PVar "files")) (EMatch (EApp (EApp (EApp (EVar "inactiveInternalRuleUse") (EVar "internalFlag")) (EVar "names")) (EVar "files")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "assertLintTargetsNonEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintTargetsNonEmpty" ((PCons PWild PWild)) (ELit LUnit))
(DFunDef false "assertLintTargetsNonEmpty" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: no .mdk files found"))))
(DTypeSig false "assertLintTargetsExist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintTargetsExist" ((PList)) (ELit LUnit))
(DFunDef false "assertLintTargetsExist" ((PVar "targets")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EVar "lintTargetExists") (EVar "t"))))) (EVar "targets"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "missing")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka lint: these targets do not exist:")))) (DoExpr (EApp (EVar "dieMsg") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "missing"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "emitWarningLines" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinWith" false) (mem "filterList" false) (mem "contains" false) (mem "listLen" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "flag" false) (mem "flagValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "FileDiags" true) (mem "Diag" true) (mem "diagIdIsSyntax" false) (mem "Severity" true))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagOrBare" false) (mem "ppDiagCliSrc" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "StdlibIndex" false) (mem "StdlibIndexError" false) (mem "indexForRun" false) (mem "allRuleNames" false) (mem "splitLintNames" false) (mem "PackageSplit" true) (mem "splitByPackages" false))))
(DUse false (UseGroup ("tools" "lint_cache") ((mem "storeEntries" false))))
(DUse false (UseGroup ("tools" "lint_changed") ((mem "ChangedTargets" true) (mem "changedTargets" false) (mem "lintChanged" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "LintExempt" false) (mem "writeBaseline" false) (mem "readLintBaseline" false) (mem "readLintExempt" false) (mem "renderLintBaseline" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "explainRule" false) (mem "lintCacheCtx" false) (mem "renderRuleRowsJson" false) (mem "renderRuleRowsNames" false) (mem "renderRuleRowsText" false) (mem "rulesPageMarkdown" false) (mem "rulesReferenceMarkdown" false) (mem "selectRuleRows" false) (mem "runLintJsonCmd" false) (mem "lintFilesToDiagTriples" false) (mem "baselineFileCodes" false) (mem "runProjectReport" false) (mem "resolveLintTargets" false) (mem "lintFilesGo" false) (mem "LintRun" true) (mem "BaselineSource" true) (mem "lintRunOf" false) (mem "inactiveInternalRuleUse" false) (mem "settingsFault" false) (mem "faultEntry" false) (mem "namedPaths" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "lintTargetExists" false))))
(DTypeSig false "lintArgSpec" (TyCon "ArgSpec"))
(DFunDef false "lintArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "lint"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--fix")))) (ELit (LString "rewrite fixable findings in place"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--unsafe-fixes")))) (ELit (LString "with --fix: also apply fixes that may change behaviour"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit the structured-diagnostics envelope"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--cache")))) (ELit (LString "reuse per-file results for unchanged files"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--disable")))) (ELit (LString "r1,r2,..."))) (ELit (LString "suppress findings from the named rules"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--only")))) (ELit (LString "r1,..."))) (ELit (LString "keep only findings from the named rules"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--deny")))) (ELit (LString "r1,..."))) (ELit (LString "promote findings from the named rules to error"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--baseline")))) (ELit (LString "<file>"))) (ELit (LString "error only where a file's per-rule count exceeds its row in <file>"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--write-baseline")))) (ELit (LString "<file>"))) (ELit (LString "regenerate <file> from this run instead of reporting"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--exempt")))) (ELit (LString "<file>"))) (ELit (LString "drop each listed file's findings of its listed rules"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--changed")))) (ELit (LString "report only the findings that the files changed since a commit added"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--since")))) (ELit (LString "REV"))) (ELit (LString "with --changed: the commit to compare with"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--list-rules")))) (ELit (LString "list every rule with its metadata"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--markdown")))) (ELit (LString "with --list-rules: render docs/ops/LINT-RULES.md, or docs/reference/lint-rules.md with --scope=universal"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--scope")))) (ELit (LString "universal|internal"))) (ELit (LString "with --list-rules: keep one scope"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--ratchet")))) (ELit (LString "gated|baselined"))) (ELit (LString "with --list-rules: keep one ratchet"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--tier")))) (ELit (LString "file|cross"))) (ELit (LString "with --list-rules: keep one rule tier"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--names")))) (ELit (LString "with --list-rules: print only the rule names"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--explain")))) (ELit (LString "<rule>"))) (ELit (LString "print a rule's summary and documentation"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--internal")))) (ELit (LString "run the internal-scope rules on every target, manifest or not")))))))
(DTypeSig true "runLintCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "lintArgSpec")) (EVar "argv0"))) (DoExpr (EIf (EApp (EApp (EVar "flag") (ELit (LString "--list-rules"))) (EVar "a")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "assertRegistryViewFlags") (ELit (LString "--list-rules"))) (EVar "listRulesBannedFlags")) (EVar "a"))) (DoExpr (EApp (EVar "runLintListRules") (EVar "a")))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--explain"))) (EVar "a"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "assertRegistryViewFlags") (ELit (LString "--explain"))) (EVar "explainBannedFlags")) (EVar "a"))) (DoExpr (EApp (EVar "runLintExplain") (EVar "a")))) (EBlock (DoExpr (EApp (EVar "assertNoListOnlyFlags") (EVar "a"))) (DoExpr (EApp (EVar "runLintTargets") (EVar "a")))))))))
(DTypeSig false "lintRunFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lintRunFlags" () (EListLit (ELit (LString "--fix")) (ELit (LString "--unsafe-fixes")) (ELit (LString "--cache")) (ELit (LString "--internal")) (ELit (LString "--disable")) (ELit (LString "--only")) (ELit (LString "--deny")) (ELit (LString "--baseline")) (ELit (LString "--write-baseline")) (ELit (LString "--exempt")) (ELit (LString "--changed")) (ELit (LString "--since"))))
(DTypeSig false "listRulesBannedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "listRulesBannedFlags" () (EBinOp "++" (EListLit (ELit (LString "--explain"))) (EVar "lintRunFlags")))
(DTypeSig false "explainBannedFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "explainBannedFlags" () (EBinOp "++" (EListLit (ELit (LString "--json")) (ELit (LString "--markdown")) (ELit (LString "--names")) (ELit (LString "--scope")) (ELit (LString "--ratchet")) (ELit (LString "--tier"))) (EVar "lintRunFlags")))
(DTypeSig false "flagGiven" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "flagGiven" ((PVar "a") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "flag") (EVar "n")) (EVar "a")) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (EVar "n")) (EVar "a")))))
(DTypeSig false "assertRegistryViewFlags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertRegistryViewFlags" ((PVar "mode") (PVar "banned") (PVar "a")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EMethodRef "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EVar "banned"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "a") "positionals"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " takes no target paths")))) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "bad"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " cannot be combined with "))) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString "")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mode") (ELit (LString "--list-rules"))) (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a"))) (EApp (EVar "assertMarkdownTakesNoFilter") (EVar "a")) (ELit LUnit)))))))
(DTypeSig false "assertMarkdownTakesNoFilter" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertMarkdownTakesNoFilter" ((PVar "a")) (EBlock (DoLet false false (PVar "scopes") (EIf (EBinOp "==" (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a")) (EApp (EVar "Some") (ELit (LString "universal")))) (EListLit) (EListLit (ELit (LString "--scope"))))) (DoLet false false (PVar "bad") (EApp (EApp (EMethodRef "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EBinOp "++" (EListLit (ELit (LString "--json")) (ELit (LString "--names")) (ELit (LString "--ratchet")) (ELit (LString "--tier"))) (EVar "scopes")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "bad"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " cannot be combined with --markdown")))) (ELit LUnit)))))
(DTypeSig false "assertNoListOnlyFlags" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertNoListOnlyFlags" ((PVar "a")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--names"))) (EVar "a"))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a")))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--ratchet"))) (EVar "a")))) (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--tier"))) (EVar "a")))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --markdown/--names/--scope/--ratchet/--tier require --list-rules"))) (ELit LUnit)))
(DTypeSig false "runLintListRules" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintListRules" ((PVar "a")) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--markdown"))) (EVar "a")) (EApp (EVar "putStr") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a"))) (EVar "rulesReferenceMarkdown") (EVar "rulesPageMarkdown"))) (EBlock (DoLet false false (PVar "picked") (EApp (EApp (EApp (EVar "selectRuleRows") (EApp (EApp (EVar "flagValue") (ELit (LString "--scope"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--ratchet"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--tier"))) (EVar "a")))) (DoExpr (EMatch (EVar "picked") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "rows")) () (EIf (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a")) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsJson") (EVar "rows"))) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--names"))) (EVar "a")) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsNames") (EVar "rows"))) (EApp (EVar "putStr") (EApp (EVar "renderRuleRowsText") (EVar "rows")))))))))))
(DTypeSig false "runLintExplain" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintExplain" ((PVar "a")) (EMatch (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "flagValue") (ELit (LString "--explain"))) (EVar "a"))) (arm (PLit (LString "")) () (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --explain needs a rule name")))) (arm (PVar "name") () (EMatch (EApp (EVar "explainRule") (EVar "name")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStrLn") (EVar "text")))))))
(DTypeSig false "runLintTargets" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runLintTargets" ((PVar "a")) (EBlock (DoLet false false (PVar "disableNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--disable"))) (EVar "a"))) (DoLet false false (PVar "onlyNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--only"))) (EVar "a"))) (DoLet false false (PVar "denyNames") (EApp (EApp (EVar "lintNamesOf") (ELit (LString "--deny"))) (EVar "a"))) (DoExpr (EApp (EVar "assertLintRuleNames") (EBinOp "++" (EBinOp "++" (EVar "disableNames") (EVar "onlyNames")) (EVar "denyNames")))) (DoLet false false (PVar "fixMode") (EApp (EApp (EVar "flag") (ELit (LString "--fix"))) (EVar "a"))) (DoExpr (EApp (EVar "assertUnsafeFixesNeedFix") (EVar "a"))) (DoExpr (EApp (EVar "assertChangedFlagsCoherent") (EVar "a"))) (DoLet false false (PVar "jsonMode") (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (DoLet false false (PVar "baselineArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--baseline"))) (EVar "a"))) (DoLet false false (PVar "writeBaselineArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--write-baseline"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "assertBaselineFlagsCoherent") (EVar "baselineArg")) (EVar "writeBaselineArg")) (EVar "fixMode"))) (DoLet false false (PVar "exemptArg") (EApp (EApp (EVar "flagValue") (ELit (LString "--exempt"))) (EVar "a"))) (DoLet false false (PVar "fileArgs") (EFieldAccess (EVar "a") "positionals")) (DoExpr (EApp (EVar "assertLintTargetsExist") (EVar "fileArgs"))) (DoLet false false (PVar "asked") (EApp (EVar "lintChangedTargets") (EVar "a"))) (DoLet false false (PVar "named") (EMatch (EVar "asked") (arm (PCon "Some" (PVar "targets")) () (EFieldAccess (EVar "targets") "ctLinted")) (arm (PCon "None") () (EApp (EVar "resolveLintTargets") (EVar "fileArgs"))))) (DoExpr (EIf (EApp (EVar "isNone") (EVar "asked")) (EApp (EVar "assertLintTargetsNonEmpty") (EVar "named")) (ELit LUnit))) (DoLet false false (PRec "PackageSplit" ((rf "lintable" (PVar "files")) (rf "refused" None)) false) (EIf (EApp (EVar "isSome") (EVar "writeBaselineArg")) (ERecordCreate "PackageSplit" ((fa "lintable" (EVar "named")) (fa "refused" (EListLit)))) (EApp (EVar "splitByPackages") (EVar "named")))) (DoLet false false (PVar "changed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "targets")) (ERecordUpdate (EVar "targets") ((fa "ctLinted" (EVar "files")))))) (EVar "asked"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "reportRefused") (EVar "jsonMode"))) (EVar "refused"))) (DoLet false false (PVar "faulty") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "faultEntry") (EVar "fst"))) (EVar "refused"))) (DoExpr (EApp (EVar "assertSettingsRead") (EVar "named"))) (DoExpr (EApp (EApp (EApp (EVar "assertInternalRulesReachable") (EApp (EApp (EVar "flag") (ELit (LString "--internal"))) (EVar "a"))) (EBinOp "++" (EVar "onlyNames") (EVar "denyNames"))) (EVar "named"))) (DoLet false false (PVar "indexResult") (EApp (EApp (EApp (EApp (EVar "indexForRun") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "onlyNames")) (EVar "disableNames")) (EVar "files"))) (DoExpr (EMatch (EVar "indexResult") (arm (PCon "Err" (PVar "faults")) () (EBlock (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "putStr") (EApp (EVar "cjAllToJson") (EBinOp "++" (EVar "faulty") (EApp (EApp (EMethodRef "map") (EVar "faultEntry")) (EVar "faults"))))) (EApp (EApp (EDictApp "each") (EBinOp "<<" (EVar "ePutStrLn") (EVar "lintIndexErrorText"))) (EVar "faults")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Ok" (PVar "stdlibIdx")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runLintWithIndex") (EVar "stdlibIdx")) (EVar "a")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) (EVar "fixMode")) (EIf (EVar "jsonMode") (EApp (EVar "JsonReport") (EVar "faulty")) (EVar "TextReport"))) (EVar "baselineArg")) (EVar "writeBaselineArg")) (EVar "exemptArg")) (EVar "changed")) (EVar "files"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "refused"))) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))
(DTypeSig false "lintIndexErrorText" (TyFun (TyCon "StdlibIndexError") (TyCon "String")))
(DFunDef false "lintIndexErrorText" ((PVar "fault")) (EApp (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliSrc") (EFieldAccess (EVar "fault") "source")) (EFieldAccess (EVar "fault") "path"))) (EFieldAccess (EVar "fault") "diagnostic")))
(DTypeSig false "reportRefused" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "StdlibIndexError") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "reportRefused" ((PVar "jsonMode") (PTuple (PVar "fault") (PVar "paths"))) (EBlock (DoExpr (EIf (EApp (EVar "not") (EVar "jsonMode")) (EApp (EVar "ePutStrLn") (EApp (EVar "lintIndexErrorText") (EVar "fault"))) (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: not linted, since the packages of the project are not valid (")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "path"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EApp (EVar "namedPaths") (EVar "paths")))) (ELit (LString "")))))))
(DData Private "ReportFormat" () ((variant "TextReport" (ConPos)) (variant "JsonReport" (ConPos (TyApp (TyCon "List") (TyCon "FileDiags"))))) ())
(DTypeSig false "runLintWithIndex" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "ReportFormat") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "ChangedTargets")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))))))))))))
(DFunDef false "runLintWithIndex" ((PVar "stdlibIdx") (PVar "a") (PVar "disableNames") (PVar "onlyNames") (PVar "denyNames") (PVar "fixMode") (PVar "format") (PVar "baselineArg") (PVar "writeBaselineArg") (PVar "exemptArg") (PVar "changed") (PVar "files")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "baseline") (EApp (EApp (EVar "loadLintBaselineCtx") (EVar "cwd")) (EVar "baselineArg"))) (DoLet false false (PVar "exempt") (EApp (EApp (EVar "loadLintExempt") (EVar "cwd")) (EVar "exemptArg"))) (DoLet false false (PVar "multiFile") (EMatch (EVar "files") (arm (PCons PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (DoLet false false (PVar "run") (ERecordUpdate (EApp (EApp (EApp (EApp (EVar "lintRunOf") (EVar "stdlibIdx")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "denyNames")) ((fa "lrInternal" (EApp (EApp (EVar "flag") (ELit (LString "--internal"))) (EVar "a"))) (fa "lrExempt" (EVar "exempt")) (fa "lrBaseline" (EVar "baseline")) (fa "lrFix" (EVar "fixMode")) (fa "lrUnsafe" (EApp (EApp (EVar "flag") (ELit (LString "--unsafe-fixes"))) (EVar "a"))) (fa "lrMulti" (EVar "multiFile"))))) (DoExpr (EIf (EApp (EVar "isSome") (EVar "writeBaselineArg")) (EApp (EApp (EApp (EApp (EVar "runLintWriteBaselineCmd") (ERecordUpdate (EVar "run") ((fa "lrBaseline" (EVar "NoBaseline"))))) (EVar "cwd")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "writeBaselineArg"))) (EVar "files")) (EMatch (ETuple (EVar "format") (EVar "changed")) (arm (PTuple (PCon "JsonReport" (PVar "faulty")) PWild) () (EApp (EApp (EApp (EVar "runLintJsonCmd") (EVar "run")) (EVar "faulty")) (EVar "files"))) (arm (PTuple (PCon "TextReport") (PCon "Some" (PVar "targets"))) () (EBlock (DoLet false false (PVar "cacheCtx") (EApp (EApp (EVar "lintCacheCtx") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "False"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "lintChanged") (EVar "run")) (EVar "cacheCtx")) (EVar "targets")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit))))) (arm (PTuple (PCon "TextReport") (PCon "None")) () (EApp (EApp (EApp (EVar "reportTargets") (EVar "run")) (EVar "a")) (EVar "files"))))))))
(DTypeSig false "reportTargets" (TyFun (TyCon "LintRun") (TyFun (TyCon "Args") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportTargets" ((PVar "run") (PVar "a") (PVar "files")) (EBlock (DoLet false false (PVar "fixMode") (EFieldAccess (EVar "run") "lrFix")) (DoLet false false (PVar "multiFile") (EFieldAccess (EVar "run") "lrMulti")) (DoLet false false (PVar "cacheCtx") (EApp (EApp (EVar "lintCacheCtx") (EApp (EApp (EVar "flag") (ELit (LString "--cache"))) (EVar "a"))) (EVar "fixMode"))) (DoLet false false (PTuple (PVar "perFileErr") (PVar "entries")) (EApp (EApp (EApp (EVar "lintFilesGo") (EVar "run")) (EVar "cacheCtx")) (EVar "files"))) (DoLet false false (PVar "crossErr") (EIf (EBinOp "&&" (EVar "multiFile") (EApp (EVar "not") (EVar "fixMode"))) (EApp (EApp (EVar "runProjectReport") (EVar "run")) (EVar "entries")) (EVar "False"))) (DoLet false false PWild (EMatch (EVar "cacheCtx") (arm (PCon "Some" (PTuple (PVar "cacheDir") (PVar "stamp"))) () (EApp (EApp (EApp (EVar "storeEntries") (EVar "cacheDir")) (EVar "stamp")) (EVar "entries"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EVar "perFileErr") (EVar "crossErr")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))
(DTypeSig false "assertBaselineFlagsCoherent" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertBaselineFlagsCoherent" ((PVar "baselineArg") (PVar "writeArg") (PVar "fixMode")) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "baselineArg")) (EApp (EVar "isSome") (EVar "writeArg"))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --baseline and --write-baseline are mutually exclusive"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "writeArg")) (EVar "fixMode")) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --write-baseline cannot be combined with --fix"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "baselineArg")) (EVar "fixMode")) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --baseline cannot be combined with --fix"))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "assertChangedFlagsCoherent" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertChangedFlagsCoherent" ((PVar "a")) (EBlock (DoLet false false (PVar "other") (EApp (EApp (EMethodRef "filter") (EApp (EVar "flagGiven") (EVar "a"))) (EListLit (ELit (LString "--fix")) (ELit (LString "--json")) (ELit (LString "--write-baseline"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--changed"))) (EVar "a"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "flagValue") (ELit (LString "--since"))) (EVar "a"))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --since goes with --changed"))) (ELit LUnit)) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "a") "positionals"))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --changed takes no file"))) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "other"))) (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "other")))) (ELit (LString " cannot be combined with --changed")))) (ELit LUnit)))))))
(DTypeSig false "lintChangedTargets" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ChangedTargets")))))
(DFunDef false "lintChangedTargets" ((PVar "a")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--changed"))) (EVar "a"))) (EVar "None") (EMatch (EApp (EVar "changedTargets") (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--since"))) (EVar "a")))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint --changed: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "None")))) (arm (PCon "Ok" (PVar "targets")) () (EApp (EVar "Some") (EVar "targets"))))))
(DTypeSig false "assertUnsafeFixesNeedFix" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertUnsafeFixesNeedFix" ((PVar "a")) (EIf (EBinOp "&&" (EApp (EApp (EVar "flag") (ELit (LString "--unsafe-fixes"))) (EVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "flag") (ELit (LString "--fix"))) (EVar "a")))) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: --unsafe-fixes requires --fix"))) (ELit LUnit)))
(DTypeSig false "loadLintBaselineCtx" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "BaselineSource")))))
(DFunDef false "loadLintBaselineCtx" (PWild (PCon "None")) (EVar "SettingsBaseline"))
(DFunDef false "loadLintBaselineCtx" ((PVar "cwd") (PCon "Some" (PVar "path"))) (EMatch (EApp (EVar "readLintBaseline") (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EVar "NoBaseline")))) (arm (PCon "Ok" (PVar "base")) () (EApp (EApp (EVar "GivenBaseline") (EVar "cwd")) (EVar "base")))))
(DTypeSig false "loadLintExempt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LintExempt"))))))
(DFunDef false "loadLintExempt" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "loadLintExempt" ((PVar "cwd") (PCon "Some" (PVar "path"))) (EMatch (EApp (EApp (EApp (EVar "readLintExempt") (EVar "allRuleNames")) (EVar "cwd")) (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EVar "None")))) (arm (PCon "Ok" (PVar "table")) () (EApp (EVar "Some") (EVar "table")))))
(DTypeSig false "runLintWriteBaselineCmd" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "runLintWriteBaselineCmd" ((PVar "run") (PVar "cwd") (PVar "out") (PVar "files")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EVar "lintFilesToDiagTriples") (EVar "run")) (EVar "files"))) (DoLet false false (PVar "parseFailures") (EApp (EApp (EDictApp "flatMap") (EVar "lintBaselineParseFailures")) (EVar "triples"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "parseFailures")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EVar "emitWarningLines") (EVar "parseFailures"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EBlock (DoLet false false (PVar "perFile") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "baselineFileCodes") (EVar "cwd")) (EVar "t")))) (EVar "triples"))) (DoExpr (EMatch (EApp (EApp (EVar "writeBaseline") (EVar "out")) (EApp (EVar "renderLintBaseline") (EVar "perFile"))) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: cannot write `")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "out")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: wrote ")) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "files"))))) (ELit (LString " file(s)"))))))))))))
(DTypeSig false "lintBaselineParseFailures" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lintBaselineParseFailures" ((PVar "file")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliSrc") (EFieldAccess (EVar "file") "source")) (EFieldAccess (EVar "file") "path"))) (EApp (EApp (EMethodRef "filter") (EVar "isLintParseDiagnostic")) (EFieldAccess (EVar "file") "diags"))))
(DTypeSig false "isLintParseDiagnostic" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isLintParseDiagnostic" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild)) (EApp (EVar "diagIdIsSyntax") (EVar "code")))
(DTypeSig false "lintNamesOf" (TyFun (TyCon "String") (TyFun (TyCon "Args") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lintNamesOf" ((PVar "nm") (PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (EVar "nm")) (EVar "a")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "splitLintNames") (EVar "v")))))
(DTypeSig false "assertLintRuleNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintRuleNames" ((PVar "names")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "allRuleNames"))))) (EVar "names"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "bad")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: unknown rule ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString " (known: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "allRuleNames")))) (ELit (LString ")"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))))
(DTypeSig false "assertSettingsRead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertSettingsRead" ((PVar "files")) (EMatch (EApp (EVar "settingsFault") (EVar "files")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "assertInternalRulesReachable" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "assertInternalRulesReachable" ((PVar "internalFlag") (PVar "names") (PVar "files")) (EMatch (EApp (EApp (EApp (EVar "inactiveInternalRuleUse") (EVar "internalFlag")) (EVar "names")) (EVar "files")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "assertLintTargetsNonEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintTargetsNonEmpty" ((PCons PWild PWild)) (ELit LUnit))
(DFunDef false "assertLintTargetsNonEmpty" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "medaka lint: no .mdk files found"))))
(DTypeSig false "assertLintTargetsExist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertLintTargetsExist" ((PList)) (ELit LUnit))
(DFunDef false "assertLintTargetsExist" ((PVar "targets")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EVar "lintTargetExists") (EVar "t"))))) (EVar "targets"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "missing")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka lint: these targets do not exist:")))) (DoExpr (EApp (EVar "dieMsg") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "missing"))))))))))
