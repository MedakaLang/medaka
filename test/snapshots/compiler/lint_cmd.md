# META
source_lines=1393
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_cmd.mdk — the `medaka lint` engine.
--
-- Everything the verb does once its flags are already parsed: resolving the
-- target set, the per-file pass (fresh or from the `--cache` shards), the
-- project-rule tier, baseline promotion at application time, and the `--json`
-- envelope.  The flags, `runLintCmd` and the flag and target
-- assertions are `tools/lint_verb.mdk`.  `lintHelpText` lives here, with the
-- `--list-rules`/`--explain` views of the registry.
--
-- Rule implementations are not here either: the `Rule`/`ProjectRule` types
-- live in `tools/lint_core.mdk`, the rules in the `tools/lint_rule_*` modules
-- listed by `tools/lint_registry.mdk`, the per-file runner in
-- `tools/lint_walk.mdk`, the cache format in `tools/lint_cache.mdk`, and the
-- count baseline in `tools/lint_baseline.mdk`.  This module only sequences them.

import support.util.{
  anyList,
  contains,
  filterList,
  joinNl,
  joinWith,
  listLen,
  lookupAssoc,
}
import support.path.{canonicalOrSelf, hostTextAt}
import support.pinned_paths.{pinnedRefusal}
import support.replace_file.{rewriteSource}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import list.{findMap, indexed, take}
import string as Str
import json.{Json(..), jArray, jObject, render}
import frontend.ast.{Decl, Loc(..)}
import driver.parse_failures.{parseFailureDiags}
import frontend.parser.{ParseError, Positions}
import driver.search_roots.{findProjectRoot, findProjectRootOrSelf}
import driver.project_manifest.{manifestLintInternal}
import driver.source_read.{readKeptTarget, readVerbTarget}
import driver.diagnostics.{FileDiags(..), diagIsError}
import driver.diag_text.{ppSeverity, ppDiagCliLines, ppDiagCliSrc, srcLinesArr}
import driver.diag_json.{cjAllToJson}
import support.cli_targets.{collectMdkFiles, expandLintTarget}
import support.stage_count.{stageExit}
import tools.lint.{
  Applicability(..),
  Category(..),
  ProjectRule(..),
  StdlibIndexError(..),
  Directive,
  Finding,
  Fixability(..),
  Need(..),
  Ratchet(..),
  Rule(..),
  RuleMeta(..),
  Scope(..),
  Summary,
  applicabilityText,
  maxApplicability,
  ruleMetaName,
  allProjectRules,
  StdlibIndex,
  allRules,
  applyFindingDeny,
  applyFindingFilters,
  applySuppressionsDirs,
  applySuppressionsMulti,
  applySuppressionsMultiDirs,
  factDirectives,
  fileSummaries,
  findingToDiag,
  fixLeftovers,
  fixPassLimit,
  fixSource,
  FixRun(..),
  runParts,
  isFindingError,
  LintedSource(..),
  lintFileDiagTripleParsed,
  lintParseSource,
  LintedFile(..),
  lintProgramRanked,
  indexKeyFor,
  rankedIndexRules,
  splitByIndex,
  mkFileFacts,
  mkFileFactsAt,
  withCanonPath,
  mkFileFactsIn,
  fixPlaceOf,
  localModStates,
  testSiblingSource,
  projectRuleSelected,
  selectRules,
  mergeProjectIntoTriples,
  runProjectRules,
}
import tools.lint_walk.{lintStdlibDir, underStdlibDir}
import driver.package_graph.{entryDirOf}
import tools.lint_core.{
  recordingStdlibIndex,
  withStdlibLocalMods,
  localModOfQuestion,
  stdlibRecorded,
  stdlibAnswersHold,
}
import tools.lint_index.{Answer(..), lintCacheOverride}
import tools.lint_cache.{
  LintEntry(..),
  ShardLoad(..),
  cacheDirOf,
  entryFindings,
  loadEntry,
  ruleSetStamp,
  shardKeyOf,
  staleShard,
}
import tools.lint_settings.{
  LintSettings(..), settingsFile, settingsKey, settingsOf
}
import tools.lint_baseline.{
  LintBaseline,
  LintExempt,
  applyBaselineToDiags,
  applyBaselineToFindings,
  baselineDiagViolations,
  baselineKeyOf,
  Overrun(..),
  baselineViolationLine,
  baselineViolations,
  diagCodeOf,
  exemptRulesFor,
  findingRuleOf,
  promoteDiags,
}

-- ── `medaka lint --help`, `--list-rules`, `--explain` ──────────────────────────
-- The flag surface is declared by `lintArgSpec` in `medaka_cli.mdk`; the text
-- and the registry views the flags print live here, next to the verb's engine.

export
lintHelpText : String
lintHelpText = stringConcat [
  "medaka lint — Lint files/dirs against style rules\n", "\n", "Usage:\n",
  "  medaka lint [paths...] [flags]\n",
  "  medaka lint --changed [--since <rev>] [flags]\n",
  "  medaka lint --list-rules [filters] [--json|--markdown]\n",
  "  medaka lint --explain <rule>\n", "\n",
  "Lint reads style, not types: a file with an unknown name or a type error can\n",
  "have no finding. `medaka check` checks it.\n", "\n",
  "  --fix                 rewrite fixable findings in-place\n",
  "  --unsafe-fixes        with --fix: also apply fixes that may change behavior\n",
  "                       or leave a type to be annotated\n",
  "  --json                emit the {\"files\":[...]} structured-diagnostics\n",
  "                       envelope instead of human text (--fix is ignored)\n",
  "  --cache                reuse per-file results for files whose content is\n",
  "                       unchanged (opt-in, like ESLint's --cache)\n",
  "  --disable=r1,r2,...    suppress findings from the named rules\n",
  "  --only=r1,...          keep only findings from the named rules\n",
  "  --deny=r1,...          promote findings from the named rules to error\n",
  "  --baseline=<file>      error only where a file's per-rule finding count\n",
  "                       exceeds its row in <file> (counts may fall freely)\n",
  "  --write-baseline=<f>   regenerate <f> from this run instead of reporting\n",
  "  --exempt=<file>        drop each listed file's findings of its listed rules\n",
  "                       before --deny and --baseline; every row of <file>\n",
  "                       needs a reason (test/lint_path_exempt.toml)\n",
  "  --changed              lint the .mdk files under this directory that differ\n",
  "                       from the last commit or are untracked, and report only\n",
  "                       the findings the change added; takes no file\n",
  "  --since <rev>          with --changed: the commit to compare with (default:\n",
  "                       HEAD, or the empty tree in a repository that has no\n",
  "                       commit yet)\n",
  "  --list-rules           list every rule with its metadata (--json for the\n",
  "                       machine form, --markdown for docs/ops/LINT-RULES.md,\n",
  "                       --markdown --scope=universal for\n",
  "                       docs/reference/lint-rules.md)\n",
  "  --scope=universal|internal     with --list-rules: keep one scope\n",
  "  --ratchet=gated|baselined      with --list-rules: keep one ratchet\n",
  "  --tier=file|cross              with --list-rules: keep one rule tier\n",
  "  --names                with --list-rules: print only the names, one per line\n",
  "  --explain <rule>       print a rule's summary and documentation\n",
  "  --internal             run the internal-scope rules on every target (they are\n",
  "                       otherwise on only under a manifest with [lint] internal = true)\n",
  "\n",
  "Settings: the nearest medaka-lint.toml at or above a file holds it, with the\n",
  "keys internal (true or false), baseline and exempt (the paths of those flags'\n",
  "files) and outside (paths it leaves alone; `dir/*` is dir's directories), all relative to it. With a baseline,\n",
  "a rule of the `gated` ratchet may not fire at all. A flag replaces its key.\n",
  "\n", "Target resolution: explicit file args are linted in order; a single\n",
  "directory arg lints every .mdk under it, recursively (dot-entries skipped);\n",
  "no args finds the medaka.toml project root and lints every .mdk under it.\n",
  "Exit 0 unless a SevError finding exists.\n"
]

-- One distinct rule name with the tiers it is registered in.  `rule-duplicate-body`
-- is registered twice (a same-file `Rule` and the `ProjectRule`) under one name
-- and appears once here, with both tiers; its per-file metadata is the row's.
export data RuleRow = RuleRow { rrMeta : RuleMeta, rrTiers : List Tier }

-- Which registry a rule is registered in: the per-file `allRules`, the
-- project-rule `allProjectRules`, or both.
export data Tier = TierFile | TierCross deriving (Eq)

tierText : Tier -> String
tierText TierFile = "file"
tierText TierCross = "cross"

export
allRuleRows : List RuleRow
allRuleRows =
  let fileMetas = map ruleMetaOf allRules
  let crossMetas = map crossMetaOf allProjectRules
  let fileNames = map ruleMetaName fileMetas
  let crossNames = map ruleMetaName crossMetas
  let crossOnly =
    filter (m => not (contains (ruleMetaName m) fileNames)) crossMetas
  map (m => mkRow m (tiersOf (ruleMetaName m) crossNames)) fileMetas
    ++ map (m => mkRow m [TierCross]) crossOnly

ruleMetaOf : Rule -> RuleMeta
ruleMetaOf r = r.meta

crossMetaOf : ProjectRule -> RuleMeta
crossMetaOf r = r.meta

mkRow : RuleMeta -> List Tier -> RuleRow
mkRow m tiers = RuleRow { rrMeta = m, rrTiers = tiers }

rowName : RuleRow -> String
rowName row = ruleMetaName row.rrMeta

tiersText : List Tier -> String
tiersText tiers = joinWith "," (map tierText tiers)

tiersOf : String -> List String -> List Tier
tiersOf n crossNames
  | contains n crossNames = [TierFile, TierCross]
  | otherwise = [TierFile]

scopeText : Scope -> String
scopeText Universal = "universal"
scopeText Internal = "internal"

ratchetText : Ratchet -> String
ratchetText Gated = "gated"
ratchetText Baselined = "baselined"

categoryText : Category -> String
categoryText Correctness = "correctness"
categoryText Suspicious = "suspicious"
categoryText Perf = "perf"
categoryText Complexity = "complexity"
categoryText Style = "style"

fixabilityText : Fixability -> String
fixabilityText Fixable = "fixable"
fixabilityText FixableSometimesUnsafe = "fixable-sometimes-unsafe"
fixabilityText FixableUnsafe = "fixable-unsafe"
fixabilityText SuggestOnly = "suggest-only"
fixabilityText NotFixable = "not-fixable"

needText : Need -> String
needText NeedsStdlibIndex = "stdlib-index"
needText NeedsProjectIndex = "project-index"
needText NeedsWildIndex = "wildcard-index"
needText NeedsScopes = "scopes"

-- `--scope`/`--ratchet`/`--tier` narrow the listing; an unrecognised value is an
-- error naming the accepted ones, never an empty listing that reads as "none".
export
selectRuleRows : Option String ->
  Option String ->
  Option String ->
  Result String (List RuleRow)
selectRuleRows scope ratchet tier = do
  s <- checkChoice "--scope" (choicesOf scopeText [Universal, Internal]) scope
  r <- checkChoice
    "--ratchet"
    (choicesOf ratchetText [Gated, Baselined])
    ratchet
  t <- checkChoice "--tier" (choicesOf tierText [TierFile, TierCross]) tier
  Ok (filter (rowMatches s r t) allRuleRows)

choicesOf : (a -> String) -> List a -> List (String, a)
choicesOf render values = map (v => (render v, v)) values

checkChoice : String ->
  List (String, a) ->
  Option String ->
  Result String (Option a)
checkChoice _ _ None = Ok None
checkChoice flagName choices (Some v) = match lookupAssoc v choices
  Some value => Ok (Some value)
  None =>
    Err
      "\{flagName} must be one of \{joinWith ", " (map fst choices)}, got `\{v}`"

rowMatches : Option Scope -> Option Ratchet -> Option Tier -> RuleRow -> Bool
rowMatches s r t row =
  optMatches s row.rrMeta.scope
    && optMatches r row.rrMeta.ratchet
    && (match t
      None => True
      Some v => elem v row.rrTiers)

optMatches : Eq a => Option a -> a -> Bool
optMatches None _ = True
optMatches (Some v) actual = v == actual

-- Just the rule names, one per line: the form shell consumers read.
export
renderRuleRowsNames : List RuleRow -> String
renderRuleRowsNames rows = joinNl (map rowName rows) ++ "\n"

-- One tab-separated line per rule: name, scope, category, ratchet, fixability,
-- tiers, summary.
export
renderRuleRowsText : List RuleRow -> String
renderRuleRowsText rows = joinNl (map ruleRowLine rows) ++ "\n"

ruleRowLine : RuleRow -> String
ruleRowLine row =
  let m = row.rrMeta
  joinWith "\t" [
    m.name,
    scopeText m.scope,
    categoryText m.category,
    ratchetText m.ratchet,
    fixabilityText m.fixability,
    tiersText row.rrTiers,
    m.summary,
  ]

export
renderRuleRowsJson : List RuleRow -> String
renderRuleRowsJson rows =
  render (jObject [("rules", jArray (map ruleRowJson rows))]) ++ "\n"

ruleRowJson : RuleRow -> Json
ruleRowJson row =
  let m = row.rrMeta
  jObject [
    ("name", JString m.name),
    ("summary", JString m.summary),
    ("doc", JString m.doc),
    ("category", JString (categoryText m.category)),
    ("scope", JString (scopeText m.scope)),
    ("ratchet", JString (ratchetText m.ratchet)),
    ("severity", JString (ppSeverity m.defaultSeverity)),
    ("fixability", JString (fixabilityText m.fixability)),
    (
      "maxApplicability",
      optionOr
        JNull
        (map
          (a => JString (applicabilityText a))
          (maxApplicability m.fixability)),
    ),
    ("needs", jArray (map (n => JString (needText n)) m.needs)),
    ("tiers", jArray (map (t => JString (tierText t)) row.rrTiers)),
  ]

-- `--explain <rule>`: the summary, the documentation, then the classification.
-- An unknown name is an `Err` that offers the first registered rule whose name
-- contains the argument, when there is one.
export
explainRule : String -> Result String String
explainRule q = match filter (row => rowName row == q) allRuleRows
  row :: _ => Ok (explainText row)
  [] =>
    let near = filter (row => Str.contains q (rowName row)) allRuleRows
    match near
      row :: _ => Err "unknown rule `\{q}` (did you mean `\{rowName row}`?)"
      [] => Err "unknown rule `\{q}` (see `medaka lint --list-rules`)"

explainText : RuleRow -> String
explainText row =
  let m = row.rrMeta
  joinNl [
    m.name,
    "",
    m.summary,
    "",
    m.doc,
    "",
    "scope: \{scopeText m.scope}  category: \{categoryText m.category}  ratchet: \{ratchetText m.ratchet}  fixability: \{fixabilityText m.fixability}  tiers: \{tiersText row.rrTiers}",
  ]

-- The generated page `docs/ops/LINT-RULES.md`.  The `lint_test.mdk` test
-- "docs/ops/LINT-RULES.md matches the registry" compares the checked-in page
-- with this text.
export
rulesPageMarkdown : String
rulesPageMarkdown =
  joinNl
      ([
          "# Lint rules",
          "",
          "<!-- Generated by `medaka lint --list-rules --markdown`. Do not edit by hand. -->",
          "",
          "Every rule `medaka lint` knows. `universal` rules are meaningful in any Medaka program; `internal` rules enforce this repository's own conventions. `gated` rules must have zero findings across the enforced tree; `baselined` rules may only fall (`docs/ops/CLI-CONFORMANCE.md`, `.githooks/pre-commit`). Per-rule detail: `medaka lint --explain <rule>`.",
          "",
          "| Rule | Scope | Category | Ratchet | Fix | Tiers |",
          "|---|---|---|---|---|---|",
        ]
        ++ map rulesPageTableRow allRuleRows
        ++ flatMap rulesPageSection allRuleRows)
    ++ "\n"

rulesPageTableRow : RuleRow -> String
rulesPageTableRow row =
  let m = row.rrMeta
  "| [`\{m.name}`](#\{m.name}) | \{scopeText m.scope} | \{categoryText m.category} | \{ratchetText m.ratchet} | \{fixabilityText m.fixability} | \{joinWith ", " (map tierText row.rrTiers)} |"

rulesPageSection : RuleRow -> List String
rulesPageSection row =
  let m = row.rrMeta
  ["", "## \{m.name}", "", m.summary, ""] ++ docBody m.doc

-- The page for users, `docs/reference/lint-rules.md`: the universal rules, each with
-- its documentation.  A `summary` is the text of a finding and is left out.  The
-- `lint_test.mdk` test "docs/reference/lint-rules.md matches the registry" compares
-- the checked-in page with this text.
export
rulesReferenceMarkdown : String
rulesReferenceMarkdown =
  let rows = filter (row => row.rrMeta.scope == Universal) allRuleRows
  joinNl
      ([
          "# Lint Rules",
          "",
          "<!-- Generated by `medaka lint --list-rules --scope=universal --markdown`. Do not edit by hand. -->",
          "<!-- description: Every rule `medaka lint` applies to a Medaka program, with an example of what it reports. -->",
          "",
          "`medaka lint` reports code that is correct but could be clearer, shorter or faster, and some code that is probably a mistake. It takes files or directories, and with no argument it reads the whole project:",
          "",
          "```sh",
          "medaka lint",
          "medaka lint src/main.mdk",
          "```",
          "",
          "Each finding starts with the name of its rule:",
          "",
          "```text",
          "warning: main.mdk:1:4: [rule-not-eq] negated equality. Rewrite as '1 /= 2'",
          "```",
          "",
          "To keep one piece of code as it is, put `-- lint-disable-next-line rule-not-eq` on the line above it. Add the reason at the end of that line, such as `-- never more than ten items`. `--disable=rule-not-eq` turns a rule off for one run, and `--only=rule-not-eq` runs it alone.",
          "",
          "`medaka lint --fix` rewrites what it can. The last column of the table says what it does for each rule:",
          "",
          "- *yes*: the command makes the change.",
          "- *unsafe*: the change can make the program behave differently, so the command makes it only with `--unsafe-fixes`. Read the result before you keep it.",
          "- *yes, sometimes unsafe*: in some places the old code was the only thing that told the compiler a type. `if x then True else False` says that `x` is a `Bool`, and `x` alone does not. There the change needs `--unsafe-fixes` too. Giving the function a type signature makes it safe.",
          "- *no*: you make the change yourself.",
          "",
          "Code of the kind *correctness* is wrong whenever it runs, and code of the kind *suspicious* is probably a mistake.",
          "",
          "| Rule | Kind | Fix |",
          "|---|---|---|",
        ]
        ++ map referenceTableRow rows
        ++ flatMap referenceSection rows)
    ++ "\n"

referenceTableRow : RuleRow -> String
referenceTableRow row =
  let m = row.rrMeta
  "| [`\{m.name}`](#\{m.name}) | \{referenceKind m.category} | \{referenceFix m.fixability} |"

referenceSection : RuleRow -> List String
referenceSection row =
  ["", "## `\{row.rrMeta.name}`", ""] ++ referenceBody row.rrMeta.doc

referenceKind : Category -> String
referenceKind Perf = "performance"
referenceKind other = categoryText other

referenceFix : Fixability -> String
referenceFix Fixable = "yes"
referenceFix FixableSometimesUnsafe = "yes, sometimes unsafe"
referenceFix FixableUnsafe = "unsafe"
referenceFix SuggestOnly = "no"
referenceFix NotFixable = "no"

-- The prose of a universal rule, then its two programs as `medaka` blocks, without the
-- indent they have in `--explain`.
referenceBody : String -> List String
referenceBody doc = match Str.splitOnce "\n\nBefore:\n" doc
  None => [doc]
  Some (prose, example) =>
    let (before, after) =
      optionOr (example, "") (Str.splitOnce "\nAfter:\n" example)
    [prose, "", "Before:", ""]
      ++ programBlock before
      ++ ["", "After:", ""]
      ++ programBlock after

programBlock : String -> List String
programBlock program =
  ["```medaka"]
    ++ map (l => optionOr l (Str.stripPrefix "  " l)) (Str.lines program)
    ++ ["```"]

-- Prose before the first `Before:` stays prose; the example goes in a fence.
docBody : String -> List String
docBody doc = match Str.indexOf "\n\nBefore:" doc
  None => [doc]
  Some i =>
    [Str.take i doc, "", "```"] ++ Str.lines (Str.drop (i + 2) doc) ++ ["```"]

-- Resolve `--cache` to `Some (cacheDir, ruleSetStamp)`, or `None` to run
-- uncached.  `--fix` (and `--json`, which never reaches here) is out of v1
-- scope: --fix REWRITES the files whose content is the cache key, and ESLint's
-- --cache+--fix is a known sharp edge; --json is a separate per-file path.
-- Combining --cache with either is a silent no-op, not an error.
--
-- The cache dir hangs off the project root — the same `medaka.toml` walk-up the
-- rest of the CLI uses, which falls back to the cwd when there is no manifest
-- (the repo root case: `medaka lint compiler stdlib sqlite` runs where no
-- medaka.toml sits, and lands the cache at the repo root, which is what the
-- pre-commit hook wants).  A cache dir that resolves somewhere unexpected costs
-- misses, never wrong answers.
--
-- The stamp is the binary alone.  What the declaration index contributes is a
-- separate key on the shard's index-reading findings (`indexKeyFor`), so an
-- edit to a stdlib file re-runs only the rules that read the index.
export
lintCacheCtx : Bool -> Bool -> <IO> Option (String, String)
lintCacheCtx False _ = None
lintCacheCtx True True = None
lintCacheCtx True False =
  let root = findProjectRootOrSelf (canonicalOrSelf ".")
  let binStamp = ruleSetStamp ()
  -- An empty stamp means the binary could not be read, so the rule set cannot
  -- be identified — the one input that makes a hit meaningful is missing.
  -- Decline rather than share a cache across unknown rule sets.
  if binStamp == "" then
    None
  else
    Some (cacheDirOf (lintCacheOverride ()) root, binStamp)

-- `medaka lint --json`: run the lint pipeline over every resolved target file
-- and emit the SAME `{"files":[{"file":...,"diagnostics":[...]}]}` envelope
-- `medaka check --json` emits (via `cjAllToJson`) — one schema for both
-- surfaces.  Each `Finding` becomes a `Diag` via `findingToDiag`
-- (inside `lintFileDiagTripleParsed`), which stamps the lint RULE NAME into
-- the diagnostic's "code" field.  Cross-file rules take part: the per-file pass already parses every target
-- (`lintFileDiagTripleParsed`), and `--json` summarizes those parses and
-- evaluates the project rules over them (the human-text path reaches the tier
-- from entries instead, see `runProjectReport`).  Each
-- resulting `Finding` is folded into its OWN file's `diagnostics` array via
-- `mergeProjectIntoTriples` (never a new top-level key).  A duplicate whose
-- partner file lay outside `files` would be folded into a synthesized entry
-- for that file instead — `mergeProjectIntoTriples`'s own defensive
-- fallback, unreachable today since `files` is exactly the set every
-- project rule here runs over.  `--fix` never reaches this function.
-- Exit 1 iff any diagnostic is a
-- hard error (severity 1) — matches `runCheckJsonCmd`'s convention.
export
runLintJsonCmd : LintRun -> List FileDiags -> List String -> <IO> Unit
runLintJsonCmd run refused files =
  let quads = lintFilesToDiagQuads run files
  let cross = projectJsonFindings run quads
  let merged =
    refused ++ mergeProjectIntoTriples cross (map dropQuadParse quads)
  putStr (cjAllToJson merged)
  if anyList cjLintTripleHasErr merged then stageExit 1

-- A package fault as the entry of its manifest in the `--json` document.
export
faultEntry : StdlibIndexError -> FileDiags
faultEntry fault = FileDiags {
  path = fault.path,
  source = fault.source,
  diags = [fault.diagnostic],
}

-- The first few of [paths], and how many more there are.
export
namedPaths : List String -> String
namedPaths paths =
  let more = listLen paths - mostNamed
  let rest = if more > 0 then " and \{intToString more} more" else ""
  "\{joinWith ", " (take mostNamed paths)}\{rest}"

mostNamed : Int
mostNamed = 5

-- The project rules' findings over the parses the per-file pass left in `quads`, so
-- that no file is read twice.  `medaka lint --json` and the MCP server fold them
-- into their own files' diagnostics.
export
projectJsonFindings : LintRun -> List LintedSource -> <IO> List Finding
projectJsonFindings run quads =
  activeProjectFindings run (map (quadSummaries run.lrOnly run.lrDisable) quads)
    |> applySuppressionsMulti (map quadToSrc quads)
    |> applyFindingDeny run.lrDeny

-- The project rules' findings over the files' summaries, without those of a rule
-- that is off for the file a finding is in.
activeProjectFindings : LintRun ->
  List (String, List (String, Summary)) ->
  <IO> List Finding
activeProjectFindings run summaries =
  runProjectRules run.lrOnly run.lrDisable run.lrIndex summaries
    |> dropInactiveInternalProject allProjectRules run.lrInternal
    |> dropExemptFindings run

-- A parsed file's project-rule summaries, from the parse alone.
quadSummaries : List String ->
  List String ->
  LintedSource ->
  <IO> (String, List (String, Summary))
quadSummaries only disable (LintedSource { path, source, positions, decls, ... }) =
  let facts =
    withCanonPath (canonicalOrSelf path) (mkFileFacts source decls positions)
  (path, fileSummaries only disable path facts positions decls)

quadToSrc : LintedSource -> (String, String)
quadToSrc file = (file.path, file.source)

export
dropQuadParse : LintedSource -> FileDiags
dropQuadParse file =
  FileDiags { path = file.path, source = file.source, diags = file.diags }

-- Every file's diagnostics with its parse, which the project rules read, in order.
export
lintFilesToDiagQuads : LintRun -> List String -> <IO> List LintedSource
lintFilesToDiagQuads run = map (fileDiagQuad run)

fileDiagQuad : LintRun -> String -> <IO> LintedSource
fileDiagQuad run file =
  let disable = run.lrDisable ++ fileDisabledFor run file
  applyBaselineQuad
    run
    (lintFileDiagTripleParsed run.lrIndex disable run.lrOnly run.lrDeny file)

-- Reports on stderr what the text path does: stdout stays one JSON document, and a
-- reader of the terminal still learns which count moved.
applyBaselineQuad : LintRun -> LintedSource -> <IO> LintedSource
applyBaselineQuad run file = match ratchetOf run file.path
  None => file
  Some (FileRatchet { key, rows, gated }) =>
    reportBaselineViolations
      key
      (countedBy gated (baselineDiagViolations rows key file.diags))
    { file |
      diags = promoteDiags gated (applyBaselineToDiags rows key file.diags),
    }

-- Every file's diagnostics alone, for `--write-baseline`.
export
lintFilesToDiagTriples : LintRun -> List String -> <IO> List FileDiags
lintFilesToDiagTriples run = map (file => dropQuadParse (fileDiagQuad run file))

cjLintTripleHasErr : FileDiags -> Bool
cjLintTripleHasErr file = anyList diagIsError file.diags

applyBaselineFindings : LintRun -> String -> List Finding -> <IO> List Finding
applyBaselineFindings _ _ [] = []
applyBaselineFindings run target findings =
  let (promoted, overruns) = ratcheted run target findings
  reportBaselineViolations overruns.key overruns.found
  promoted

-- The counts of one file that its rows do not cover, under the file's key.
public export data Overruns = Overruns { key : String, found : List Overrun }

-- The findings of one file with those that break its ratchet made errors, and the
-- counts that did.
export
ratcheted : LintRun -> String -> List Finding -> <IO> (List Finding, Overruns)
ratcheted run target findings = match ratchetOf run target
  None => (findings, Overruns { key = target, found = [] })
  Some (FileRatchet { key, rows, gated }) => (
    applyFindingDeny gated (applyBaselineToFindings rows key findings),
    Overruns {
      key = key,
      found =
        countedBy
          gated
          (baselineViolations rows key (map findingRuleOf findings)),
    },
  )

-- The [overruns] a row could cover: a rule of [gated] has no count to pass.
countedBy : List String -> List Overrun -> List Overrun
countedBy gated = filter ((over : Overrun) => not (contains over.rule gated))

-- What may not rise in one file: its [key] in the baseline [rows], and the rules
-- that may not fire in it whatever a row says.
data FileRatchet = FileRatchet {
  key : String,
  rows : LintBaseline,
  gated : List String,
}

ratchetOf : LintRun -> String -> <IO> Option FileRatchet
ratchetOf run target = match run.lrBaseline
  NoBaseline => None
  GivenBaseline cwd rows =>
    Some FileRatchet { key = baselineKeyOf cwd target, rows = rows, gated = [] }
  SettingsBaseline => andThen (settingsHolding target) (settings =>
    map
      (rows => FileRatchet {
        key = settingsKey settings (canonicalOrSelf target),
        rows = rows,
        gated = gatedRuleNames,
      })
      settings.lsBaseline)

-- Whether a finding of a `gated` rule in [target] is an error by the settings.
export
holdsGated : LintRun -> String -> <IO> Bool
holdsGated run target =
  option False (held => not (isEmpty held.gated)) (ratchetOf run target)

-- The settings that hold [target]; the verb has already refused a fault in them
-- (`settingsFault`).
settingsHolding : String -> <IO> Option LintSettings
settingsHolding target = resultOr None (settingsOf target)

-- The first fault in the settings files that hold [targets].
export
settingsFault : List String -> <IO> Option String
settingsFault = findMap (target => match settingsOf target
  Err why => Some why
  Ok _ => None)

-- On stderr, beside the promoted findings on stdout: the finding text says what
-- the rule found, this says which count moved and what it was allowed to be.
export
reportBaselineViolations : String -> List Overrun -> <IO> Unit
reportBaselineViolations key = each (over =>
  ePutStrLn "medaka lint: baseline: \{baselineViolationLine key over}")

export
baselineFileCodes : String -> FileDiags -> (String, List String)
baselineFileCodes cwd file =
  (baselineKeyOf cwd file.path, map diagCodeOf file.diags)

-- Run the project-rule tier over the whole set from the summaries the per-file
-- pass produced, cached and fresh alike: a cache hit has no parse to give the
-- tier, and a summary is all the tier reads.  Findings render AFTER the
-- per-file output under a `cross-file:` header.  --only/--disable are honored
-- inside `runProjectRules`; --deny promotion is applied here (mirrors the
-- per-file path).  Directives are the entries' own (already parsed, cached or
-- fresh).  Returns whether any finding is an error severity (feeds the exit
-- code).
--
-- The evaluation runs every time, over ALL files.  Only its per-file INPUTS are
-- cached.  A duplicate-body finding names file A because of file B, so caching
-- these findings would leave A's finding standing after B stopped duplicating
-- it — A is unchanged, so A hits.  Scenario 3 of
-- test/diff_compiler_lint_cache.sh is exactly that edit and exists to catch
-- anyone who tries it.
export
runProjectReport : LintRun -> List LintEntry -> <IO> Bool
runProjectReport run entries =
  reportProjectFindings (projectFindings run entries)

-- The project rules' findings over [entries], without the suppressed ones.
export
projectFindings : LintRun -> List LintEntry -> <IO> List Finding
projectFindings run entries =
  activeProjectFindings run (map entrySummaries entries)
    |> applySuppressionsMultiDirs (map entryDirTable entries)
    |> applyFindingDeny run.lrDeny

entrySummaries : LintEntry -> (String, List (String, Summary))
entrySummaries e = (e.path, e.summaries)

entryDirTable : LintEntry -> (String, List Directive)
entryDirTable e = (e.path, e.directives)

-- Tail of the project-rule report: render (after the per-file
-- output, under a `cross-file:` header) and report whether anything was an
-- error.
export
reportProjectFindings : List Finding -> <IO> Bool
reportProjectFindings [] = False
reportProjectFindings findings =
  putStrLn ""
  putStrLn "cross-file:"
  putStrLn (joinNl (map renderCrossFinding findings))
  anyList isFindingError findings

-- Render one cross-file finding.  The file path lives in the finding's loc; pass
-- it as the diagnostic's file (src="" → header-only, no carat, so output stays
-- deterministic across the whole file set).
renderCrossFinding : Finding -> String
renderCrossFinding f = ppDiagCliSrc "" (locFileOf f.loc) (findingToDiag f)

export
locFileOf : Option Loc -> String
locFileOf (Some (Loc file _ _ _ _)) = file
locFileOf None = ""

-- Resolve file args to a concrete list of .mdk paths.
-- Empty args → project root mode (find medaka.toml, collect every .mdk under it).
-- Each non-empty arg is expanded individually: a path listDir succeeds on is
-- treated as a directory (recursively collected); else it's kept as a literal
-- file path. This applies uniformly whether one or many targets are given, so
-- `medaka lint dirA dirB` expands BOTH dirs (not just the first).
export
resolveLintTargets : List String -> <IO> List String
resolveLintTargets [] =
  let cwd = canonicalOrSelf "."
  match findProjectRoot cwd
    None =>
      ePutStrLn
        "medaka lint: no medaka.toml found; run from a project directory or pass file/dir paths"
      stageExit 1
      []
    Some root => collectMdkFiles root
resolveLintTargets targets = flatMap expandLintTarget targets

-- ── internal-scope activation ───────────────────────────────────────────────
-- An internal rule (`scope = Internal`) enforces this repository's own
-- conventions, so it runs only where asked: `--internal`, a settings file that
-- says `internal = true` (`lint_settings.mdk`), or a manifest whose `[lint]`
-- section does (each checked per target file, the manifest being the nearest
-- `medaka.toml`).  Everywhere else the rule is added to the disable list,
-- which also keeps it out of a `--cache` replay (the cache holds the full roster;
-- findings are filtered at render time).
export
internalRuleNames : List String
internalRuleNames =
  map rowName (filter (row => isInternalScope row.rrMeta.scope) allRuleRows)

gatedRuleNames : List String
gatedRuleNames =
  map rowName (filter (row => row.rrMeta.ratchet == Gated) allRuleRows)

isInternalScope : Scope -> Bool
isInternalScope Internal = True
isInternalScope Universal = False

-- The names to add to a file's disable list when internal rules are not active
-- for it.
export
internalDisabledFor : Bool -> String -> <IO> List String
internalDisabledFor internalFlag target =
  if internalActiveFor internalFlag target then [] else internalRuleNames

-- Everything switched off for one target beyond the run's own `--disable`: the
-- inactive internal-scope rules and the target's exemption row.
export
fileDisabledFor : LintRun -> String -> <IO> List String
fileDisabledFor run target =
  internalDisabledFor run.lrInternal target ++ exemptRulesOf run target

-- The rules whose findings in [target] a table drops: the one `--exempt` gave, else
-- that of the settings.
exemptRulesOf : LintRun -> String -> <IO> List String
exemptRulesOf run target = match run.lrExempt
  Some table => exemptRulesFor table target
  None => match settingsHolding target
    Some settings => exemptRulesFor settings.lsExempt (canonicalOrSelf target)
    None => []

-- The project tier's half of `--exempt`: a finding is dropped when its rule is
-- exempt for the file it lands in.
dropExemptFindings : LintRun -> List Finding -> <IO> List Finding
dropExemptFindings run = filter (f =>
  not (contains (findingRuleOf f) (exemptRulesOf run (findingFileOf f))))

findingFileOf : Finding -> String
findingFileOf f = locFileOf f.loc

export
internalActiveFor : Bool -> String -> <IO> Bool
internalActiveFor True _ = True
internalActiveFor False target =
  option False (settings => settings.lsInternal) (settingsHolding target)
    || internalActiveForDir
      (canonicalOrSelf (entryDirOf (lintStdlibDir ()) target))

-- CLI-CONFORMANCE §5f: `--only`/`--deny` naming an internal rule where internal
-- rules are not active matches nothing and would exit 0 like a clean file.
-- The message for the first target it cannot reach, or `None`.
export
inactiveInternalRuleUse : Bool ->
  List String ->
  List String ->
  <IO> Option String
inactiveInternalRuleUse internalFlag names files =
  let named = filter (n => contains n internalRuleNames) names
  if internalFlag || isEmpty named then
    None
  else
    firstInactiveTarget (joinWith ", " named) files

firstInactiveTarget : String -> List String -> <IO> Option String
firstInactiveTarget named files =
  find (f => not (internalActiveFor False f)) files
    |> map (f =>
      "internal rule \{named} is not active for `\{f}`; pass --internal, or set `internal = true` in a \{settingsFile} above it or under `[lint]` in the project's medaka.toml")

-- The project-rule tier sees every target at once, so its internal-scope rules
-- cannot be switched off by a per-file disable list.  Their findings are
-- filtered instead, by whether internal rules are active for the file each
-- finding lands in.
export
dropInactiveInternalProject : List ProjectRule ->
  Bool ->
  List Finding ->
  <IO> List Finding
dropInactiveInternalProject rules internalFlag fs0 = go fs0
  where
    go [] = []
    go (f :: rest) =
      let keep =
        if isInternalProjectRule rules (f : Finding).rule then
          findingInActiveProject internalFlag f
        else
          True
      let kept = go rest
      if keep then f :: kept else kept

isInternalProjectRule : List ProjectRule -> String -> Bool
isInternalProjectRule rules name = anyList (isInternalProjectNamed name) rules

isInternalProjectNamed : String -> ProjectRule -> Bool
isInternalProjectNamed name r = r.name == name && isInternalScope r.meta.scope

findingInActiveProject : Bool -> Finding -> <IO> Bool
findingInActiveProject internalFlag f = match f.loc
  Some (Loc file _ _ _ _) => internalActiveFor internalFlag file
  None => True

-- Activation is a property of the target's project, so the manifest walk starts
-- from the target's ABSOLUTE directory (a relative start would read whichever
-- manifest the cwd sits under).  Both answers are memoized for the process, in
-- one cell keyed `dir <path>` / `root <path>`: a directory resolves to its root
-- once, and a root's manifest is read and scanned once, instead of once per
-- target file.
internalActivationMemo : Ref (OrdMap Bool)
internalActivationMemo = Ref omEmpty

internalActiveForDir : String -> <IO> Bool
internalActiveForDir dir = match memoLookup "dir \{dir}"
  Some active => active
  None =>
    let active = match findProjectRoot dir
      Some root => internalActiveForRoot root
      None => False
    memoStore "dir \{dir}" active

internalActiveForRoot : String -> <IO> Bool
internalActiveForRoot root = match memoLookup "root \{root}"
  Some active => active
  None => memoStore "root \{root}" (manifestLintInternal root)

memoLookup : String -> Option Bool
memoLookup key = omLookup key !internalActivationMemo

memoStore : String -> Bool -> Bool
memoStore key active =
  internalActivationMemo := omInsert key active !internalActivationMemo
  active

-- What one run of the linter was asked for: the declaration index its rules read,
-- `--disable`, `--only` and `--deny`, `--internal`, the `--exempt` table when one was
-- given in place of the settings', where the counts it holds files to come from,
-- `--fix` with `--unsafe-fixes`, and whether it has more than one target, which adds
-- a "path:" header to each file's report and runs the project rules.
public export data LintRun = LintRun {
  lrIndex : StdlibIndex,
  lrDisable : List String,
  lrOnly : List String,
  lrDeny : List String,
  lrInternal : Bool,
  lrExempt : Option LintExempt,
  lrBaseline : BaselineSource,
  lrFix : Bool,
  lrUnsafe : Bool,
  lrMulti : Bool,
}

-- Where a run's baseline comes from.  [GivenBaseline] is `--baseline`, with the
-- directory its rows are relative to; a file no settings hold has none by
-- [SettingsBaseline].
public export data BaselineSource =
  | NoBaseline
  | SettingsBaseline
  | GivenBaseline String LintBaseline

-- A run that reports one file and holds it to no counts, given `--disable`, `--only`
-- and `--deny`.
export
lintRunOf : StdlibIndex -> List String -> List String -> List String -> LintRun
lintRunOf idx disable only deny = LintRun {
  lrIndex = idx,
  lrDisable = disable,
  lrOnly = only,
  lrDeny = deny,
  lrInternal = False,
  lrExempt = None,
  lrBaseline = NoBaseline,
  lrFix = False,
  lrUnsafe = False,
  lrMulti = False,
}

-- Fold over file list, running lint on each.  acc = whether any SevError seen.
-- Returns (anyError, entries).
--
-- `entries` is every readable target's LintEntry — the per-file lint result
-- (findings + project-rule summaries + inline directives), however obtained.
-- Under --cache these are what gets persisted, and the dirty ones are the files
-- that actually had to be linted this run.  The project-rule tier reads the
-- entries, never a parse, so a warm run holds no decls in memory.
--
-- The per-file printing order is unchanged: each file's report is emitted
-- (strictly) before the recursion.
export
lintFilesGo : LintRun ->
  Option (String, String) ->
  List String ->
  <IO> (Bool, List LintEntry)
lintFilesGo run cacheCtx files = go files False
  where
    go [] acc = (acc, [])
    go (f :: rest) acc =
      let disable = run.lrDisable ++ fileDisabledFor run f
      if run.lrFix then
        let hadErr =
          lintOneFileFix run.lrIndex run.lrUnsafe run.lrOnly disable f
        go rest (acc || hadErr)
      else
        let (hadErr, entries) =
          lintOneFileReport { run | lrDisable = disable } cacheCtx f
        let (restErr, restEntries) = go rest (acc || hadErr)
        (restErr, entries ++ restEntries)

-- Lint a single file in report mode.
-- With more than one target a "path:" header stands before a file's findings.
-- Returns (hadError, entries): the 0-or-1 element list carries this file's
-- LintEntry for the project-rule tier and the shard writer.
--
-- The `--cache` decision, in full: a HIT requires the shard to decode, and to
-- agree on the format version, the rule-set stamp, the path, the content hash
-- AND the index key.  Agreeing on all but the index key is a partial hit: the
-- file is parsed and only the index-reading rules re-run.  Anything else is a
-- miss.  `lint_cache.decodeEntry` owns that check; this function only decides
-- when to ask.
lintOneFileReport : LintRun ->
  Option (String, String) ->
  String ->
  <IO> (Bool, List LintEntry)
lintOneFileReport run cacheCtx target = match readVerbTarget "lint" target
  Err msg =>
    ePutStrLn msg
    (True, [])
  Ok src =>
    let wantSummaries =
      run.lrMulti && projectRuleSelected run.lrOnly run.lrDisable
    let found =
      entryOfFile
        run.lrIndex
        cacheCtx
        run.lrDisable
        run.lrOnly
        wantSummaries
        target
        src
    match found
      Err e =>
        each
          (d => ePutStrLn (ppDiagCliSrc src target d))
          (parseFailureDiags target src e)
        (True, [])
      Ok entry => lintOneFileRender run target src entry

lintOneFileRender : LintRun ->
  String ->
  String ->
  LintEntry ->
  <IO> (Bool, List LintEntry)
lintOneFileRender run target src entry =
  let findings = applyBaselineFindings run target (reportedFindings run entry)
  printFindings run.lrMulti target src findings
  (anyList isFindingError findings, [entry])

-- What a run reports of one file's entry: its findings without those an inline
-- `-- lint-disable-*` directive silences, then through the CLI flag filters
-- (--only/--disable/--deny).  A cached entry and a fresh one both come through
-- here, so a hit and a miss cannot print different things.
export
reportedFindings : LintRun -> LintEntry -> List Finding
reportedFindings run entry =
  applySuppressionsDirs entry.directives (entryFindings entry)
    |> applyFindingFilters run.lrDisable run.lrOnly run.lrDeny

-- The findings of one file, under a "path:" line where [withHeader] asks for one.
export
printFindings : Bool -> String -> String -> List Finding -> <IO> Unit
printFindings _ _ _ [] = ()
printFindings withHeader target src findings =
  let srcLines = srcLinesArr src
  if withHeader then putStrLn "\{target}:"
  putStrLn
    (joinNl
      (map (f => ppDiagCliLines srcLines target (findingToDiag f)) findings))

-- One file's entry: from the cache when `cacheCtx` is set and a shard answers,
-- else from a parse.  An unparsable file has no entry.
export
entryOfFile : StdlibIndex ->
  Option (String, String) ->
  List String ->
  List String ->
  Bool ->
  String ->
  String ->
  <IO> Result ParseError LintEntry
entryOfFile idx None disableNames onlyNames wantSummaries target src =
  map
    ((decls, pos) =>
      uncachedEntryOf
        idx
        disableNames
        onlyNames
        wantSummaries
        target
        src
        decls
        pos)
    (lintParseSource src)
entryOfFile idx (Some (cacheDir, stamp)) _ _ _ target src =
  cachedEntryOf allRules indexKeyFor idx cacheDir stamp target src

-- The entry a `--cache` run uses for one file: the shard if it answers in full,
-- the shard's free findings and summaries with the index-reading rules re-run
-- if the index answers the file's recorded questions differently, a fresh lint
-- of the whole `roster` otherwise.  `keyOf` names the index the index-reading
-- findings were made against; the soundness tests substitute a key without the
-- fingerprint (`indexKeyWith`).
export
cachedEntryOf : List Rule ->
  (List Rule -> StdlibIndex -> String) ->
  StdlibIndex ->
  String ->
  String ->
  String ->
  String ->
  <IO> Result ParseError LintEntry
cachedEntryOf = cachedEntryWith recordingStdlibIndex

-- `cachedEntryOf` with the index a file's rules are handed made by `view`.
-- Production records what the rules ask (`recordingStdlibIndex`); the
-- soundness tests pass the index unchanged to show that a shard whose questions
-- went unrecorded is served stale.
export
cachedEntryWith : (StdlibIndex -> StdlibIndex) ->
  List Rule ->
  (List Rule -> StdlibIndex -> String) ->
  StdlibIndex ->
  String ->
  String ->
  String ->
  String ->
  <IO> Result ParseError LintEntry
cachedEntryWith view roster keyOf idx cacheDir stamp target src =
  let hash = shardKeyOf (underStdlibDir target) (testSiblingSource target) src
  let key = keyOf roster idx
  let loaded =
    localAnswersChecked
      idx
      key
      target
      (loadEntry cacheDir stamp key (indexAnswersHold idx) target hash)
  match loaded
    ShardHit hit => Ok hit
    _ =>
      map
        ((decls, pos) =>
          cachedEntryFrom
            roster
            key
            (view idx)
            loaded
            target
            src
            hash
            decls
            pos)
        (lintParseSource src)

-- A hit is served only if every project file that the file's wildcard imports
-- were checked against is still there or still absent as recorded.  Those
-- answers come from the filesystem, which neither the shard's coarse key nor the
-- index fingerprint covers, so they are re-asked even when the key matches.
localAnswersChecked : StdlibIndex ->
  String ->
  String ->
  ShardLoad ->
  <IO> ShardLoad
localAnswersChecked idx key target (ShardHit hit) =
  let asked = filterList isLocalAnswer hit.indexAnswers
  let states = localModStates target (flatMap localModOf asked)
  if stdlibAnswersHold (withStdlibLocalMods states idx) asked then
    ShardHit hit
  else
    staleShard key hit
localAnswersChecked _ _ _ other = other

-- The recorded questions the index itself answers; those about project files
-- are `localAnswersChecked`'s.
indexAnswersHold : StdlibIndex -> List Answer -> Bool
indexAnswersHold idx answers =
  stdlibAnswersHold idx (filterList (a => not (isLocalAnswer a)) answers)

isLocalAnswer : Answer -> Bool
isLocalAnswer a = isSome (localModOfQuestion a.ansQuestion)

localModOf : Answer -> List String
localModOf a = match localModOfQuestion a.ansQuestion
  Some modId => [modId]
  None => []

-- Uncached, the excluded rules are skipped outright (their findings would be
-- filtered anyway).
uncachedEntryOf : StdlibIndex ->
  List String ->
  List String ->
  Bool ->
  String ->
  String ->
  List Decl ->
  Positions ->
  <IO> LintEntry
uncachedEntryOf idx disableNames onlyNames wantSummaries target src decls pos =
  let facts = mkFileFactsAt target src decls pos
  let rules = selectRules onlyNames disableNames
  LintEntry {
    path = target,
    contentHash = "",
    freeFindings =
      lintProgramRanked idx (indexed rules) (LintedFile target facts pos decls),
    indexFindings = [],
    indexKey = "",
    indexAnswers = [],
    summaries =
      if wantSummaries then
        fileSummaries onlyNames disableNames target facts pos decls
      else
        [],
    directives = factDirectives facts,
    dirty = True,
  }

-- Under --cache the shard must hold the full roster, so every rule runs, except
-- that a stale shard (`ShardStale`) already holds the index-free findings,
-- summaries and directives, and only the index-reading rules run again.  `idx`
-- is this file's own recording index, so what its rules asked is read back
-- once they have run.
cachedEntryFrom : List Rule ->
  String ->
  StdlibIndex ->
  ShardLoad ->
  String ->
  String ->
  String ->
  List Decl ->
  Positions ->
  <IO> LintEntry
cachedEntryFrom roster _ view (ShardStale stale) target src _ decls pos =
  let (idx, facts) = mkFileFactsIn view target src decls pos
  let indexed =
    lintProgramRanked
      idx
      (rankedIndexRules roster)
      (LintedFile target facts pos decls)
  { stale |
    indexFindings = indexed,
    indexAnswers = stdlibRecorded idx,
    dirty = True,
  }
cachedEntryFrom roster key view _ target src hash decls pos =
  let (idx, facts) = mkFileFactsIn view target src decls pos
  let all =
    lintProgramRanked idx (indexed roster) (LintedFile target facts pos decls)
  let (free, indexed) = splitByIndex roster all
  LintEntry {
    path = target,
    contentHash = hash,
    freeFindings = free,
    indexFindings = indexed,
    indexKey = key,
    indexAnswers = stdlibRecorded idx,
    summaries = fileSummaries [] [] target facts pos decls,
    directives = factDirectives facts,
    dirty = True,
  }

-- Fix a single file in-place.  Returns True only on I/O error (write errors exit 1).
lintOneFileFix : StdlibIndex ->
  Bool ->
  List String ->
  List String ->
  String ->
  <IO> Bool
lintOneFileFix idx unsafeMode onlyNames disableNames target =
  match readKeptTarget "lint" target
    Err msg =>
      ePutStrLn msg
      True
    Ok src =>
      let limit = if unsafeMode then Unsafe else Safe
      let place = fixPlaceOf target src
      match fixSource idx limit onlyNames disableNames place target src
        Err msg =>
          ePutStrLn msg
          True
        Ok run =>
          if writeFixed target src run then
            True
          else
            let fixed = fst (runParts run)
            let left =
              fixLeftovers idx onlyNames disableNames place target fixed
            match leftoversText unsafeMode target left
              Some line => putStrLn line
              None => ()
            False

-- Why the findings `--fix` left were left, one count per reason, or `None` when it
-- left none.  Under `--unsafe-fixes` an unsafe fix left behind is one that could
-- not be applied, as is a safe one.
leftoversText : Bool -> String -> List (Option Applicability) -> Option String
leftoversText _ _ [] = None
leftoversText unsafeMode target left =
  let total = listLen left
  let noFix = listLen (filterList isNone left)
  let unsafe =
    if unsafeMode then 0 else listLen (filterList (== Some Unsafe) left)
  let byHand = listLen (filterList (== Some Suggest) left)
  let parts = filterMap identity [
    countPart noFix "has no automatic fix" "have no automatic fix",
    countPart unsafe "needs `--unsafe-fixes`" "need `--unsafe-fixes`",
    countPart byHand "has a fix to apply by hand" "have a fix to apply by hand",
    countPart
      (total - noFix - unsafe - byHand)
      "has a fix this run could not apply"
      "have a fix this run could not apply",
  ]
  Some
    "\{intToString total} finding(s) left in \{target}: \{joinWith ", " parts}; `medaka lint` lists them"

countPart : Int -> String -> String -> Option String
countPart n one many
  | n == 0 = None
  | n == 1 = Some "1 \{one}"
  | otherwise = Some "\{intToString n} \{many}"

-- A run that stopped at the pass limit still writes what it fixed, unless the
-- file is byte-pinned; it exits non-zero (C3: everything but clean) so a script
-- sees the file is not done.  "Run again" is only offered when the write went
-- through: a refused file would be refused again.
writeFixed : String -> String -> FixRun -> <IO> Bool
writeFixed target src run =
  let (newSrc, n) = runParts run
  let failed = writeFixedSource target src newSrc n
  match run
    Capped _ _ =>
      if failed then
        True
      else
        ePutStrLn
          "\{target}: stopped after \{intToString fixPassLimit} passes; run again"
        True
    Settled _ _ => failed

writeFixedSource : String -> String -> String -> Int -> <IO> Bool
writeFixedSource target src newSrc n =
  if n == 0 && newSrc == src then
    putStrLn ("fixed 0 finding(s) in " ++ target)
    False
  else match pinnedRefusal target
    Some refusal =>
      ePutStrLn refusal
      True
    None => match rewriteSource target src newSrc
      Err msg =>
        ePutStrLn "\{target}: \{hostTextAt target msg}"
        stageExit 1
        True
      Ok _ =>
        putStrLn "fixed \{intToString n} finding(s) in \{target}"
        False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "listLen" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false) (mem "take" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "Positions" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false) (mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "manifestLintInternal" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false) (mem "readVerbTarget" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "diagIsError" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppSeverity" false) (mem "ppDiagCliLines" false) (mem "ppDiagCliSrc" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "collectMdkFiles" false) (mem "expandLintTarget" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Applicability" true) (mem "Category" true) (mem "ProjectRule" true) (mem "StdlibIndexError" true) (mem "Directive" false) (mem "Finding" false) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" true) (mem "RuleMeta" true) (mem "Scope" true) (mem "Summary" false) (mem "applicabilityText" false) (mem "maxApplicability" false) (mem "ruleMetaName" false) (mem "allProjectRules" false) (mem "StdlibIndex" false) (mem "allRules" false) (mem "applyFindingDeny" false) (mem "applyFindingFilters" false) (mem "applySuppressionsDirs" false) (mem "applySuppressionsMulti" false) (mem "applySuppressionsMultiDirs" false) (mem "factDirectives" false) (mem "fileSummaries" false) (mem "findingToDiag" false) (mem "fixLeftovers" false) (mem "fixPassLimit" false) (mem "fixSource" false) (mem "FixRun" true) (mem "runParts" false) (mem "isFindingError" false) (mem "LintedSource" true) (mem "lintFileDiagTripleParsed" false) (mem "lintParseSource" false) (mem "LintedFile" true) (mem "lintProgramRanked" false) (mem "indexKeyFor" false) (mem "rankedIndexRules" false) (mem "splitByIndex" false) (mem "mkFileFacts" false) (mem "mkFileFactsAt" false) (mem "withCanonPath" false) (mem "mkFileFactsIn" false) (mem "fixPlaceOf" false) (mem "localModStates" false) (mem "testSiblingSource" false) (mem "projectRuleSelected" false) (mem "selectRules" false) (mem "mergeProjectIntoTriples" false) (mem "runProjectRules" false))))
(DUse false (UseGroup ("tools" "lint_walk") ((mem "lintStdlibDir" false) (mem "underStdlibDir" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "recordingStdlibIndex" false) (mem "withStdlibLocalMods" false) (mem "localModOfQuestion" false) (mem "stdlibRecorded" false) (mem "stdlibAnswersHold" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "Answer" true) (mem "lintCacheOverride" false))))
(DUse false (UseGroup ("tools" "lint_cache") ((mem "LintEntry" true) (mem "ShardLoad" true) (mem "cacheDirOf" false) (mem "entryFindings" false) (mem "loadEntry" false) (mem "ruleSetStamp" false) (mem "shardKeyOf" false) (mem "staleShard" false))))
(DUse false (UseGroup ("tools" "lint_settings") ((mem "LintSettings" true) (mem "settingsFile" false) (mem "settingsKey" false) (mem "settingsOf" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "LintBaseline" false) (mem "LintExempt" false) (mem "applyBaselineToDiags" false) (mem "applyBaselineToFindings" false) (mem "baselineDiagViolations" false) (mem "baselineKeyOf" false) (mem "Overrun" true) (mem "baselineViolationLine" false) (mem "baselineViolations" false) (mem "diagCodeOf" false) (mem "exemptRulesFor" false) (mem "findingRuleOf" false) (mem "promoteDiags" false))))
(DTypeSig true "lintHelpText" (TyCon "String"))
(DFunDef false "lintHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka lint — Lint files/dirs against style rules\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka lint [paths...] [flags]\n")) (ELit (LString "  medaka lint --changed [--since <rev>] [flags]\n")) (ELit (LString "  medaka lint --list-rules [filters] [--json|--markdown]\n")) (ELit (LString "  medaka lint --explain <rule>\n")) (ELit (LString "\n")) (ELit (LString "Lint reads style, not types: a file with an unknown name or a type error can\n")) (ELit (LString "have no finding. `medaka check` checks it.\n")) (ELit (LString "\n")) (ELit (LString "  --fix                 rewrite fixable findings in-place\n")) (ELit (LString "  --unsafe-fixes        with --fix: also apply fixes that may change behavior\n")) (ELit (LString "                       or leave a type to be annotated\n")) (ELit (LString "  --json                emit the {\"files\":[...]} structured-diagnostics\n")) (ELit (LString "                       envelope instead of human text (--fix is ignored)\n")) (ELit (LString "  --cache                reuse per-file results for files whose content is\n")) (ELit (LString "                       unchanged (opt-in, like ESLint's --cache)\n")) (ELit (LString "  --disable=r1,r2,...    suppress findings from the named rules\n")) (ELit (LString "  --only=r1,...          keep only findings from the named rules\n")) (ELit (LString "  --deny=r1,...          promote findings from the named rules to error\n")) (ELit (LString "  --baseline=<file>      error only where a file's per-rule finding count\n")) (ELit (LString "                       exceeds its row in <file> (counts may fall freely)\n")) (ELit (LString "  --write-baseline=<f>   regenerate <f> from this run instead of reporting\n")) (ELit (LString "  --exempt=<file>        drop each listed file's findings of its listed rules\n")) (ELit (LString "                       before --deny and --baseline; every row of <file>\n")) (ELit (LString "                       needs a reason (test/lint_path_exempt.toml)\n")) (ELit (LString "  --changed              lint the .mdk files under this directory that differ\n")) (ELit (LString "                       from the last commit or are untracked, and report only\n")) (ELit (LString "                       the findings the change added; takes no file\n")) (ELit (LString "  --since <rev>          with --changed: the commit to compare with (default:\n")) (ELit (LString "                       HEAD, or the empty tree in a repository that has no\n")) (ELit (LString "                       commit yet)\n")) (ELit (LString "  --list-rules           list every rule with its metadata (--json for the\n")) (ELit (LString "                       machine form, --markdown for docs/ops/LINT-RULES.md,\n")) (ELit (LString "                       --markdown --scope=universal for\n")) (ELit (LString "                       docs/reference/lint-rules.md)\n")) (ELit (LString "  --scope=universal|internal     with --list-rules: keep one scope\n")) (ELit (LString "  --ratchet=gated|baselined      with --list-rules: keep one ratchet\n")) (ELit (LString "  --tier=file|cross              with --list-rules: keep one rule tier\n")) (ELit (LString "  --names                with --list-rules: print only the names, one per line\n")) (ELit (LString "  --explain <rule>       print a rule's summary and documentation\n")) (ELit (LString "  --internal             run the internal-scope rules on every target (they are\n")) (ELit (LString "                       otherwise on only under a manifest with [lint] internal = true)\n")) (ELit (LString "\n")) (ELit (LString "Settings: the nearest medaka-lint.toml at or above a file holds it, with the\n")) (ELit (LString "keys internal (true or false), baseline and exempt (the paths of those flags'\n")) (ELit (LString "files) and outside (paths it leaves alone; `dir/*` is dir's directories), all relative to it. With a baseline,\n")) (ELit (LString "a rule of the `gated` ratchet may not fire at all. A flag replaces its key.\n")) (ELit (LString "\n")) (ELit (LString "Target resolution: explicit file args are linted in order; a single\n")) (ELit (LString "directory arg lints every .mdk under it, recursively (dot-entries skipped);\n")) (ELit (LString "no args finds the medaka.toml project root and lints every .mdk under it.\n")) (ELit (LString "Exit 0 unless a SevError finding exists.\n")))))
(DData Abstract "RuleRow" () ((variant "RuleRow" (ConNamed (field "rrMeta" (TyCon "RuleMeta")) (field "rrTiers" (TyApp (TyCon "List") (TyCon "Tier")))))) ())
(DData Abstract "Tier" () ((variant "TierFile" (ConPos)) (variant "TierCross" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Tier")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TierFile") (PCon "TierFile")) () (EVar "True")) (arm (PTuple (PCon "TierCross") (PCon "TierCross")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "tierText" (TyFun (TyCon "Tier") (TyCon "String")))
(DFunDef false "tierText" ((PCon "TierFile")) (ELit (LString "file")))
(DFunDef false "tierText" ((PCon "TierCross")) (ELit (LString "cross")))
(DTypeSig true "allRuleRows" (TyApp (TyCon "List") (TyCon "RuleRow")))
(DFunDef false "allRuleRows" () (EBlock (DoLet false false (PVar "fileMetas") (EApp (EApp (EVar "map") (EVar "ruleMetaOf")) (EVar "allRules"))) (DoLet false false (PVar "crossMetas") (EApp (EApp (EVar "map") (EVar "crossMetaOf")) (EVar "allProjectRules"))) (DoLet false false (PVar "fileNames") (EApp (EApp (EVar "map") (EVar "ruleMetaName")) (EVar "fileMetas"))) (DoLet false false (PVar "crossNames") (EApp (EApp (EVar "map") (EVar "ruleMetaName")) (EVar "crossMetas"))) (DoLet false false (PVar "crossOnly") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "ruleMetaName") (EVar "m"))) (EVar "fileNames"))))) (EVar "crossMetas"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "mkRow") (EVar "m")) (EApp (EApp (EVar "tiersOf") (EApp (EVar "ruleMetaName") (EVar "m"))) (EVar "crossNames"))))) (EVar "fileMetas")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "mkRow") (EVar "m")) (EListLit (EVar "TierCross"))))) (EVar "crossOnly"))))))
(DTypeSig false "ruleMetaOf" (TyFun (TyCon "Rule") (TyCon "RuleMeta")))
(DFunDef false "ruleMetaOf" ((PVar "r")) (EFieldAccess (EVar "r") "meta"))
(DTypeSig false "crossMetaOf" (TyFun (TyCon "ProjectRule") (TyCon "RuleMeta")))
(DFunDef false "crossMetaOf" ((PVar "r")) (EFieldAccess (EVar "r") "meta"))
(DTypeSig false "mkRow" (TyFun (TyCon "RuleMeta") (TyFun (TyApp (TyCon "List") (TyCon "Tier")) (TyCon "RuleRow"))))
(DFunDef false "mkRow" ((PVar "m") (PVar "tiers")) (ERecordCreate "RuleRow" ((fa "rrMeta" (EVar "m")) (fa "rrTiers" (EVar "tiers")))))
(DTypeSig false "rowName" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "rowName" ((PVar "row")) (EApp (EVar "ruleMetaName") (EFieldAccess (EVar "row") "rrMeta")))
(DTypeSig false "tiersText" (TyFun (TyApp (TyCon "List") (TyCon "Tier")) (TyCon "String")))
(DFunDef false "tiersText" ((PVar "tiers")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (EVar "tierText")) (EVar "tiers"))))
(DTypeSig false "tiersOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Tier")))))
(DFunDef false "tiersOf" ((PVar "n") (PVar "crossNames")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "crossNames")) (EListLit (EVar "TierFile") (EVar "TierCross")) (EIf (EVar "otherwise") (EListLit (EVar "TierFile")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "scopeText" (TyFun (TyCon "Scope") (TyCon "String")))
(DFunDef false "scopeText" ((PCon "Universal")) (ELit (LString "universal")))
(DFunDef false "scopeText" ((PCon "Internal")) (ELit (LString "internal")))
(DTypeSig false "ratchetText" (TyFun (TyCon "Ratchet") (TyCon "String")))
(DFunDef false "ratchetText" ((PCon "Gated")) (ELit (LString "gated")))
(DFunDef false "ratchetText" ((PCon "Baselined")) (ELit (LString "baselined")))
(DTypeSig false "categoryText" (TyFun (TyCon "Category") (TyCon "String")))
(DFunDef false "categoryText" ((PCon "Correctness")) (ELit (LString "correctness")))
(DFunDef false "categoryText" ((PCon "Suspicious")) (ELit (LString "suspicious")))
(DFunDef false "categoryText" ((PCon "Perf")) (ELit (LString "perf")))
(DFunDef false "categoryText" ((PCon "Complexity")) (ELit (LString "complexity")))
(DFunDef false "categoryText" ((PCon "Style")) (ELit (LString "style")))
(DTypeSig false "fixabilityText" (TyFun (TyCon "Fixability") (TyCon "String")))
(DFunDef false "fixabilityText" ((PCon "Fixable")) (ELit (LString "fixable")))
(DFunDef false "fixabilityText" ((PCon "FixableSometimesUnsafe")) (ELit (LString "fixable-sometimes-unsafe")))
(DFunDef false "fixabilityText" ((PCon "FixableUnsafe")) (ELit (LString "fixable-unsafe")))
(DFunDef false "fixabilityText" ((PCon "SuggestOnly")) (ELit (LString "suggest-only")))
(DFunDef false "fixabilityText" ((PCon "NotFixable")) (ELit (LString "not-fixable")))
(DTypeSig false "needText" (TyFun (TyCon "Need") (TyCon "String")))
(DFunDef false "needText" ((PCon "NeedsStdlibIndex")) (ELit (LString "stdlib-index")))
(DFunDef false "needText" ((PCon "NeedsProjectIndex")) (ELit (LString "project-index")))
(DFunDef false "needText" ((PCon "NeedsWildIndex")) (ELit (LString "wildcard-index")))
(DFunDef false "needText" ((PCon "NeedsScopes")) (ELit (LString "scopes")))
(DTypeSig true "selectRuleRows" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "RuleRow")))))))
(DFunDef false "selectRuleRows" ((PVar "scope") (PVar "ratchet") (PVar "tier")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkChoice") (ELit (LString "--scope"))) (EApp (EApp (EVar "choicesOf") (EVar "scopeText")) (EListLit (EVar "Universal") (EVar "Internal")))) (EVar "scope"))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkChoice") (ELit (LString "--ratchet"))) (EApp (EApp (EVar "choicesOf") (EVar "ratchetText")) (EListLit (EVar "Gated") (EVar "Baselined")))) (EVar "ratchet"))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkChoice") (ELit (LString "--tier"))) (EApp (EApp (EVar "choicesOf") (EVar "tierText")) (EListLit (EVar "TierFile") (EVar "TierCross")))) (EVar "tier"))) (ELam ((PVar "t")) (EApp (EVar "Ok") (EApp (EApp (EVar "filter") (EApp (EApp (EApp (EVar "rowMatches") (EVar "s")) (EVar "r")) (EVar "t"))) (EVar "allRuleRows"))))))))))
(DTypeSig false "choicesOf" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "choicesOf" ((PVar "render") (PVar "values")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EApp (EVar "render") (EVar "v")) (EVar "v")))) (EVar "values")))
(DTypeSig false "checkChoice" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "checkChoice" (PWild PWild (PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "checkChoice" ((PVar "flagName") (PVar "choices") (PCon "Some" (PVar "v"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "choices")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "value")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "flagName"))) (ELit (LString " must be one of "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "choices"))))) (ELit (LString ", got `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "`")))))))
(DTypeSig false "rowMatches" (TyFun (TyApp (TyCon "Option") (TyCon "Scope")) (TyFun (TyApp (TyCon "Option") (TyCon "Ratchet")) (TyFun (TyApp (TyCon "Option") (TyCon "Tier")) (TyFun (TyCon "RuleRow") (TyCon "Bool"))))))
(DFunDef false "rowMatches" ((PVar "s") (PVar "r") (PVar "t") (PVar "row")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "optMatches") (EVar "s")) (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "scope")) (EApp (EApp (EVar "optMatches") (EVar "r")) (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "ratchet"))) (EMatch (EVar "t") (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "elem") (EVar "v")) (EFieldAccess (EVar "row") "rrTiers"))))))
(DTypeSig false "optMatches" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Bool")))))
(DFunDef false "optMatches" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "optMatches" ((PCon "Some" (PVar "v")) (PVar "actual")) (EBinOp "==" (EVar "v") (EVar "actual")))
(DTypeSig true "renderRuleRowsNames" (TyFun (TyApp (TyCon "List") (TyCon "RuleRow")) (TyCon "String")))
(DFunDef false "renderRuleRowsNames" ((PVar "rows")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "rowName")) (EVar "rows"))) (ELit (LString "\n"))))
(DTypeSig true "renderRuleRowsText" (TyFun (TyApp (TyCon "List") (TyCon "RuleRow")) (TyCon "String")))
(DFunDef false "renderRuleRowsText" ((PVar "rows")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "ruleRowLine")) (EVar "rows"))) (ELit (LString "\n"))))
(DTypeSig false "ruleRowLine" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "ruleRowLine" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "m") "name") (EApp (EVar "scopeText") (EFieldAccess (EVar "m") "scope")) (EApp (EVar "categoryText") (EFieldAccess (EVar "m") "category")) (EApp (EVar "ratchetText") (EFieldAccess (EVar "m") "ratchet")) (EApp (EVar "fixabilityText") (EFieldAccess (EVar "m") "fixability")) (EApp (EVar "tiersText") (EFieldAccess (EVar "row") "rrTiers")) (EFieldAccess (EVar "m") "summary"))))))
(DTypeSig true "renderRuleRowsJson" (TyFun (TyApp (TyCon "List") (TyCon "RuleRow")) (TyCon "String")))
(DFunDef false "renderRuleRowsJson" ((PVar "rows")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "rules")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "ruleRowJson")) (EVar "rows"))))))) (ELit (LString "\n"))))
(DTypeSig false "ruleRowJson" (TyFun (TyCon "RuleRow") (TyCon "Json")))
(DFunDef false "ruleRowJson" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "m") "name"))) (ETuple (ELit (LString "summary")) (EApp (EVar "JString") (EFieldAccess (EVar "m") "summary"))) (ETuple (ELit (LString "doc")) (EApp (EVar "JString") (EFieldAccess (EVar "m") "doc"))) (ETuple (ELit (LString "category")) (EApp (EVar "JString") (EApp (EVar "categoryText") (EFieldAccess (EVar "m") "category")))) (ETuple (ELit (LString "scope")) (EApp (EVar "JString") (EApp (EVar "scopeText") (EFieldAccess (EVar "m") "scope")))) (ETuple (ELit (LString "ratchet")) (EApp (EVar "JString") (EApp (EVar "ratchetText") (EFieldAccess (EVar "m") "ratchet")))) (ETuple (ELit (LString "severity")) (EApp (EVar "JString") (EApp (EVar "ppSeverity") (EFieldAccess (EVar "m") "defaultSeverity")))) (ETuple (ELit (LString "fixability")) (EApp (EVar "JString") (EApp (EVar "fixabilityText") (EFieldAccess (EVar "m") "fixability")))) (ETuple (ELit (LString "maxApplicability")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EVar "JString") (EApp (EVar "applicabilityText") (EVar "a"))))) (EApp (EVar "maxApplicability") (EFieldAccess (EVar "m") "fixability"))))) (ETuple (ELit (LString "needs")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "JString") (EApp (EVar "needText") (EVar "n"))))) (EFieldAccess (EVar "m") "needs")))) (ETuple (ELit (LString "tiers")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EVar "JString") (EApp (EVar "tierText") (EVar "t"))))) (EFieldAccess (EVar "row") "rrTiers")))))))))
(DTypeSig true "explainRule" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "explainRule" ((PVar "q")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "rowName") (EVar "row")) (EVar "q")))) (EVar "allRuleRows")) (arm (PCons (PVar "row") PWild) () (EApp (EVar "Ok") (EApp (EVar "explainText") (EVar "row")))) (arm (PList) () (EBlock (DoLet false false (PVar "near") (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EApp (EVar "Str.contains") (EVar "q")) (EApp (EVar "rowName") (EVar "row"))))) (EVar "allRuleRows"))) (DoExpr (EMatch (EVar "near") (arm (PCons (PVar "row") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown rule `")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "` (did you mean `"))) (EApp (EVar "$core.display") (EApp (EVar "rowName") (EVar "row")))) (ELit (LString "`?)"))))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown rule `")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "` (see `medaka lint --list-rules`)")))))))))))
(DTypeSig false "explainText" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "explainText" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EApp (EVar "joinNl") (EListLit (EFieldAccess (EVar "m") "name") (ELit (LString "")) (EFieldAccess (EVar "m") "summary") (ELit (LString "")) (EFieldAccess (EVar "m") "doc") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "scope: ")) (EApp (EVar "$core.display") (EApp (EVar "scopeText") (EFieldAccess (EVar "m") "scope")))) (ELit (LString "  category: "))) (EApp (EVar "$core.display") (EApp (EVar "categoryText") (EFieldAccess (EVar "m") "category")))) (ELit (LString "  ratchet: "))) (EApp (EVar "$core.display") (EApp (EVar "ratchetText") (EFieldAccess (EVar "m") "ratchet")))) (ELit (LString "  fixability: "))) (EApp (EVar "$core.display") (EApp (EVar "fixabilityText") (EFieldAccess (EVar "m") "fixability")))) (ELit (LString "  tiers: "))) (EApp (EVar "$core.display") (EApp (EVar "tiersText") (EFieldAccess (EVar "row") "rrTiers")))) (ELit (LString ""))))))))
(DTypeSig true "rulesPageMarkdown" (TyCon "String"))
(DFunDef false "rulesPageMarkdown" () (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "# Lint rules")) (ELit (LString "")) (ELit (LString "<!-- Generated by `medaka lint --list-rules --markdown`. Do not edit by hand. -->")) (ELit (LString "")) (ELit (LString "Every rule `medaka lint` knows. `universal` rules are meaningful in any Medaka program; `internal` rules enforce this repository's own conventions. `gated` rules must have zero findings across the enforced tree; `baselined` rules may only fall (`docs/ops/CLI-CONFORMANCE.md`, `.githooks/pre-commit`). Per-rule detail: `medaka lint --explain <rule>`.")) (ELit (LString "")) (ELit (LString "| Rule | Scope | Category | Ratchet | Fix | Tiers |")) (ELit (LString "|---|---|---|---|---|---|"))) (EApp (EApp (EVar "map") (EVar "rulesPageTableRow")) (EVar "allRuleRows"))) (EApp (EApp (EVar "flatMap") (EVar "rulesPageSection")) (EVar "allRuleRows")))) (ELit (LString "\n"))))
(DTypeSig false "rulesPageTableRow" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "rulesPageTableRow" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "| [`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString "`](#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString ") | "))) (EApp (EVar "$core.display") (EApp (EVar "scopeText") (EFieldAccess (EVar "m") "scope")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "categoryText") (EFieldAccess (EVar "m") "category")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "ratchetText") (EFieldAccess (EVar "m") "ratchet")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "fixabilityText") (EFieldAccess (EVar "m") "fixability")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "tierText")) (EFieldAccess (EVar "row") "rrTiers"))))) (ELit (LString " |"))))))
(DTypeSig false "rulesPageSection" (TyFun (TyCon "RuleRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rulesPageSection" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EBinOp "++" (EListLit (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "## ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString ""))) (ELit (LString "")) (EFieldAccess (EVar "m") "summary") (ELit (LString ""))) (EApp (EVar "docBody") (EFieldAccess (EVar "m") "doc"))))))
(DTypeSig true "rulesReferenceMarkdown" (TyCon "String"))
(DFunDef false "rulesReferenceMarkdown" () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "scope") (EVar "Universal")))) (EVar "allRuleRows"))) (DoExpr (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "# Lint Rules")) (ELit (LString "")) (ELit (LString "<!-- Generated by `medaka lint --list-rules --scope=universal --markdown`. Do not edit by hand. -->")) (ELit (LString "<!-- description: Every rule `medaka lint` applies to a Medaka program, with an example of what it reports. -->")) (ELit (LString "")) (ELit (LString "`medaka lint` reports code that is correct but could be clearer, shorter or faster, and some code that is probably a mistake. It takes files or directories, and with no argument it reads the whole project:")) (ELit (LString "")) (ELit (LString "```sh")) (ELit (LString "medaka lint")) (ELit (LString "medaka lint src/main.mdk")) (ELit (LString "```")) (ELit (LString "")) (ELit (LString "Each finding starts with the name of its rule:")) (ELit (LString "")) (ELit (LString "```text")) (ELit (LString "warning: main.mdk:1:4: [rule-not-eq] negated equality. Rewrite as '1 /= 2'")) (ELit (LString "```")) (ELit (LString "")) (ELit (LString "To keep one piece of code as it is, put `-- lint-disable-next-line rule-not-eq` on the line above it. Add the reason at the end of that line, such as `-- never more than ten items`. `--disable=rule-not-eq` turns a rule off for one run, and `--only=rule-not-eq` runs it alone.")) (ELit (LString "")) (ELit (LString "`medaka lint --fix` rewrites what it can. The last column of the table says what it does for each rule:")) (ELit (LString "")) (ELit (LString "- *yes*: the command makes the change.")) (ELit (LString "- *unsafe*: the change can make the program behave differently, so the command makes it only with `--unsafe-fixes`. Read the result before you keep it.")) (ELit (LString "- *yes, sometimes unsafe*: in some places the old code was the only thing that told the compiler a type. `if x then True else False` says that `x` is a `Bool`, and `x` alone does not. There the change needs `--unsafe-fixes` too. Giving the function a type signature makes it safe.")) (ELit (LString "- *no*: you make the change yourself.")) (ELit (LString "")) (ELit (LString "Code of the kind *correctness* is wrong whenever it runs, and code of the kind *suspicious* is probably a mistake.")) (ELit (LString "")) (ELit (LString "| Rule | Kind | Fix |")) (ELit (LString "|---|---|---|"))) (EApp (EApp (EVar "map") (EVar "referenceTableRow")) (EVar "rows"))) (EApp (EApp (EVar "flatMap") (EVar "referenceSection")) (EVar "rows")))) (ELit (LString "\n"))))))
(DTypeSig false "referenceTableRow" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "referenceTableRow" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "| [`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString "`](#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString ") | "))) (EApp (EVar "$core.display") (EApp (EVar "referenceKind") (EFieldAccess (EVar "m") "category")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "referenceFix") (EFieldAccess (EVar "m") "fixability")))) (ELit (LString " |"))))))
(DTypeSig false "referenceSection" (TyFun (TyCon "RuleRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "referenceSection" ((PVar "row")) (EBinOp "++" (EListLit (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "## `")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "name"))) (ELit (LString "`"))) (ELit (LString ""))) (EApp (EVar "referenceBody") (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "doc"))))
(DTypeSig false "referenceKind" (TyFun (TyCon "Category") (TyCon "String")))
(DFunDef false "referenceKind" ((PCon "Perf")) (ELit (LString "performance")))
(DFunDef false "referenceKind" ((PVar "other")) (EApp (EVar "categoryText") (EVar "other")))
(DTypeSig false "referenceFix" (TyFun (TyCon "Fixability") (TyCon "String")))
(DFunDef false "referenceFix" ((PCon "Fixable")) (ELit (LString "yes")))
(DFunDef false "referenceFix" ((PCon "FixableSometimesUnsafe")) (ELit (LString "yes, sometimes unsafe")))
(DFunDef false "referenceFix" ((PCon "FixableUnsafe")) (ELit (LString "unsafe")))
(DFunDef false "referenceFix" ((PCon "SuggestOnly")) (ELit (LString "no")))
(DFunDef false "referenceFix" ((PCon "NotFixable")) (ELit (LString "no")))
(DTypeSig false "referenceBody" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "referenceBody" ((PVar "doc")) (EMatch (EApp (EApp (EVar "Str.splitOnce") (ELit (LString "\n\nBefore:\n"))) (EVar "doc")) (arm (PCon "None") () (EListLit (EVar "doc"))) (arm (PCon "Some" (PTuple (PVar "prose") (PVar "example"))) () (EBlock (DoLet false false (PTuple (PVar "before") (PVar "after")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "example") (ELit (LString "")))) (EApp (EApp (EVar "Str.splitOnce") (ELit (LString "\nAfter:\n"))) (EVar "example")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "prose") (ELit (LString "")) (ELit (LString "Before:")) (ELit (LString ""))) (EApp (EVar "programBlock") (EVar "before"))) (EListLit (ELit (LString "")) (ELit (LString "After:")) (ELit (LString "")))) (EApp (EVar "programBlock") (EVar "after"))))))))
(DTypeSig false "programBlock" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "programBlock" ((PVar "program")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "```medaka"))) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EApp (EApp (EVar "optionOr") (EVar "l")) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "  "))) (EVar "l"))))) (EApp (EVar "Str.lines") (EVar "program")))) (EListLit (ELit (LString "```")))))
(DTypeSig false "docBody" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "docBody" ((PVar "doc")) (EMatch (EApp (EApp (EVar "Str.indexOf") (ELit (LString "\n\nBefore:"))) (EVar "doc")) (arm (PCon "None") () (EListLit (EVar "doc"))) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "Str.take") (EVar "i")) (EVar "doc")) (ELit (LString "")) (ELit (LString "```"))) (EApp (EVar "Str.lines") (EApp (EApp (EVar "Str.drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "doc")))) (EListLit (ELit (LString "```")))))))
(DTypeSig true "lintCacheCtx" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "lintCacheCtx" ((PCon "False") PWild) (EVar "None"))
(DFunDef false "lintCacheCtx" ((PCon "True") (PCon "True")) (EVar "None"))
(DFunDef false "lintCacheCtx" ((PCon "True") (PCon "False")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "canonicalOrSelf") (ELit (LString "."))))) (DoLet false false (PVar "binStamp") (EApp (EVar "ruleSetStamp") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "binStamp") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "cacheDirOf") (EApp (EVar "lintCacheOverride") (ELit LUnit))) (EVar "root")) (EVar "binStamp")))))))
(DTypeSig true "runLintJsonCmd" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runLintJsonCmd" ((PVar "run") (PVar "refused") (PVar "files")) (EBlock (DoLet false false (PVar "quads") (EApp (EApp (EVar "lintFilesToDiagQuads") (EVar "run")) (EVar "files"))) (DoLet false false (PVar "cross") (EApp (EApp (EVar "projectJsonFindings") (EVar "run")) (EVar "quads"))) (DoLet false false (PVar "merged") (EBinOp "++" (EVar "refused") (EApp (EApp (EVar "mergeProjectIntoTriples") (EVar "cross")) (EApp (EApp (EVar "map") (EVar "dropQuadParse")) (EVar "quads"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "cjAllToJson") (EVar "merged")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "cjLintTripleHasErr")) (EVar "merged")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))
(DTypeSig true "faultEntry" (TyFun (TyCon "StdlibIndexError") (TyCon "FileDiags")))
(DFunDef false "faultEntry" ((PVar "fault")) (ERecordCreate "FileDiags" ((fa "path" (EFieldAccess (EVar "fault") "path")) (fa "source" (EFieldAccess (EVar "fault") "source")) (fa "diags" (EListLit (EFieldAccess (EVar "fault") "diagnostic"))))))
(DTypeSig true "namedPaths" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "namedPaths" ((PVar "paths")) (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "listLen") (EVar "paths")) (EVar "mostNamed"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))))
(DTypeSig false "mostNamed" (TyCon "Int"))
(DFunDef false "mostNamed" () (ELit (LInt 5)))
(DTypeSig true "projectJsonFindings" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "LintedSource")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "projectJsonFindings" ((PVar "run") (PVar "quads")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "activeProjectFindings") (EVar "run")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "quadSummaries") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable"))) (EVar "quads"))) (EApp (EVar "applySuppressionsMulti") (EApp (EApp (EVar "map") (EVar "quadToSrc")) (EVar "quads")))) (EApp (EVar "applyFindingDeny") (EFieldAccess (EVar "run") "lrDeny"))))
(DTypeSig false "activeProjectFindings" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "activeProjectFindings" ((PVar "run") (PVar "summaries")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "runProjectRules") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable")) (EFieldAccess (EVar "run") "lrIndex")) (EVar "summaries")) (EApp (EApp (EVar "dropInactiveInternalProject") (EVar "allProjectRules")) (EFieldAccess (EVar "run") "lrInternal"))) (EApp (EVar "dropExemptFindings") (EVar "run"))))
(DTypeSig false "quadSummaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LintedSource") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary")))))))))
(DFunDef false "quadSummaries" ((PVar "only") (PVar "disable") (PRec "LintedSource" ((rf "path" None) (rf "source" None) (rf "positions" None) (rf "decls" None)) true)) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "withCanonPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (EApp (EApp (EApp (EVar "mkFileFacts") (EVar "source")) (EVar "decls")) (EVar "positions")))) (DoExpr (ETuple (EVar "path") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileSummaries") (EVar "only")) (EVar "disable")) (EVar "path")) (EVar "facts")) (EVar "positions")) (EVar "decls"))))))
(DTypeSig false "quadToSrc" (TyFun (TyCon "LintedSource") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "quadToSrc" ((PVar "file")) (ETuple (EFieldAccess (EVar "file") "path") (EFieldAccess (EVar "file") "source")))
(DTypeSig true "dropQuadParse" (TyFun (TyCon "LintedSource") (TyCon "FileDiags")))
(DFunDef false "dropQuadParse" ((PVar "file")) (ERecordCreate "FileDiags" ((fa "path" (EFieldAccess (EVar "file") "path")) (fa "source" (EFieldAccess (EVar "file") "source")) (fa "diags" (EFieldAccess (EVar "file") "diags")))))
(DTypeSig true "lintFilesToDiagQuads" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "LintedSource"))))))
(DFunDef false "lintFilesToDiagQuads" ((PVar "run")) (EApp (EVar "map") (EApp (EVar "fileDiagQuad") (EVar "run"))))
(DTypeSig false "fileDiagQuad" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "LintedSource")))))
(DFunDef false "fileDiagQuad" ((PVar "run") (PVar "file")) (EBlock (DoLet false false (PVar "disable") (EBinOp "++" (EFieldAccess (EVar "run") "lrDisable") (EApp (EApp (EVar "fileDisabledFor") (EVar "run")) (EVar "file")))) (DoExpr (EApp (EApp (EVar "applyBaselineQuad") (EVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "lintFileDiagTripleParsed") (EFieldAccess (EVar "run") "lrIndex")) (EVar "disable")) (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDeny")) (EVar "file"))))))
(DTypeSig false "applyBaselineQuad" (TyFun (TyCon "LintRun") (TyFun (TyCon "LintedSource") (TyEffect ("IO") None (TyCon "LintedSource")))))
(DFunDef false "applyBaselineQuad" ((PVar "run") (PVar "file")) (EMatch (EApp (EApp (EVar "ratchetOf") (EVar "run")) (EFieldAccess (EVar "file") "path")) (arm (PCon "None") () (EVar "file")) (arm (PCon "Some" (PRec "FileRatchet" ((rf "key" None) (rf "rows" None) (rf "gated" None)) false)) () (EBlock (DoExpr (EApp (EApp (EVar "reportBaselineViolations") (EVar "key")) (EApp (EApp (EVar "countedBy") (EVar "gated")) (EApp (EApp (EApp (EVar "baselineDiagViolations") (EVar "rows")) (EVar "key")) (EFieldAccess (EVar "file") "diags"))))) (DoExpr (ERecordUpdate (EVar "file") ((fa "diags" (EApp (EApp (EVar "promoteDiags") (EVar "gated")) (EApp (EApp (EApp (EVar "applyBaselineToDiags") (EVar "rows")) (EVar "key")) (EFieldAccess (EVar "file") "diags")))))))))))
(DTypeSig true "lintFilesToDiagTriples" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags"))))))
(DFunDef false "lintFilesToDiagTriples" ((PVar "run")) (EApp (EVar "map") (ELam ((PVar "file")) (EApp (EVar "dropQuadParse") (EApp (EApp (EVar "fileDiagQuad") (EVar "run")) (EVar "file"))))))
(DTypeSig false "cjLintTripleHasErr" (TyFun (TyCon "FileDiags") (TyCon "Bool")))
(DFunDef false "cjLintTripleHasErr" ((PVar "file")) (EApp (EApp (EVar "anyList") (EVar "diagIsError")) (EFieldAccess (EVar "file") "diags")))
(DTypeSig false "applyBaselineFindings" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "applyBaselineFindings" (PWild PWild (PList)) (EListLit))
(DFunDef false "applyBaselineFindings" ((PVar "run") (PVar "target") (PVar "findings")) (EBlock (DoLet false false (PTuple (PVar "promoted") (PVar "overruns")) (EApp (EApp (EApp (EVar "ratcheted") (EVar "run")) (EVar "target")) (EVar "findings"))) (DoExpr (EApp (EApp (EVar "reportBaselineViolations") (EFieldAccess (EVar "overruns") "key")) (EFieldAccess (EVar "overruns") "found"))) (DoExpr (EVar "promoted"))))
(DData Public "Overruns" () ((variant "Overruns" (ConNamed (field "key" (TyCon "String")) (field "found" (TyApp (TyCon "List") (TyCon "Overrun")))))) ())
(DTypeSig true "ratcheted" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Overruns")))))))
(DFunDef false "ratcheted" ((PVar "run") (PVar "target") (PVar "findings")) (EMatch (EApp (EApp (EVar "ratchetOf") (EVar "run")) (EVar "target")) (arm (PCon "None") () (ETuple (EVar "findings") (ERecordCreate "Overruns" ((fa "key" (EVar "target")) (fa "found" (EListLit)))))) (arm (PCon "Some" (PRec "FileRatchet" ((rf "key" None) (rf "rows" None) (rf "gated" None)) false)) () (ETuple (EApp (EApp (EVar "applyFindingDeny") (EVar "gated")) (EApp (EApp (EApp (EVar "applyBaselineToFindings") (EVar "rows")) (EVar "key")) (EVar "findings"))) (ERecordCreate "Overruns" ((fa "key" (EVar "key")) (fa "found" (EApp (EApp (EVar "countedBy") (EVar "gated")) (EApp (EApp (EApp (EVar "baselineViolations") (EVar "rows")) (EVar "key")) (EApp (EApp (EVar "map") (EVar "findingRuleOf")) (EVar "findings")))))))))))
(DTypeSig false "countedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Overrun")) (TyApp (TyCon "List") (TyCon "Overrun")))))
(DFunDef false "countedBy" ((PVar "gated")) (EApp (EVar "filter") (ELam ((PVar "over")) (ELet false PWild (EAnnot (EVar "over") (TyCon "Overrun")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "over") "rule")) (EVar "gated")))))))
(DData Private "FileRatchet" () ((variant "FileRatchet" (ConNamed (field "key" (TyCon "String")) (field "rows" (TyCon "LintBaseline")) (field "gated" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "ratchetOf" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "FileRatchet"))))))
(DFunDef false "ratchetOf" ((PVar "run") (PVar "target")) (EMatch (EFieldAccess (EVar "run") "lrBaseline") (arm (PCon "NoBaseline") () (EVar "None")) (arm (PCon "GivenBaseline" (PVar "cwd") (PVar "rows")) () (EApp (EVar "Some") (ERecordCreate "FileRatchet" ((fa "key" (EApp (EApp (EVar "baselineKeyOf") (EVar "cwd")) (EVar "target"))) (fa "rows" (EVar "rows")) (fa "gated" (EListLit)))))) (arm (PCon "SettingsBaseline") () (EApp (EApp (EVar "andThen") (EApp (EVar "settingsHolding") (EVar "target"))) (ELam ((PVar "settings")) (EApp (EApp (EVar "map") (ELam ((PVar "rows")) (ERecordCreate "FileRatchet" ((fa "key" (EApp (EApp (EVar "settingsKey") (EVar "settings")) (EApp (EVar "canonicalOrSelf") (EVar "target")))) (fa "rows" (EVar "rows")) (fa "gated" (EVar "gatedRuleNames")))))) (EFieldAccess (EVar "settings") "lsBaseline")))))))
(DTypeSig true "holdsGated" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "holdsGated" ((PVar "run") (PVar "target")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "held")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "held") "gated"))))) (EApp (EApp (EVar "ratchetOf") (EVar "run")) (EVar "target"))))
(DTypeSig false "settingsHolding" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LintSettings")))))
(DFunDef false "settingsHolding" ((PVar "target")) (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "settingsOf") (EVar "target"))))
(DTypeSig true "settingsFault" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "settingsFault" () (EApp (EVar "findMap") (ELam ((PVar "target")) (EMatch (EApp (EVar "settingsOf") (EVar "target")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (EVar "why"))) (arm (PCon "Ok" PWild) () (EVar "None"))))))
(DTypeSig true "reportBaselineViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Overrun")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "reportBaselineViolations" ((PVar "key")) (EApp (EVar "each") (ELam ((PVar "over")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: baseline: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "baselineViolationLine") (EVar "key")) (EVar "over")))) (ELit (LString "")))))))
(DTypeSig true "baselineFileCodes" (TyFun (TyCon "String") (TyFun (TyCon "FileDiags") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "baselineFileCodes" ((PVar "cwd") (PVar "file")) (ETuple (EApp (EApp (EVar "baselineKeyOf") (EVar "cwd")) (EFieldAccess (EVar "file") "path")) (EApp (EApp (EVar "map") (EVar "diagCodeOf")) (EFieldAccess (EVar "file") "diags"))))
(DTypeSig true "runProjectReport" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "LintEntry")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "runProjectReport" ((PVar "run") (PVar "entries")) (EApp (EVar "reportProjectFindings") (EApp (EApp (EVar "projectFindings") (EVar "run")) (EVar "entries"))))
(DTypeSig true "projectFindings" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "LintEntry")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "projectFindings" ((PVar "run") (PVar "entries")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "activeProjectFindings") (EVar "run")) (EApp (EApp (EVar "map") (EVar "entrySummaries")) (EVar "entries"))) (EApp (EVar "applySuppressionsMultiDirs") (EApp (EApp (EVar "map") (EVar "entryDirTable")) (EVar "entries")))) (EApp (EVar "applyFindingDeny") (EFieldAccess (EVar "run") "lrDeny"))))
(DTypeSig false "entrySummaries" (TyFun (TyCon "LintEntry") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))))))
(DFunDef false "entrySummaries" ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "path") (EFieldAccess (EVar "e") "summaries")))
(DTypeSig false "entryDirTable" (TyFun (TyCon "LintEntry") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Directive")))))
(DFunDef false "entryDirTable" ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "path") (EFieldAccess (EVar "e") "directives")))
(DTypeSig true "reportProjectFindings" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "reportProjectFindings" ((PList)) (EVar "False"))
(DFunDef false "reportProjectFindings" ((PVar "findings")) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "cross-file:")))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "renderCrossFinding")) (EVar "findings"))))) (DoExpr (EApp (EApp (EVar "anyList") (EVar "isFindingError")) (EVar "findings")))))
(DTypeSig false "renderCrossFinding" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "renderCrossFinding" ((PVar "f")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (ELit (LString ""))) (EApp (EVar "locFileOf") (EFieldAccess (EVar "f") "loc"))) (EApp (EVar "findingToDiag") (EVar "f"))))
(DTypeSig true "locFileOf" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "locFileOf" ((PCon "Some" (PCon "Loc" (PVar "file") PWild PWild PWild PWild))) (EVar "file"))
(DFunDef false "locFileOf" ((PCon "None")) (ELit (LString "")))
(DTypeSig true "resolveLintTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "resolveLintTargets" ((PList)) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka lint: no medaka.toml found; run from a project directory or pass file/dir paths")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EListLit)))) (arm (PCon "Some" (PVar "root")) () (EApp (EVar "collectMdkFiles") (EVar "root")))))))
(DFunDef false "resolveLintTargets" ((PVar "targets")) (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets")))
(DTypeSig true "internalRuleNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "internalRuleNames" () (EApp (EApp (EVar "map") (EVar "rowName")) (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "isInternalScope") (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "scope")))) (EVar "allRuleRows"))))
(DTypeSig false "gatedRuleNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gatedRuleNames" () (EApp (EApp (EVar "map") (EVar "rowName")) (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "ratchet") (EVar "Gated")))) (EVar "allRuleRows"))))
(DTypeSig false "isInternalScope" (TyFun (TyCon "Scope") (TyCon "Bool")))
(DFunDef false "isInternalScope" ((PCon "Internal")) (EVar "True"))
(DFunDef false "isInternalScope" ((PCon "Universal")) (EVar "False"))
(DTypeSig true "internalDisabledFor" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "internalDisabledFor" ((PVar "internalFlag") (PVar "target")) (EIf (EApp (EApp (EVar "internalActiveFor") (EVar "internalFlag")) (EVar "target")) (EListLit) (EVar "internalRuleNames")))
(DTypeSig true "fileDisabledFor" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fileDisabledFor" ((PVar "run") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "internalDisabledFor") (EFieldAccess (EVar "run") "lrInternal")) (EVar "target")) (EApp (EApp (EVar "exemptRulesOf") (EVar "run")) (EVar "target"))))
(DTypeSig false "exemptRulesOf" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "exemptRulesOf" ((PVar "run") (PVar "target")) (EMatch (EFieldAccess (EVar "run") "lrExempt") (arm (PCon "Some" (PVar "table")) () (EApp (EApp (EVar "exemptRulesFor") (EVar "table")) (EVar "target"))) (arm (PCon "None") () (EMatch (EApp (EVar "settingsHolding") (EVar "target")) (arm (PCon "Some" (PVar "settings")) () (EApp (EApp (EVar "exemptRulesFor") (EFieldAccess (EVar "settings") "lsExempt")) (EApp (EVar "canonicalOrSelf") (EVar "target")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig false "dropExemptFindings" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "dropExemptFindings" ((PVar "run")) (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "findingRuleOf") (EVar "f"))) (EApp (EApp (EVar "exemptRulesOf") (EVar "run")) (EApp (EVar "findingFileOf") (EVar "f"))))))))
(DTypeSig false "findingFileOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "findingFileOf" ((PVar "f")) (EApp (EVar "locFileOf") (EFieldAccess (EVar "f") "loc")))
(DTypeSig true "internalActiveFor" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "internalActiveFor" ((PCon "True") PWild) (EVar "True"))
(DFunDef false "internalActiveFor" ((PCon "False") (PVar "target")) (EBinOp "||" (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "settings")) (EFieldAccess (EVar "settings") "lsInternal"))) (EApp (EVar "settingsHolding") (EVar "target"))) (EApp (EVar "internalActiveForDir") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EApp (EVar "lintStdlibDir") (ELit LUnit))) (EVar "target"))))))
(DTypeSig true "inactiveInternalRuleUse" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "inactiveInternalRuleUse" ((PVar "internalFlag") (PVar "names") (PVar "files")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "internalRuleNames")))) (EVar "names"))) (DoExpr (EIf (EBinOp "||" (EVar "internalFlag") (EApp (EVar "isEmpty") (EVar "named"))) (EVar "None") (EApp (EApp (EVar "firstInactiveTarget") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named"))) (EVar "files"))))))
(DTypeSig false "firstInactiveTarget" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstInactiveTarget" ((PVar "named") (PVar "files")) (EBinOp "|>" (EApp (EApp (EVar "find") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "internalActiveFor") (EVar "False")) (EVar "f"))))) (EVar "files")) (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal rule ")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " is not active for `"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "`; pass --internal, or set `internal = true` in a "))) (EApp (EVar "$core.display") (EVar "settingsFile"))) (ELit (LString " above it or under `[lint]` in the project's medaka.toml")))))))
(DTypeSig true "dropInactiveInternalProject" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRule")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "dropInactiveInternalProject" ((PVar "rules") (PVar "internalFlag") (PVar "fs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "f") (PVar "rest"))) (EBlock (DoLet false false (PVar "keep") (EIf (EApp (EApp (EVar "isInternalProjectRule") (EVar "rules")) (EFieldAccess (EAnnot (EVar "f") (TyCon "Finding")) "rule")) (EApp (EApp (EVar "findingInActiveProject") (EVar "internalFlag")) (EVar "f")) (EVar "True"))) (DoLet false false (PVar "kept") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EIf (EVar "keep") (EBinOp "::" (EVar "f") (EVar "kept")) (EVar "kept"))))))) (EApp (EVar "go") (EVar "fs0"))))
(DTypeSig false "isInternalProjectRule" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRule")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isInternalProjectRule" ((PVar "rules") (PVar "name")) (EApp (EApp (EVar "anyList") (EApp (EVar "isInternalProjectNamed") (EVar "name"))) (EVar "rules")))
(DTypeSig false "isInternalProjectNamed" (TyFun (TyCon "String") (TyFun (TyCon "ProjectRule") (TyCon "Bool"))))
(DFunDef false "isInternalProjectNamed" ((PVar "name") (PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "name") (EVar "name")) (EApp (EVar "isInternalScope") (EFieldAccess (EFieldAccess (EVar "r") "meta") "scope"))))
(DTypeSig false "findingInActiveProject" (TyFun (TyCon "Bool") (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "findingInActiveProject" ((PVar "internalFlag") (PVar "f")) (EMatch (EFieldAccess (EVar "f") "loc") (arm (PCon "Some" (PCon "Loc" (PVar "file") PWild PWild PWild PWild)) () (EApp (EApp (EVar "internalActiveFor") (EVar "internalFlag")) (EVar "file"))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "internalActivationMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Bool"))))
(DFunDef false "internalActivationMemo" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "internalActiveForDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "internalActiveForDir" ((PVar "dir")) (EMatch (EApp (EVar "memoLookup") (EBinOp "++" (EBinOp "++" (ELit (LString "dir ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "active")) () (EVar "active")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "active") (EMatch (EApp (EVar "findProjectRoot") (EVar "dir")) (arm (PCon "Some" (PVar "root")) () (EApp (EVar "internalActiveForRoot") (EVar "root"))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EApp (EApp (EVar "memoStore") (EBinOp "++" (EBinOp "++" (ELit (LString "dir ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "")))) (EVar "active")))))))
(DTypeSig false "internalActiveForRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "internalActiveForRoot" ((PVar "root")) (EMatch (EApp (EVar "memoLookup") (EBinOp "++" (EBinOp "++" (ELit (LString "root ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "active")) () (EVar "active")) (arm (PCon "None") () (EApp (EApp (EVar "memoStore") (EBinOp "++" (EBinOp "++" (ELit (LString "root ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "")))) (EApp (EVar "manifestLintInternal") (EVar "root"))))))
(DTypeSig false "memoLookup" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "memoLookup" ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "internalActivationMemo"))))
(DTypeSig false "memoStore" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Bool"))))
(DFunDef false "memoStore" ((PVar "key") (PVar "active")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "internalActivationMemo")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "active")) (EUnOp "!" (EVar "internalActivationMemo"))))) (DoExpr (EVar "active"))))
(DData Public "LintRun" () ((variant "LintRun" (ConNamed (field "lrIndex" (TyCon "StdlibIndex")) (field "lrDisable" (TyApp (TyCon "List") (TyCon "String"))) (field "lrOnly" (TyApp (TyCon "List") (TyCon "String"))) (field "lrDeny" (TyApp (TyCon "List") (TyCon "String"))) (field "lrInternal" (TyCon "Bool")) (field "lrExempt" (TyApp (TyCon "Option") (TyCon "LintExempt"))) (field "lrBaseline" (TyCon "BaselineSource")) (field "lrFix" (TyCon "Bool")) (field "lrUnsafe" (TyCon "Bool")) (field "lrMulti" (TyCon "Bool"))))) ())
(DData Public "BaselineSource" () ((variant "NoBaseline" (ConPos)) (variant "SettingsBaseline" (ConPos)) (variant "GivenBaseline" (ConPos (TyCon "String") (TyCon "LintBaseline")))) ())
(DTypeSig true "lintRunOf" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "LintRun"))))))
(DFunDef false "lintRunOf" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny")) (ERecordCreate "LintRun" ((fa "lrIndex" (EVar "idx")) (fa "lrDisable" (EVar "disable")) (fa "lrOnly" (EVar "only")) (fa "lrDeny" (EVar "deny")) (fa "lrInternal" (EVar "False")) (fa "lrExempt" (EVar "None")) (fa "lrBaseline" (EVar "NoBaseline")) (fa "lrFix" (EVar "False")) (fa "lrUnsafe" (EVar "False")) (fa "lrMulti" (EVar "False")))))
(DTypeSig true "lintFilesGo" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LintEntry"))))))))
(DFunDef false "lintFilesGo" ((PVar "run") (PVar "cacheCtx") (PVar "files")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (ETuple (EVar "acc") (EListLit))) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "disable") (EBinOp "++" (EFieldAccess (EVar "run") "lrDisable") (EApp (EApp (EVar "fileDisabledFor") (EVar "run")) (EVar "f")))) (DoExpr (EIf (EFieldAccess (EVar "run") "lrFix") (EBlock (DoLet false false (PVar "hadErr") (EApp (EApp (EApp (EApp (EApp (EVar "lintOneFileFix") (EFieldAccess (EVar "run") "lrIndex")) (EFieldAccess (EVar "run") "lrUnsafe")) (EFieldAccess (EVar "run") "lrOnly")) (EVar "disable")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "||" (EVar "acc") (EVar "hadErr"))))) (EBlock (DoLet false false (PTuple (PVar "hadErr") (PVar "entries")) (EApp (EApp (EApp (EVar "lintOneFileReport") (ERecordUpdate (EVar "run") ((fa "lrDisable" (EVar "disable"))))) (EVar "cacheCtx")) (EVar "f"))) (DoLet false false (PTuple (PVar "restErr") (PVar "restEntries")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "||" (EVar "acc") (EVar "hadErr")))) (DoExpr (ETuple (EVar "restErr") (EBinOp "++" (EVar "entries") (EVar "restEntries"))))))))))) (EApp (EApp (EVar "go") (EVar "files")) (EVar "False"))))
(DTypeSig false "lintOneFileReport" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LintEntry"))))))))
(DFunDef false "lintOneFileReport" ((PVar "run") (PVar "cacheCtx") (PVar "target")) (EMatch (EApp (EApp (EVar "readVerbTarget") (ELit (LString "lint"))) (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (ETuple (EVar "True") (EListLit))))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "wantSummaries") (EBinOp "&&" (EFieldAccess (EVar "run") "lrMulti") (EApp (EApp (EVar "projectRuleSelected") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entryOfFile") (EFieldAccess (EVar "run") "lrIndex")) (EVar "cacheCtx")) (EFieldAccess (EVar "run") "lrDisable")) (EFieldAccess (EVar "run") "lrOnly")) (EVar "wantSummaries")) (EVar "target")) (EVar "src"))) (DoExpr (EMatch (EVar "found") (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "target")) (EVar "d"))))) (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "target")) (EVar "src")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EListLit))))) (arm (PCon "Ok" (PVar "entry")) () (EApp (EApp (EApp (EApp (EVar "lintOneFileRender") (EVar "run")) (EVar "target")) (EVar "src")) (EVar "entry")))))))))
(DTypeSig false "lintOneFileRender" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LintEntry") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LintEntry")))))))))
(DFunDef false "lintOneFileRender" ((PVar "run") (PVar "target") (PVar "src") (PVar "entry")) (EBlock (DoLet false false (PVar "findings") (EApp (EApp (EApp (EVar "applyBaselineFindings") (EVar "run")) (EVar "target")) (EApp (EApp (EVar "reportedFindings") (EVar "run")) (EVar "entry")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "printFindings") (EFieldAccess (EVar "run") "lrMulti")) (EVar "target")) (EVar "src")) (EVar "findings"))) (DoExpr (ETuple (EApp (EApp (EVar "anyList") (EVar "isFindingError")) (EVar "findings")) (EListLit (EVar "entry"))))))
(DTypeSig true "reportedFindings" (TyFun (TyCon "LintRun") (TyFun (TyCon "LintEntry") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "reportedFindings" ((PVar "run") (PVar "entry")) (EBinOp "|>" (EApp (EApp (EVar "applySuppressionsDirs") (EFieldAccess (EVar "entry") "directives")) (EApp (EVar "entryFindings") (EVar "entry"))) (EApp (EApp (EApp (EVar "applyFindingFilters") (EFieldAccess (EVar "run") "lrDisable")) (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDeny"))))
(DTypeSig true "printFindings" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "printFindings" (PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "printFindings" ((PVar "withHeader") (PVar "target") (PVar "src") (PVar "findings")) (EBlock (DoLet false false (PVar "srcLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (DoExpr (EIf (EVar "withHeader") (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":")))) (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "srcLines")) (EVar "target")) (EApp (EVar "findingToDiag") (EVar "f"))))) (EVar "findings")))))))
(DTypeSig true "entryOfFile" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "LintEntry")))))))))))
(DFunDef false "entryOfFile" ((PVar "idx") (PCon "None") (PVar "disableNames") (PVar "onlyNames") (PVar "wantSummaries") (PVar "target") (PVar "src")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "decls") (PVar "pos"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "uncachedEntryOf") (EVar "idx")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "wantSummaries")) (EVar "target")) (EVar "src")) (EVar "decls")) (EVar "pos")))) (EApp (EVar "lintParseSource") (EVar "src"))))
(DFunDef false "entryOfFile" ((PVar "idx") (PCon "Some" (PTuple (PVar "cacheDir") (PVar "stamp"))) PWild PWild PWild (PVar "target") (PVar "src")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cachedEntryOf") (EVar "allRules")) (EVar "indexKeyFor")) (EVar "idx")) (EVar "cacheDir")) (EVar "stamp")) (EVar "target")) (EVar "src")))
(DTypeSig true "cachedEntryOf" (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyCon "StdlibIndex") (TyCon "String"))) (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "LintEntry")))))))))))
(DFunDef false "cachedEntryOf" () (EApp (EVar "cachedEntryWith") (EVar "recordingStdlibIndex")))
(DTypeSig true "cachedEntryWith" (TyFun (TyFun (TyCon "StdlibIndex") (TyCon "StdlibIndex")) (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyCon "StdlibIndex") (TyCon "String"))) (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "LintEntry"))))))))))))
(DFunDef false "cachedEntryWith" ((PVar "view") (PVar "roster") (PVar "keyOf") (PVar "idx") (PVar "cacheDir") (PVar "stamp") (PVar "target") (PVar "src")) (EBlock (DoLet false false (PVar "hash") (EApp (EApp (EApp (EVar "shardKeyOf") (EApp (EVar "underStdlibDir") (EVar "target"))) (EApp (EVar "testSiblingSource") (EVar "target"))) (EVar "src"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "keyOf") (EVar "roster")) (EVar "idx"))) (DoLet false false (PVar "loaded") (EApp (EApp (EApp (EApp (EVar "localAnswersChecked") (EVar "idx")) (EVar "key")) (EVar "target")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "loadEntry") (EVar "cacheDir")) (EVar "stamp")) (EVar "key")) (EApp (EVar "indexAnswersHold") (EVar "idx"))) (EVar "target")) (EVar "hash")))) (DoExpr (EMatch (EVar "loaded") (arm (PCon "ShardHit" (PVar "hit")) () (EApp (EVar "Ok") (EVar "hit"))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "decls") (PVar "pos"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cachedEntryFrom") (EVar "roster")) (EVar "key")) (EApp (EVar "view") (EVar "idx"))) (EVar "loaded")) (EVar "target")) (EVar "src")) (EVar "hash")) (EVar "decls")) (EVar "pos")))) (EApp (EVar "lintParseSource") (EVar "src"))))))))
(DTypeSig false "localAnswersChecked" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ShardLoad") (TyEffect ("IO") None (TyCon "ShardLoad")))))))
(DFunDef false "localAnswersChecked" ((PVar "idx") (PVar "key") (PVar "target") (PCon "ShardHit" (PVar "hit"))) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "filterList") (EVar "isLocalAnswer")) (EFieldAccess (EVar "hit") "indexAnswers"))) (DoLet false false (PVar "states") (EApp (EApp (EVar "localModStates") (EVar "target")) (EApp (EApp (EVar "flatMap") (EVar "localModOf")) (EVar "asked")))) (DoExpr (EIf (EApp (EApp (EVar "stdlibAnswersHold") (EApp (EApp (EVar "withStdlibLocalMods") (EVar "states")) (EVar "idx"))) (EVar "asked")) (EApp (EVar "ShardHit") (EVar "hit")) (EApp (EApp (EVar "staleShard") (EVar "key")) (EVar "hit"))))))
(DFunDef false "localAnswersChecked" (PWild PWild PWild (PVar "other")) (EVar "other"))
(DTypeSig false "indexAnswersHold" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "Answer")) (TyCon "Bool"))))
(DFunDef false "indexAnswersHold" ((PVar "idx") (PVar "answers")) (EApp (EApp (EVar "stdlibAnswersHold") (EVar "idx")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isLocalAnswer") (EVar "a"))))) (EVar "answers"))))
(DTypeSig false "isLocalAnswer" (TyFun (TyCon "Answer") (TyCon "Bool")))
(DFunDef false "isLocalAnswer" ((PVar "a")) (EApp (EVar "isSome") (EApp (EVar "localModOfQuestion") (EFieldAccess (EVar "a") "ansQuestion"))))
(DTypeSig false "localModOf" (TyFun (TyCon "Answer") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localModOf" ((PVar "a")) (EMatch (EApp (EVar "localModOfQuestion") (EFieldAccess (EVar "a") "ansQuestion")) (arm (PCon "Some" (PVar "modId")) () (EListLit (EVar "modId"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "uncachedEntryOf" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyEffect ("IO") None (TyCon "LintEntry")))))))))))
(DFunDef false "uncachedEntryOf" ((PVar "idx") (PVar "disableNames") (PVar "onlyNames") (PVar "wantSummaries") (PVar "target") (PVar "src") (PVar "decls") (PVar "pos")) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EApp (EApp (EVar "mkFileFactsAt") (EVar "target")) (EVar "src")) (EVar "decls")) (EVar "pos"))) (DoLet false false (PVar "rules") (EApp (EApp (EVar "selectRules") (EVar "onlyNames")) (EVar "disableNames"))) (DoExpr (ERecordCreate "LintEntry" ((fa "path" (EVar "target")) (fa "contentHash" (ELit (LString ""))) (fa "freeFindings" (EApp (EApp (EApp (EVar "lintProgramRanked") (EVar "idx")) (EApp (EVar "indexed") (EVar "rules"))) (EApp (EApp (EApp (EApp (EVar "LintedFile") (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls")))) (fa "indexFindings" (EListLit)) (fa "indexKey" (ELit (LString ""))) (fa "indexAnswers" (EListLit)) (fa "summaries" (EIf (EVar "wantSummaries") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileSummaries") (EVar "onlyNames")) (EVar "disableNames")) (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls")) (EListLit))) (fa "directives" (EApp (EVar "factDirectives") (EVar "facts"))) (fa "dirty" (EVar "True")))))))
(DTypeSig false "cachedEntryFrom" (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyCon "String") (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "ShardLoad") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyEffect ("IO") None (TyCon "LintEntry"))))))))))))
(DFunDef false "cachedEntryFrom" ((PVar "roster") PWild (PVar "view") (PCon "ShardStale" (PVar "stale")) (PVar "target") (PVar "src") PWild (PVar "decls") (PVar "pos")) (EBlock (DoLet false false (PTuple (PVar "idx") (PVar "facts")) (EApp (EApp (EApp (EApp (EApp (EVar "mkFileFactsIn") (EVar "view")) (EVar "target")) (EVar "src")) (EVar "decls")) (EVar "pos"))) (DoLet false false (PVar "indexed") (EApp (EApp (EApp (EVar "lintProgramRanked") (EVar "idx")) (EApp (EVar "rankedIndexRules") (EVar "roster"))) (EApp (EApp (EApp (EApp (EVar "LintedFile") (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls")))) (DoExpr (ERecordUpdate (EVar "stale") ((fa "indexFindings" (EVar "indexed")) (fa "indexAnswers" (EApp (EVar "stdlibRecorded") (EVar "idx"))) (fa "dirty" (EVar "True")))))))
(DFunDef false "cachedEntryFrom" ((PVar "roster") (PVar "key") (PVar "view") PWild (PVar "target") (PVar "src") (PVar "hash") (PVar "decls") (PVar "pos")) (EBlock (DoLet false false (PTuple (PVar "idx") (PVar "facts")) (EApp (EApp (EApp (EApp (EApp (EVar "mkFileFactsIn") (EVar "view")) (EVar "target")) (EVar "src")) (EVar "decls")) (EVar "pos"))) (DoLet false false (PVar "all") (EApp (EApp (EApp (EVar "lintProgramRanked") (EVar "idx")) (EApp (EVar "indexed") (EVar "roster"))) (EApp (EApp (EApp (EApp (EVar "LintedFile") (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls")))) (DoLet false false (PTuple (PVar "free") (PVar "indexed")) (EApp (EApp (EVar "splitByIndex") (EVar "roster")) (EVar "all"))) (DoExpr (ERecordCreate "LintEntry" ((fa "path" (EVar "target")) (fa "contentHash" (EVar "hash")) (fa "freeFindings" (EVar "free")) (fa "indexFindings" (EVar "indexed")) (fa "indexKey" (EVar "key")) (fa "indexAnswers" (EApp (EVar "stdlibRecorded") (EVar "idx"))) (fa "summaries" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileSummaries") (EListLit)) (EListLit)) (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls"))) (fa "directives" (EApp (EVar "factDirectives") (EVar "facts"))) (fa "dirty" (EVar "True")))))))
(DTypeSig false "lintOneFileFix" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "lintOneFileFix" ((PVar "idx") (PVar "unsafeMode") (PVar "onlyNames") (PVar "disableNames") (PVar "target")) (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "lint"))) (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "limit") (EIf (EVar "unsafeMode") (EVar "Unsafe") (EVar "Safe"))) (DoLet false false (PVar "place") (EApp (EApp (EVar "fixPlaceOf") (EVar "target")) (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fixSource") (EVar "idx")) (EVar "limit")) (EVar "onlyNames")) (EVar "disableNames")) (EVar "place")) (EVar "target")) (EVar "src")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "run")) () (EIf (EApp (EApp (EApp (EVar "writeFixed") (EVar "target")) (EVar "src")) (EVar "run")) (EVar "True") (EBlock (DoLet false false (PVar "fixed") (EApp (EVar "fst") (EApp (EVar "runParts") (EVar "run")))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fixLeftovers") (EVar "idx")) (EVar "onlyNames")) (EVar "disableNames")) (EVar "place")) (EVar "target")) (EVar "fixed"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "leftoversText") (EVar "unsafeMode")) (EVar "target")) (EVar "left")) (arm (PCon "Some" (PVar "line")) () (EApp (EVar "putStrLn") (EVar "line"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EVar "False")))))))))))
(DTypeSig false "leftoversText" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Applicability"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "leftoversText" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "leftoversText" ((PVar "unsafeMode") (PVar "target") (PVar "left")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "left"))) (DoLet false false (PVar "noFix") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "isNone")) (EVar "left")))) (DoLet false false (PVar "unsafe") (EIf (EVar "unsafeMode") (ELit (LInt 0)) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "Some") (EVar "Unsafe"))))) (EVar "left"))))) (DoLet false false (PVar "byHand") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "Some") (EVar "Suggest"))))) (EVar "left")))) (DoLet false false (PVar "parts") (EApp (EApp (EVar "filterMap") (EVar "identity")) (EListLit (EApp (EApp (EApp (EVar "countPart") (EVar "noFix")) (ELit (LString "has no automatic fix"))) (ELit (LString "have no automatic fix"))) (EApp (EApp (EApp (EVar "countPart") (EVar "unsafe")) (ELit (LString "needs `--unsafe-fixes`"))) (ELit (LString "need `--unsafe-fixes`"))) (EApp (EApp (EApp (EVar "countPart") (EVar "byHand")) (ELit (LString "has a fix to apply by hand"))) (ELit (LString "have a fix to apply by hand"))) (EApp (EApp (EApp (EVar "countPart") (EBinOp "-" (EBinOp "-" (EBinOp "-" (EVar "total") (EVar "noFix")) (EVar "unsafe")) (EVar "byHand"))) (ELit (LString "has a fix this run could not apply"))) (ELit (LString "have a fix this run could not apply")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " finding(s) left in "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "parts")))) (ELit (LString "; `medaka lint` lists them")))))))
(DTypeSig false "countPart" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "countPart" ((PVar "n") (PVar "one") (PVar "many")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "None") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "")))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "many"))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "writeFixed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "FixRun") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "writeFixed" ((PVar "target") (PVar "src") (PVar "run")) (EBlock (DoLet false false (PTuple (PVar "newSrc") (PVar "n")) (EApp (EVar "runParts") (EVar "run"))) (DoLet false false (PVar "failed") (EApp (EApp (EApp (EApp (EVar "writeFixedSource") (EVar "target")) (EVar "src")) (EVar "newSrc")) (EVar "n"))) (DoExpr (EMatch (EVar "run") (arm (PCon "Capped" PWild PWild) () (EIf (EVar "failed") (EVar "True") (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": stopped after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fixPassLimit")))) (ELit (LString " passes; run again"))))) (DoExpr (EVar "True"))))) (arm (PCon "Settled" PWild PWild) () (EVar "failed"))))))
(DTypeSig false "writeFixedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "writeFixedSource" ((PVar "target") (PVar "src") (PVar "newSrc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EVar "newSrc") (EVar "src"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "fixed 0 finding(s) in ")) (EVar "target")))) (DoExpr (EVar "False"))) (EMatch (EApp (EVar "pinnedRefusal") (EVar "target")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "target")) (EVar "src")) (EVar "newSrc")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "target")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EVar "True")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "fixed ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " finding(s) in "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ""))))) (DoExpr (EVar "False")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "listLen" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false) (mem "take" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "Positions" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false) (mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "manifestLintInternal" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false) (mem "readVerbTarget" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "diagIsError" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppSeverity" false) (mem "ppDiagCliLines" false) (mem "ppDiagCliSrc" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "collectMdkFiles" false) (mem "expandLintTarget" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Applicability" true) (mem "Category" true) (mem "ProjectRule" true) (mem "StdlibIndexError" true) (mem "Directive" false) (mem "Finding" false) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" true) (mem "RuleMeta" true) (mem "Scope" true) (mem "Summary" false) (mem "applicabilityText" false) (mem "maxApplicability" false) (mem "ruleMetaName" false) (mem "allProjectRules" false) (mem "StdlibIndex" false) (mem "allRules" false) (mem "applyFindingDeny" false) (mem "applyFindingFilters" false) (mem "applySuppressionsDirs" false) (mem "applySuppressionsMulti" false) (mem "applySuppressionsMultiDirs" false) (mem "factDirectives" false) (mem "fileSummaries" false) (mem "findingToDiag" false) (mem "fixLeftovers" false) (mem "fixPassLimit" false) (mem "fixSource" false) (mem "FixRun" true) (mem "runParts" false) (mem "isFindingError" false) (mem "LintedSource" true) (mem "lintFileDiagTripleParsed" false) (mem "lintParseSource" false) (mem "LintedFile" true) (mem "lintProgramRanked" false) (mem "indexKeyFor" false) (mem "rankedIndexRules" false) (mem "splitByIndex" false) (mem "mkFileFacts" false) (mem "mkFileFactsAt" false) (mem "withCanonPath" false) (mem "mkFileFactsIn" false) (mem "fixPlaceOf" false) (mem "localModStates" false) (mem "testSiblingSource" false) (mem "projectRuleSelected" false) (mem "selectRules" false) (mem "mergeProjectIntoTriples" false) (mem "runProjectRules" false))))
(DUse false (UseGroup ("tools" "lint_walk") ((mem "lintStdlibDir" false) (mem "underStdlibDir" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "recordingStdlibIndex" false) (mem "withStdlibLocalMods" false) (mem "localModOfQuestion" false) (mem "stdlibRecorded" false) (mem "stdlibAnswersHold" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "Answer" true) (mem "lintCacheOverride" false))))
(DUse false (UseGroup ("tools" "lint_cache") ((mem "LintEntry" true) (mem "ShardLoad" true) (mem "cacheDirOf" false) (mem "entryFindings" false) (mem "loadEntry" false) (mem "ruleSetStamp" false) (mem "shardKeyOf" false) (mem "staleShard" false))))
(DUse false (UseGroup ("tools" "lint_settings") ((mem "LintSettings" true) (mem "settingsFile" false) (mem "settingsKey" false) (mem "settingsOf" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "LintBaseline" false) (mem "LintExempt" false) (mem "applyBaselineToDiags" false) (mem "applyBaselineToFindings" false) (mem "baselineDiagViolations" false) (mem "baselineKeyOf" false) (mem "Overrun" true) (mem "baselineViolationLine" false) (mem "baselineViolations" false) (mem "diagCodeOf" false) (mem "exemptRulesFor" false) (mem "findingRuleOf" false) (mem "promoteDiags" false))))
(DTypeSig true "lintHelpText" (TyCon "String"))
(DFunDef false "lintHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka lint — Lint files/dirs against style rules\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka lint [paths...] [flags]\n")) (ELit (LString "  medaka lint --changed [--since <rev>] [flags]\n")) (ELit (LString "  medaka lint --list-rules [filters] [--json|--markdown]\n")) (ELit (LString "  medaka lint --explain <rule>\n")) (ELit (LString "\n")) (ELit (LString "Lint reads style, not types: a file with an unknown name or a type error can\n")) (ELit (LString "have no finding. `medaka check` checks it.\n")) (ELit (LString "\n")) (ELit (LString "  --fix                 rewrite fixable findings in-place\n")) (ELit (LString "  --unsafe-fixes        with --fix: also apply fixes that may change behavior\n")) (ELit (LString "                       or leave a type to be annotated\n")) (ELit (LString "  --json                emit the {\"files\":[...]} structured-diagnostics\n")) (ELit (LString "                       envelope instead of human text (--fix is ignored)\n")) (ELit (LString "  --cache                reuse per-file results for files whose content is\n")) (ELit (LString "                       unchanged (opt-in, like ESLint's --cache)\n")) (ELit (LString "  --disable=r1,r2,...    suppress findings from the named rules\n")) (ELit (LString "  --only=r1,...          keep only findings from the named rules\n")) (ELit (LString "  --deny=r1,...          promote findings from the named rules to error\n")) (ELit (LString "  --baseline=<file>      error only where a file's per-rule finding count\n")) (ELit (LString "                       exceeds its row in <file> (counts may fall freely)\n")) (ELit (LString "  --write-baseline=<f>   regenerate <f> from this run instead of reporting\n")) (ELit (LString "  --exempt=<file>        drop each listed file's findings of its listed rules\n")) (ELit (LString "                       before --deny and --baseline; every row of <file>\n")) (ELit (LString "                       needs a reason (test/lint_path_exempt.toml)\n")) (ELit (LString "  --changed              lint the .mdk files under this directory that differ\n")) (ELit (LString "                       from the last commit or are untracked, and report only\n")) (ELit (LString "                       the findings the change added; takes no file\n")) (ELit (LString "  --since <rev>          with --changed: the commit to compare with (default:\n")) (ELit (LString "                       HEAD, or the empty tree in a repository that has no\n")) (ELit (LString "                       commit yet)\n")) (ELit (LString "  --list-rules           list every rule with its metadata (--json for the\n")) (ELit (LString "                       machine form, --markdown for docs/ops/LINT-RULES.md,\n")) (ELit (LString "                       --markdown --scope=universal for\n")) (ELit (LString "                       docs/reference/lint-rules.md)\n")) (ELit (LString "  --scope=universal|internal     with --list-rules: keep one scope\n")) (ELit (LString "  --ratchet=gated|baselined      with --list-rules: keep one ratchet\n")) (ELit (LString "  --tier=file|cross              with --list-rules: keep one rule tier\n")) (ELit (LString "  --names                with --list-rules: print only the names, one per line\n")) (ELit (LString "  --explain <rule>       print a rule's summary and documentation\n")) (ELit (LString "  --internal             run the internal-scope rules on every target (they are\n")) (ELit (LString "                       otherwise on only under a manifest with [lint] internal = true)\n")) (ELit (LString "\n")) (ELit (LString "Settings: the nearest medaka-lint.toml at or above a file holds it, with the\n")) (ELit (LString "keys internal (true or false), baseline and exempt (the paths of those flags'\n")) (ELit (LString "files) and outside (paths it leaves alone; `dir/*` is dir's directories), all relative to it. With a baseline,\n")) (ELit (LString "a rule of the `gated` ratchet may not fire at all. A flag replaces its key.\n")) (ELit (LString "\n")) (ELit (LString "Target resolution: explicit file args are linted in order; a single\n")) (ELit (LString "directory arg lints every .mdk under it, recursively (dot-entries skipped);\n")) (ELit (LString "no args finds the medaka.toml project root and lints every .mdk under it.\n")) (ELit (LString "Exit 0 unless a SevError finding exists.\n")))))
(DData Abstract "RuleRow" () ((variant "RuleRow" (ConNamed (field "rrMeta" (TyCon "RuleMeta")) (field "rrTiers" (TyApp (TyCon "List") (TyCon "Tier")))))) ())
(DData Abstract "Tier" () ((variant "TierFile" (ConPos)) (variant "TierCross" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Tier")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TierFile") (PCon "TierFile")) () (EVar "True")) (arm (PTuple (PCon "TierCross") (PCon "TierCross")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "tierText" (TyFun (TyCon "Tier") (TyCon "String")))
(DFunDef false "tierText" ((PCon "TierFile")) (ELit (LString "file")))
(DFunDef false "tierText" ((PCon "TierCross")) (ELit (LString "cross")))
(DTypeSig true "allRuleRows" (TyApp (TyCon "List") (TyCon "RuleRow")))
(DFunDef false "allRuleRows" () (EBlock (DoLet false false (PVar "fileMetas") (EApp (EApp (EMethodRef "map") (EVar "ruleMetaOf")) (EVar "allRules"))) (DoLet false false (PVar "crossMetas") (EApp (EApp (EMethodRef "map") (EVar "crossMetaOf")) (EVar "allProjectRules"))) (DoLet false false (PVar "fileNames") (EApp (EApp (EMethodRef "map") (EVar "ruleMetaName")) (EVar "fileMetas"))) (DoLet false false (PVar "crossNames") (EApp (EApp (EMethodRef "map") (EVar "ruleMetaName")) (EVar "crossMetas"))) (DoLet false false (PVar "crossOnly") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "ruleMetaName") (EVar "m"))) (EVar "fileNames"))))) (EVar "crossMetas"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "mkRow") (EVar "m")) (EApp (EApp (EVar "tiersOf") (EApp (EVar "ruleMetaName") (EVar "m"))) (EVar "crossNames"))))) (EVar "fileMetas")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "mkRow") (EVar "m")) (EListLit (EVar "TierCross"))))) (EVar "crossOnly"))))))
(DTypeSig false "ruleMetaOf" (TyFun (TyCon "Rule") (TyCon "RuleMeta")))
(DFunDef false "ruleMetaOf" ((PVar "r")) (EFieldAccess (EVar "r") "meta"))
(DTypeSig false "crossMetaOf" (TyFun (TyCon "ProjectRule") (TyCon "RuleMeta")))
(DFunDef false "crossMetaOf" ((PVar "r")) (EFieldAccess (EVar "r") "meta"))
(DTypeSig false "mkRow" (TyFun (TyCon "RuleMeta") (TyFun (TyApp (TyCon "List") (TyCon "Tier")) (TyCon "RuleRow"))))
(DFunDef false "mkRow" ((PVar "m") (PVar "tiers")) (ERecordCreate "RuleRow" ((fa "rrMeta" (EVar "m")) (fa "rrTiers" (EVar "tiers")))))
(DTypeSig false "rowName" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "rowName" ((PVar "row")) (EApp (EVar "ruleMetaName") (EFieldAccess (EVar "row") "rrMeta")))
(DTypeSig false "tiersText" (TyFun (TyApp (TyCon "List") (TyCon "Tier")) (TyCon "String")))
(DFunDef false "tiersText" ((PVar "tiers")) (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (EVar "tierText")) (EVar "tiers"))))
(DTypeSig false "tiersOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Tier")))))
(DFunDef false "tiersOf" ((PVar "n") (PVar "crossNames")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "crossNames")) (EListLit (EVar "TierFile") (EVar "TierCross")) (EIf (EVar "otherwise") (EListLit (EVar "TierFile")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "scopeText" (TyFun (TyCon "Scope") (TyCon "String")))
(DFunDef false "scopeText" ((PCon "Universal")) (ELit (LString "universal")))
(DFunDef false "scopeText" ((PCon "Internal")) (ELit (LString "internal")))
(DTypeSig false "ratchetText" (TyFun (TyCon "Ratchet") (TyCon "String")))
(DFunDef false "ratchetText" ((PCon "Gated")) (ELit (LString "gated")))
(DFunDef false "ratchetText" ((PCon "Baselined")) (ELit (LString "baselined")))
(DTypeSig false "categoryText" (TyFun (TyCon "Category") (TyCon "String")))
(DFunDef false "categoryText" ((PCon "Correctness")) (ELit (LString "correctness")))
(DFunDef false "categoryText" ((PCon "Suspicious")) (ELit (LString "suspicious")))
(DFunDef false "categoryText" ((PCon "Perf")) (ELit (LString "perf")))
(DFunDef false "categoryText" ((PCon "Complexity")) (ELit (LString "complexity")))
(DFunDef false "categoryText" ((PCon "Style")) (ELit (LString "style")))
(DTypeSig false "fixabilityText" (TyFun (TyCon "Fixability") (TyCon "String")))
(DFunDef false "fixabilityText" ((PCon "Fixable")) (ELit (LString "fixable")))
(DFunDef false "fixabilityText" ((PCon "FixableSometimesUnsafe")) (ELit (LString "fixable-sometimes-unsafe")))
(DFunDef false "fixabilityText" ((PCon "FixableUnsafe")) (ELit (LString "fixable-unsafe")))
(DFunDef false "fixabilityText" ((PCon "SuggestOnly")) (ELit (LString "suggest-only")))
(DFunDef false "fixabilityText" ((PCon "NotFixable")) (ELit (LString "not-fixable")))
(DTypeSig false "needText" (TyFun (TyCon "Need") (TyCon "String")))
(DFunDef false "needText" ((PCon "NeedsStdlibIndex")) (ELit (LString "stdlib-index")))
(DFunDef false "needText" ((PCon "NeedsProjectIndex")) (ELit (LString "project-index")))
(DFunDef false "needText" ((PCon "NeedsWildIndex")) (ELit (LString "wildcard-index")))
(DFunDef false "needText" ((PCon "NeedsScopes")) (ELit (LString "scopes")))
(DTypeSig true "selectRuleRows" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "RuleRow")))))))
(DFunDef false "selectRuleRows" ((PVar "scope") (PVar "ratchet") (PVar "tier")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkChoice") (ELit (LString "--scope"))) (EApp (EApp (EVar "choicesOf") (EVar "scopeText")) (EListLit (EVar "Universal") (EVar "Internal")))) (EVar "scope"))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkChoice") (ELit (LString "--ratchet"))) (EApp (EApp (EVar "choicesOf") (EVar "ratchetText")) (EListLit (EVar "Gated") (EVar "Baselined")))) (EVar "ratchet"))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkChoice") (ELit (LString "--tier"))) (EApp (EApp (EVar "choicesOf") (EVar "tierText")) (EListLit (EVar "TierFile") (EVar "TierCross")))) (EVar "tier"))) (ELam ((PVar "t")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "filter") (EApp (EApp (EApp (EVar "rowMatches") (EVar "s")) (EVar "r")) (EVar "t"))) (EVar "allRuleRows"))))))))))
(DTypeSig false "choicesOf" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "choicesOf" ((PVar "render") (PVar "values")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EApp (EVar "render") (EVar "v")) (EVar "v")))) (EVar "values")))
(DTypeSig false "checkChoice" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "checkChoice" (PWild PWild (PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "checkChoice" ((PVar "flagName") (PVar "choices") (PCon "Some" (PVar "v"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "choices")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "value")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "flagName"))) (ELit (LString " must be one of "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "choices"))))) (ELit (LString ", got `"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "`")))))))
(DTypeSig false "rowMatches" (TyFun (TyApp (TyCon "Option") (TyCon "Scope")) (TyFun (TyApp (TyCon "Option") (TyCon "Ratchet")) (TyFun (TyApp (TyCon "Option") (TyCon "Tier")) (TyFun (TyCon "RuleRow") (TyCon "Bool"))))))
(DFunDef false "rowMatches" ((PVar "s") (PVar "r") (PVar "t") (PVar "row")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "optMatches") (EVar "s")) (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "scope")) (EApp (EApp (EDictApp "optMatches") (EVar "r")) (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "ratchet"))) (EMatch (EVar "t") (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EDictApp "elem") (EVar "v")) (EFieldAccess (EVar "row") "rrTiers"))))))
(DTypeSig false "optMatches" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Bool")))))
(DFunDef false "optMatches" ((PCon "None") PWild) (EVar "True"))
(DFunDef false "optMatches" ((PCon "Some" (PVar "v")) (PVar "actual")) (EBinOp "==" (EVar "v") (EVar "actual")))
(DTypeSig true "renderRuleRowsNames" (TyFun (TyApp (TyCon "List") (TyCon "RuleRow")) (TyCon "String")))
(DFunDef false "renderRuleRowsNames" ((PVar "rows")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "rowName")) (EVar "rows"))) (ELit (LString "\n"))))
(DTypeSig true "renderRuleRowsText" (TyFun (TyApp (TyCon "List") (TyCon "RuleRow")) (TyCon "String")))
(DFunDef false "renderRuleRowsText" ((PVar "rows")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "ruleRowLine")) (EVar "rows"))) (ELit (LString "\n"))))
(DTypeSig false "ruleRowLine" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "ruleRowLine" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EFieldAccess (EVar "m") "name") (EApp (EVar "scopeText") (EFieldAccess (EVar "m") "scope")) (EApp (EVar "categoryText") (EFieldAccess (EVar "m") "category")) (EApp (EVar "ratchetText") (EFieldAccess (EVar "m") "ratchet")) (EApp (EVar "fixabilityText") (EFieldAccess (EVar "m") "fixability")) (EApp (EVar "tiersText") (EFieldAccess (EVar "row") "rrTiers")) (EFieldAccess (EVar "m") "summary"))))))
(DTypeSig true "renderRuleRowsJson" (TyFun (TyApp (TyCon "List") (TyCon "RuleRow")) (TyCon "String")))
(DFunDef false "renderRuleRowsJson" ((PVar "rows")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "rules")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "ruleRowJson")) (EVar "rows"))))))) (ELit (LString "\n"))))
(DTypeSig false "ruleRowJson" (TyFun (TyCon "RuleRow") (TyCon "Json")))
(DFunDef false "ruleRowJson" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "m") "name"))) (ETuple (ELit (LString "summary")) (EApp (EVar "JString") (EFieldAccess (EVar "m") "summary"))) (ETuple (ELit (LString "doc")) (EApp (EVar "JString") (EFieldAccess (EVar "m") "doc"))) (ETuple (ELit (LString "category")) (EApp (EVar "JString") (EApp (EVar "categoryText") (EFieldAccess (EVar "m") "category")))) (ETuple (ELit (LString "scope")) (EApp (EVar "JString") (EApp (EVar "scopeText") (EFieldAccess (EVar "m") "scope")))) (ETuple (ELit (LString "ratchet")) (EApp (EVar "JString") (EApp (EVar "ratchetText") (EFieldAccess (EVar "m") "ratchet")))) (ETuple (ELit (LString "severity")) (EApp (EVar "JString") (EApp (EVar "ppSeverity") (EFieldAccess (EVar "m") "defaultSeverity")))) (ETuple (ELit (LString "fixability")) (EApp (EVar "JString") (EApp (EVar "fixabilityText") (EFieldAccess (EVar "m") "fixability")))) (ETuple (ELit (LString "maxApplicability")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EVar "JString") (EApp (EVar "applicabilityText") (EVar "a"))))) (EApp (EVar "maxApplicability") (EFieldAccess (EVar "m") "fixability"))))) (ETuple (ELit (LString "needs")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "JString") (EApp (EVar "needText") (EVar "n"))))) (EFieldAccess (EVar "m") "needs")))) (ETuple (ELit (LString "tiers")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EVar "JString") (EApp (EVar "tierText") (EVar "t"))))) (EFieldAccess (EVar "row") "rrTiers")))))))))
(DTypeSig true "explainRule" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "explainRule" ((PVar "q")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "rowName") (EVar "row")) (EVar "q")))) (EVar "allRuleRows")) (arm (PCons (PVar "row") PWild) () (EApp (EVar "Ok") (EApp (EVar "explainText") (EVar "row")))) (arm (PList) () (EBlock (DoLet false false (PVar "near") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EApp (EVar "Str.contains") (EVar "q")) (EApp (EVar "rowName") (EVar "row"))))) (EVar "allRuleRows"))) (DoExpr (EMatch (EVar "near") (arm (PCons (PVar "row") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown rule `")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "` (did you mean `"))) (EApp (EVar "$core.display") (EApp (EVar "rowName") (EVar "row")))) (ELit (LString "`?)"))))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown rule `")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "` (see `medaka lint --list-rules`)")))))))))))
(DTypeSig false "explainText" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "explainText" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EApp (EVar "joinNl") (EListLit (EFieldAccess (EVar "m") "name") (ELit (LString "")) (EFieldAccess (EVar "m") "summary") (ELit (LString "")) (EFieldAccess (EVar "m") "doc") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "scope: ")) (EApp (EVar "$core.display") (EApp (EVar "scopeText") (EFieldAccess (EVar "m") "scope")))) (ELit (LString "  category: "))) (EApp (EVar "$core.display") (EApp (EVar "categoryText") (EFieldAccess (EVar "m") "category")))) (ELit (LString "  ratchet: "))) (EApp (EVar "$core.display") (EApp (EVar "ratchetText") (EFieldAccess (EVar "m") "ratchet")))) (ELit (LString "  fixability: "))) (EApp (EVar "$core.display") (EApp (EVar "fixabilityText") (EFieldAccess (EVar "m") "fixability")))) (ELit (LString "  tiers: "))) (EApp (EVar "$core.display") (EApp (EVar "tiersText") (EFieldAccess (EVar "row") "rrTiers")))) (ELit (LString ""))))))))
(DTypeSig true "rulesPageMarkdown" (TyCon "String"))
(DFunDef false "rulesPageMarkdown" () (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "# Lint rules")) (ELit (LString "")) (ELit (LString "<!-- Generated by `medaka lint --list-rules --markdown`. Do not edit by hand. -->")) (ELit (LString "")) (ELit (LString "Every rule `medaka lint` knows. `universal` rules are meaningful in any Medaka program; `internal` rules enforce this repository's own conventions. `gated` rules must have zero findings across the enforced tree; `baselined` rules may only fall (`docs/ops/CLI-CONFORMANCE.md`, `.githooks/pre-commit`). Per-rule detail: `medaka lint --explain <rule>`.")) (ELit (LString "")) (ELit (LString "| Rule | Scope | Category | Ratchet | Fix | Tiers |")) (ELit (LString "|---|---|---|---|---|---|"))) (EApp (EApp (EMethodRef "map") (EVar "rulesPageTableRow")) (EVar "allRuleRows"))) (EApp (EApp (EDictApp "flatMap") (EVar "rulesPageSection")) (EVar "allRuleRows")))) (ELit (LString "\n"))))
(DTypeSig false "rulesPageTableRow" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "rulesPageTableRow" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "| [`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString "`](#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString ") | "))) (EApp (EVar "$core.display") (EApp (EVar "scopeText") (EFieldAccess (EVar "m") "scope")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "categoryText") (EFieldAccess (EVar "m") "category")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "ratchetText") (EFieldAccess (EVar "m") "ratchet")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "fixabilityText") (EFieldAccess (EVar "m") "fixability")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "tierText")) (EFieldAccess (EVar "row") "rrTiers"))))) (ELit (LString " |"))))))
(DTypeSig false "rulesPageSection" (TyFun (TyCon "RuleRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rulesPageSection" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EBinOp "++" (EListLit (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "## ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString ""))) (ELit (LString "")) (EFieldAccess (EVar "m") "summary") (ELit (LString ""))) (EApp (EVar "docBody") (EFieldAccess (EVar "m") "doc"))))))
(DTypeSig true "rulesReferenceMarkdown" (TyCon "String"))
(DFunDef false "rulesReferenceMarkdown" () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "scope") (EVar "Universal")))) (EVar "allRuleRows"))) (DoExpr (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "# Lint Rules")) (ELit (LString "")) (ELit (LString "<!-- Generated by `medaka lint --list-rules --scope=universal --markdown`. Do not edit by hand. -->")) (ELit (LString "<!-- description: Every rule `medaka lint` applies to a Medaka program, with an example of what it reports. -->")) (ELit (LString "")) (ELit (LString "`medaka lint` reports code that is correct but could be clearer, shorter or faster, and some code that is probably a mistake. It takes files or directories, and with no argument it reads the whole project:")) (ELit (LString "")) (ELit (LString "```sh")) (ELit (LString "medaka lint")) (ELit (LString "medaka lint src/main.mdk")) (ELit (LString "```")) (ELit (LString "")) (ELit (LString "Each finding starts with the name of its rule:")) (ELit (LString "")) (ELit (LString "```text")) (ELit (LString "warning: main.mdk:1:4: [rule-not-eq] negated equality. Rewrite as '1 /= 2'")) (ELit (LString "```")) (ELit (LString "")) (ELit (LString "To keep one piece of code as it is, put `-- lint-disable-next-line rule-not-eq` on the line above it. Add the reason at the end of that line, such as `-- never more than ten items`. `--disable=rule-not-eq` turns a rule off for one run, and `--only=rule-not-eq` runs it alone.")) (ELit (LString "")) (ELit (LString "`medaka lint --fix` rewrites what it can. The last column of the table says what it does for each rule:")) (ELit (LString "")) (ELit (LString "- *yes*: the command makes the change.")) (ELit (LString "- *unsafe*: the change can make the program behave differently, so the command makes it only with `--unsafe-fixes`. Read the result before you keep it.")) (ELit (LString "- *yes, sometimes unsafe*: in some places the old code was the only thing that told the compiler a type. `if x then True else False` says that `x` is a `Bool`, and `x` alone does not. There the change needs `--unsafe-fixes` too. Giving the function a type signature makes it safe.")) (ELit (LString "- *no*: you make the change yourself.")) (ELit (LString "")) (ELit (LString "Code of the kind *correctness* is wrong whenever it runs, and code of the kind *suspicious* is probably a mistake.")) (ELit (LString "")) (ELit (LString "| Rule | Kind | Fix |")) (ELit (LString "|---|---|---|"))) (EApp (EApp (EMethodRef "map") (EVar "referenceTableRow")) (EVar "rows"))) (EApp (EApp (EDictApp "flatMap") (EVar "referenceSection")) (EVar "rows")))) (ELit (LString "\n"))))))
(DTypeSig false "referenceTableRow" (TyFun (TyCon "RuleRow") (TyCon "String")))
(DFunDef false "referenceTableRow" ((PVar "row")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "row") "rrMeta")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "| [`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString "`](#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString ") | "))) (EApp (EVar "$core.display") (EApp (EVar "referenceKind") (EFieldAccess (EVar "m") "category")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "referenceFix") (EFieldAccess (EVar "m") "fixability")))) (ELit (LString " |"))))))
(DTypeSig false "referenceSection" (TyFun (TyCon "RuleRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "referenceSection" ((PVar "row")) (EBinOp "++" (EListLit (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "## `")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "name"))) (ELit (LString "`"))) (ELit (LString ""))) (EApp (EVar "referenceBody") (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "doc"))))
(DTypeSig false "referenceKind" (TyFun (TyCon "Category") (TyCon "String")))
(DFunDef false "referenceKind" ((PCon "Perf")) (ELit (LString "performance")))
(DFunDef false "referenceKind" ((PVar "other")) (EApp (EVar "categoryText") (EVar "other")))
(DTypeSig false "referenceFix" (TyFun (TyCon "Fixability") (TyCon "String")))
(DFunDef false "referenceFix" ((PCon "Fixable")) (ELit (LString "yes")))
(DFunDef false "referenceFix" ((PCon "FixableSometimesUnsafe")) (ELit (LString "yes, sometimes unsafe")))
(DFunDef false "referenceFix" ((PCon "FixableUnsafe")) (ELit (LString "unsafe")))
(DFunDef false "referenceFix" ((PCon "SuggestOnly")) (ELit (LString "no")))
(DFunDef false "referenceFix" ((PCon "NotFixable")) (ELit (LString "no")))
(DTypeSig false "referenceBody" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "referenceBody" ((PVar "doc")) (EMatch (EApp (EApp (EVar "Str.splitOnce") (ELit (LString "\n\nBefore:\n"))) (EVar "doc")) (arm (PCon "None") () (EListLit (EVar "doc"))) (arm (PCon "Some" (PTuple (PVar "prose") (PVar "example"))) () (EBlock (DoLet false false (PTuple (PVar "before") (PVar "after")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "example") (ELit (LString "")))) (EApp (EApp (EVar "Str.splitOnce") (ELit (LString "\nAfter:\n"))) (EVar "example")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "prose") (ELit (LString "")) (ELit (LString "Before:")) (ELit (LString ""))) (EApp (EVar "programBlock") (EVar "before"))) (EListLit (ELit (LString "")) (ELit (LString "After:")) (ELit (LString "")))) (EApp (EVar "programBlock") (EVar "after"))))))))
(DTypeSig false "programBlock" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "programBlock" ((PVar "program")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "```medaka"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EApp (EApp (EVar "optionOr") (EVar "l")) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "  "))) (EVar "l"))))) (EApp (EVar "Str.lines") (EVar "program")))) (EListLit (ELit (LString "```")))))
(DTypeSig false "docBody" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "docBody" ((PVar "doc")) (EMatch (EApp (EApp (EVar "Str.indexOf") (ELit (LString "\n\nBefore:"))) (EVar "doc")) (arm (PCon "None") () (EListLit (EVar "doc"))) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "Str.take") (EVar "i")) (EVar "doc")) (ELit (LString "")) (ELit (LString "```"))) (EApp (EVar "Str.lines") (EApp (EApp (EVar "Str.drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "doc")))) (EListLit (ELit (LString "```")))))))
(DTypeSig true "lintCacheCtx" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "lintCacheCtx" ((PCon "False") PWild) (EVar "None"))
(DFunDef false "lintCacheCtx" ((PCon "True") (PCon "True")) (EVar "None"))
(DFunDef false "lintCacheCtx" ((PCon "True") (PCon "False")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "canonicalOrSelf") (ELit (LString "."))))) (DoLet false false (PVar "binStamp") (EApp (EVar "ruleSetStamp") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "binStamp") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "cacheDirOf") (EApp (EVar "lintCacheOverride") (ELit LUnit))) (EVar "root")) (EVar "binStamp")))))))
(DTypeSig true "runLintJsonCmd" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runLintJsonCmd" ((PVar "run") (PVar "refused") (PVar "files")) (EBlock (DoLet false false (PVar "quads") (EApp (EApp (EVar "lintFilesToDiagQuads") (EVar "run")) (EVar "files"))) (DoLet false false (PVar "cross") (EApp (EApp (EVar "projectJsonFindings") (EVar "run")) (EVar "quads"))) (DoLet false false (PVar "merged") (EBinOp "++" (EVar "refused") (EApp (EApp (EVar "mergeProjectIntoTriples") (EVar "cross")) (EApp (EApp (EMethodRef "map") (EVar "dropQuadParse")) (EVar "quads"))))) (DoExpr (EApp (EVar "putStr") (EApp (EVar "cjAllToJson") (EVar "merged")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "cjLintTripleHasErr")) (EVar "merged")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))
(DTypeSig true "faultEntry" (TyFun (TyCon "StdlibIndexError") (TyCon "FileDiags")))
(DFunDef false "faultEntry" ((PVar "fault")) (ERecordCreate "FileDiags" ((fa "path" (EFieldAccess (EVar "fault") "path")) (fa "source" (EFieldAccess (EVar "fault") "source")) (fa "diags" (EListLit (EFieldAccess (EVar "fault") "diagnostic"))))))
(DTypeSig true "namedPaths" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "namedPaths" ((PVar "paths")) (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "listLen") (EVar "paths")) (EVar "mostNamed"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))))
(DTypeSig false "mostNamed" (TyCon "Int"))
(DFunDef false "mostNamed" () (ELit (LInt 5)))
(DTypeSig true "projectJsonFindings" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "LintedSource")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "projectJsonFindings" ((PVar "run") (PVar "quads")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "activeProjectFindings") (EVar "run")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "quadSummaries") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable"))) (EVar "quads"))) (EApp (EVar "applySuppressionsMulti") (EApp (EApp (EMethodRef "map") (EVar "quadToSrc")) (EVar "quads")))) (EApp (EVar "applyFindingDeny") (EFieldAccess (EVar "run") "lrDeny"))))
(DTypeSig false "activeProjectFindings" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "activeProjectFindings" ((PVar "run") (PVar "summaries")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "runProjectRules") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable")) (EFieldAccess (EVar "run") "lrIndex")) (EVar "summaries")) (EApp (EApp (EVar "dropInactiveInternalProject") (EVar "allProjectRules")) (EFieldAccess (EVar "run") "lrInternal"))) (EApp (EVar "dropExemptFindings") (EVar "run"))))
(DTypeSig false "quadSummaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LintedSource") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary")))))))))
(DFunDef false "quadSummaries" ((PVar "only") (PVar "disable") (PRec "LintedSource" ((rf "path" None) (rf "source" None) (rf "positions" None) (rf "decls" None)) true)) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "withCanonPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (EApp (EApp (EApp (EVar "mkFileFacts") (EVar "source")) (EVar "decls")) (EVar "positions")))) (DoExpr (ETuple (EVar "path") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileSummaries") (EVar "only")) (EVar "disable")) (EVar "path")) (EVar "facts")) (EVar "positions")) (EVar "decls"))))))
(DTypeSig false "quadToSrc" (TyFun (TyCon "LintedSource") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "quadToSrc" ((PVar "file")) (ETuple (EFieldAccess (EVar "file") "path") (EFieldAccess (EVar "file") "source")))
(DTypeSig true "dropQuadParse" (TyFun (TyCon "LintedSource") (TyCon "FileDiags")))
(DFunDef false "dropQuadParse" ((PVar "file")) (ERecordCreate "FileDiags" ((fa "path" (EFieldAccess (EVar "file") "path")) (fa "source" (EFieldAccess (EVar "file") "source")) (fa "diags" (EFieldAccess (EVar "file") "diags")))))
(DTypeSig true "lintFilesToDiagQuads" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "LintedSource"))))))
(DFunDef false "lintFilesToDiagQuads" ((PVar "run")) (EApp (EMethodRef "map") (EApp (EVar "fileDiagQuad") (EVar "run"))))
(DTypeSig false "fileDiagQuad" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "LintedSource")))))
(DFunDef false "fileDiagQuad" ((PVar "run") (PVar "file")) (EBlock (DoLet false false (PVar "disable") (EBinOp "++" (EFieldAccess (EVar "run") "lrDisable") (EApp (EApp (EVar "fileDisabledFor") (EVar "run")) (EVar "file")))) (DoExpr (EApp (EApp (EVar "applyBaselineQuad") (EVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "lintFileDiagTripleParsed") (EFieldAccess (EVar "run") "lrIndex")) (EVar "disable")) (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDeny")) (EVar "file"))))))
(DTypeSig false "applyBaselineQuad" (TyFun (TyCon "LintRun") (TyFun (TyCon "LintedSource") (TyEffect ("IO") None (TyCon "LintedSource")))))
(DFunDef false "applyBaselineQuad" ((PVar "run") (PVar "file")) (EMatch (EApp (EApp (EVar "ratchetOf") (EVar "run")) (EFieldAccess (EVar "file") "path")) (arm (PCon "None") () (EVar "file")) (arm (PCon "Some" (PRec "FileRatchet" ((rf "key" None) (rf "rows" None) (rf "gated" None)) false)) () (EBlock (DoExpr (EApp (EApp (EVar "reportBaselineViolations") (EVar "key")) (EApp (EApp (EVar "countedBy") (EVar "gated")) (EApp (EApp (EApp (EVar "baselineDiagViolations") (EVar "rows")) (EVar "key")) (EFieldAccess (EVar "file") "diags"))))) (DoExpr (ERecordUpdate (EVar "file") ((fa "diags" (EApp (EApp (EVar "promoteDiags") (EVar "gated")) (EApp (EApp (EApp (EVar "applyBaselineToDiags") (EVar "rows")) (EVar "key")) (EFieldAccess (EVar "file") "diags")))))))))))
(DTypeSig true "lintFilesToDiagTriples" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags"))))))
(DFunDef false "lintFilesToDiagTriples" ((PVar "run")) (EApp (EMethodRef "map") (ELam ((PVar "file")) (EApp (EVar "dropQuadParse") (EApp (EApp (EVar "fileDiagQuad") (EVar "run")) (EVar "file"))))))
(DTypeSig false "cjLintTripleHasErr" (TyFun (TyCon "FileDiags") (TyCon "Bool")))
(DFunDef false "cjLintTripleHasErr" ((PVar "file")) (EApp (EApp (EVar "anyList") (EVar "diagIsError")) (EFieldAccess (EVar "file") "diags")))
(DTypeSig false "applyBaselineFindings" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "applyBaselineFindings" (PWild PWild (PList)) (EListLit))
(DFunDef false "applyBaselineFindings" ((PVar "run") (PVar "target") (PVar "findings")) (EBlock (DoLet false false (PTuple (PVar "promoted") (PVar "overruns")) (EApp (EApp (EApp (EVar "ratcheted") (EVar "run")) (EVar "target")) (EVar "findings"))) (DoExpr (EApp (EApp (EVar "reportBaselineViolations") (EFieldAccess (EVar "overruns") "key")) (EFieldAccess (EVar "overruns") "found"))) (DoExpr (EVar "promoted"))))
(DData Public "Overruns" () ((variant "Overruns" (ConNamed (field "key" (TyCon "String")) (field "found" (TyApp (TyCon "List") (TyCon "Overrun")))))) ())
(DTypeSig true "ratcheted" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Overruns")))))))
(DFunDef false "ratcheted" ((PVar "run") (PVar "target") (PVar "findings")) (EMatch (EApp (EApp (EVar "ratchetOf") (EVar "run")) (EVar "target")) (arm (PCon "None") () (ETuple (EVar "findings") (ERecordCreate "Overruns" ((fa "key" (EVar "target")) (fa "found" (EListLit)))))) (arm (PCon "Some" (PRec "FileRatchet" ((rf "key" None) (rf "rows" None) (rf "gated" None)) false)) () (ETuple (EApp (EApp (EVar "applyFindingDeny") (EVar "gated")) (EApp (EApp (EApp (EVar "applyBaselineToFindings") (EVar "rows")) (EVar "key")) (EVar "findings"))) (ERecordCreate "Overruns" ((fa "key" (EVar "key")) (fa "found" (EApp (EApp (EVar "countedBy") (EVar "gated")) (EApp (EApp (EApp (EVar "baselineViolations") (EVar "rows")) (EVar "key")) (EApp (EApp (EMethodRef "map") (EVar "findingRuleOf")) (EVar "findings")))))))))))
(DTypeSig false "countedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Overrun")) (TyApp (TyCon "List") (TyCon "Overrun")))))
(DFunDef false "countedBy" ((PVar "gated")) (EApp (EMethodRef "filter") (ELam ((PVar "over")) (ELet false PWild (EAnnot (EVar "over") (TyCon "Overrun")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "over") "rule")) (EVar "gated")))))))
(DData Private "FileRatchet" () ((variant "FileRatchet" (ConNamed (field "key" (TyCon "String")) (field "rows" (TyCon "LintBaseline")) (field "gated" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "ratchetOf" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "FileRatchet"))))))
(DFunDef false "ratchetOf" ((PVar "run") (PVar "target")) (EMatch (EFieldAccess (EVar "run") "lrBaseline") (arm (PCon "NoBaseline") () (EVar "None")) (arm (PCon "GivenBaseline" (PVar "cwd") (PVar "rows")) () (EApp (EVar "Some") (ERecordCreate "FileRatchet" ((fa "key" (EApp (EApp (EVar "baselineKeyOf") (EVar "cwd")) (EVar "target"))) (fa "rows" (EVar "rows")) (fa "gated" (EListLit)))))) (arm (PCon "SettingsBaseline") () (EApp (EApp (EMethodRef "andThen") (EApp (EVar "settingsHolding") (EVar "target"))) (ELam ((PVar "settings")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rows")) (ERecordCreate "FileRatchet" ((fa "key" (EApp (EApp (EVar "settingsKey") (EVar "settings")) (EApp (EVar "canonicalOrSelf") (EVar "target")))) (fa "rows" (EVar "rows")) (fa "gated" (EVar "gatedRuleNames")))))) (EFieldAccess (EVar "settings") "lsBaseline")))))))
(DTypeSig true "holdsGated" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "holdsGated" ((PVar "run") (PVar "target")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "held")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "held") "gated"))))) (EApp (EApp (EVar "ratchetOf") (EVar "run")) (EVar "target"))))
(DTypeSig false "settingsHolding" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LintSettings")))))
(DFunDef false "settingsHolding" ((PVar "target")) (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "settingsOf") (EVar "target"))))
(DTypeSig true "settingsFault" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "settingsFault" () (EApp (EVar "findMap") (ELam ((PVar "target")) (EMatch (EApp (EVar "settingsOf") (EVar "target")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (EVar "why"))) (arm (PCon "Ok" PWild) () (EVar "None"))))))
(DTypeSig true "reportBaselineViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Overrun")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "reportBaselineViolations" ((PVar "key")) (EApp (EDictApp "each") (ELam ((PVar "over")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka lint: baseline: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "baselineViolationLine") (EVar "key")) (EVar "over")))) (ELit (LString "")))))))
(DTypeSig true "baselineFileCodes" (TyFun (TyCon "String") (TyFun (TyCon "FileDiags") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "baselineFileCodes" ((PVar "cwd") (PVar "file")) (ETuple (EApp (EApp (EVar "baselineKeyOf") (EVar "cwd")) (EFieldAccess (EVar "file") "path")) (EApp (EApp (EMethodRef "map") (EVar "diagCodeOf")) (EFieldAccess (EVar "file") "diags"))))
(DTypeSig true "runProjectReport" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "LintEntry")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "runProjectReport" ((PVar "run") (PVar "entries")) (EApp (EVar "reportProjectFindings") (EApp (EApp (EVar "projectFindings") (EVar "run")) (EVar "entries"))))
(DTypeSig true "projectFindings" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "LintEntry")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "projectFindings" ((PVar "run") (PVar "entries")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "activeProjectFindings") (EVar "run")) (EApp (EApp (EMethodRef "map") (EVar "entrySummaries")) (EVar "entries"))) (EApp (EVar "applySuppressionsMultiDirs") (EApp (EApp (EMethodRef "map") (EVar "entryDirTable")) (EVar "entries")))) (EApp (EVar "applyFindingDeny") (EFieldAccess (EVar "run") "lrDeny"))))
(DTypeSig false "entrySummaries" (TyFun (TyCon "LintEntry") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))))))
(DFunDef false "entrySummaries" ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "path") (EFieldAccess (EVar "e") "summaries")))
(DTypeSig false "entryDirTable" (TyFun (TyCon "LintEntry") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Directive")))))
(DFunDef false "entryDirTable" ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "path") (EFieldAccess (EVar "e") "directives")))
(DTypeSig true "reportProjectFindings" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "reportProjectFindings" ((PList)) (EVar "False"))
(DFunDef false "reportProjectFindings" ((PVar "findings")) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "cross-file:")))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "renderCrossFinding")) (EVar "findings"))))) (DoExpr (EApp (EApp (EVar "anyList") (EVar "isFindingError")) (EVar "findings")))))
(DTypeSig false "renderCrossFinding" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "renderCrossFinding" ((PVar "f")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (ELit (LString ""))) (EApp (EVar "locFileOf") (EFieldAccess (EVar "f") "loc"))) (EApp (EVar "findingToDiag") (EVar "f"))))
(DTypeSig true "locFileOf" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "locFileOf" ((PCon "Some" (PCon "Loc" (PVar "file") PWild PWild PWild PWild))) (EVar "file"))
(DFunDef false "locFileOf" ((PCon "None")) (ELit (LString "")))
(DTypeSig true "resolveLintTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "resolveLintTargets" ((PList)) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoExpr (EMatch (EApp (EVar "findProjectRoot") (EVar "cwd")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka lint: no medaka.toml found; run from a project directory or pass file/dir paths")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EListLit)))) (arm (PCon "Some" (PVar "root")) () (EApp (EVar "collectMdkFiles") (EVar "root")))))))
(DFunDef false "resolveLintTargets" ((PVar "targets")) (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets")))
(DTypeSig true "internalRuleNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "internalRuleNames" () (EApp (EApp (EMethodRef "map") (EVar "rowName")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "isInternalScope") (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "scope")))) (EVar "allRuleRows"))))
(DTypeSig false "gatedRuleNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gatedRuleNames" () (EApp (EApp (EMethodRef "map") (EVar "rowName")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "row") "rrMeta") "ratchet") (EVar "Gated")))) (EVar "allRuleRows"))))
(DTypeSig false "isInternalScope" (TyFun (TyCon "Scope") (TyCon "Bool")))
(DFunDef false "isInternalScope" ((PCon "Internal")) (EVar "True"))
(DFunDef false "isInternalScope" ((PCon "Universal")) (EVar "False"))
(DTypeSig true "internalDisabledFor" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "internalDisabledFor" ((PVar "internalFlag") (PVar "target")) (EIf (EApp (EApp (EVar "internalActiveFor") (EVar "internalFlag")) (EVar "target")) (EListLit) (EVar "internalRuleNames")))
(DTypeSig true "fileDisabledFor" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fileDisabledFor" ((PVar "run") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "internalDisabledFor") (EFieldAccess (EVar "run") "lrInternal")) (EVar "target")) (EApp (EApp (EVar "exemptRulesOf") (EVar "run")) (EVar "target"))))
(DTypeSig false "exemptRulesOf" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "exemptRulesOf" ((PVar "run") (PVar "target")) (EMatch (EFieldAccess (EVar "run") "lrExempt") (arm (PCon "Some" (PVar "table")) () (EApp (EApp (EVar "exemptRulesFor") (EVar "table")) (EVar "target"))) (arm (PCon "None") () (EMatch (EApp (EVar "settingsHolding") (EVar "target")) (arm (PCon "Some" (PVar "settings")) () (EApp (EApp (EVar "exemptRulesFor") (EFieldAccess (EVar "settings") "lsExempt")) (EApp (EVar "canonicalOrSelf") (EVar "target")))) (arm (PCon "None") () (EListLit))))))
(DTypeSig false "dropExemptFindings" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "dropExemptFindings" ((PVar "run")) (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "findingRuleOf") (EVar "f"))) (EApp (EApp (EVar "exemptRulesOf") (EVar "run")) (EApp (EVar "findingFileOf") (EVar "f"))))))))
(DTypeSig false "findingFileOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "findingFileOf" ((PVar "f")) (EApp (EVar "locFileOf") (EFieldAccess (EVar "f") "loc")))
(DTypeSig true "internalActiveFor" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "internalActiveFor" ((PCon "True") PWild) (EVar "True"))
(DFunDef false "internalActiveFor" ((PCon "False") (PVar "target")) (EBinOp "||" (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "settings")) (EFieldAccess (EVar "settings") "lsInternal"))) (EApp (EVar "settingsHolding") (EVar "target"))) (EApp (EVar "internalActiveForDir") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EApp (EVar "lintStdlibDir") (ELit LUnit))) (EVar "target"))))))
(DTypeSig true "inactiveInternalRuleUse" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "inactiveInternalRuleUse" ((PVar "internalFlag") (PVar "names") (PVar "files")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "internalRuleNames")))) (EVar "names"))) (DoExpr (EIf (EBinOp "||" (EVar "internalFlag") (EApp (EMethodRef "isEmpty") (EVar "named"))) (EVar "None") (EApp (EApp (EVar "firstInactiveTarget") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "named"))) (EVar "files"))))))
(DTypeSig false "firstInactiveTarget" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstInactiveTarget" ((PVar "named") (PVar "files")) (EBinOp "|>" (EApp (EApp (EDictApp "find") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "internalActiveFor") (EVar "False")) (EVar "f"))))) (EVar "files")) (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "internal rule ")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " is not active for `"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "`; pass --internal, or set `internal = true` in a "))) (EApp (EVar "$core.display") (EVar "settingsFile"))) (ELit (LString " above it or under `[lint]` in the project's medaka.toml")))))))
(DTypeSig true "dropInactiveInternalProject" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRule")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "dropInactiveInternalProject" ((PVar "rules") (PVar "internalFlag") (PVar "fs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "f") (PVar "rest"))) (EBlock (DoLet false false (PVar "keep") (EIf (EApp (EApp (EVar "isInternalProjectRule") (EVar "rules")) (EFieldAccess (EAnnot (EVar "f") (TyCon "Finding")) "rule")) (EApp (EApp (EVar "findingInActiveProject") (EVar "internalFlag")) (EVar "f")) (EVar "True"))) (DoLet false false (PVar "kept") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EIf (EVar "keep") (EBinOp "::" (EVar "f") (EVar "kept")) (EVar "kept"))))))) (EApp (EVar "go") (EVar "fs0"))))
(DTypeSig false "isInternalProjectRule" (TyFun (TyApp (TyCon "List") (TyCon "ProjectRule")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isInternalProjectRule" ((PVar "rules") (PVar "name")) (EApp (EApp (EVar "anyList") (EApp (EVar "isInternalProjectNamed") (EVar "name"))) (EVar "rules")))
(DTypeSig false "isInternalProjectNamed" (TyFun (TyCon "String") (TyFun (TyCon "ProjectRule") (TyCon "Bool"))))
(DFunDef false "isInternalProjectNamed" ((PVar "name") (PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "name") (EVar "name")) (EApp (EVar "isInternalScope") (EFieldAccess (EFieldAccess (EVar "r") "meta") "scope"))))
(DTypeSig false "findingInActiveProject" (TyFun (TyCon "Bool") (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "findingInActiveProject" ((PVar "internalFlag") (PVar "f")) (EMatch (EFieldAccess (EVar "f") "loc") (arm (PCon "Some" (PCon "Loc" (PVar "file") PWild PWild PWild PWild)) () (EApp (EApp (EVar "internalActiveFor") (EVar "internalFlag")) (EVar "file"))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "internalActivationMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Bool"))))
(DFunDef false "internalActivationMemo" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "internalActiveForDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "internalActiveForDir" ((PVar "dir")) (EMatch (EApp (EVar "memoLookup") (EBinOp "++" (EBinOp "++" (ELit (LString "dir ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "active")) () (EVar "active")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "active") (EMatch (EApp (EVar "findProjectRoot") (EVar "dir")) (arm (PCon "Some" (PVar "root")) () (EApp (EVar "internalActiveForRoot") (EVar "root"))) (arm (PCon "None") () (EVar "False")))) (DoExpr (EApp (EApp (EVar "memoStore") (EBinOp "++" (EBinOp "++" (ELit (LString "dir ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "")))) (EVar "active")))))))
(DTypeSig false "internalActiveForRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "internalActiveForRoot" ((PVar "root")) (EMatch (EApp (EVar "memoLookup") (EBinOp "++" (EBinOp "++" (ELit (LString "root ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "active")) () (EVar "active")) (arm (PCon "None") () (EApp (EApp (EVar "memoStore") (EBinOp "++" (EBinOp "++" (ELit (LString "root ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "")))) (EApp (EVar "manifestLintInternal") (EVar "root"))))))
(DTypeSig false "memoLookup" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "memoLookup" ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "internalActivationMemo"))))
(DTypeSig false "memoStore" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Bool"))))
(DFunDef false "memoStore" ((PVar "key") (PVar "active")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "internalActivationMemo")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "active")) (EUnOp "!" (EVar "internalActivationMemo"))))) (DoExpr (EVar "active"))))
(DData Public "LintRun" () ((variant "LintRun" (ConNamed (field "lrIndex" (TyCon "StdlibIndex")) (field "lrDisable" (TyApp (TyCon "List") (TyCon "String"))) (field "lrOnly" (TyApp (TyCon "List") (TyCon "String"))) (field "lrDeny" (TyApp (TyCon "List") (TyCon "String"))) (field "lrInternal" (TyCon "Bool")) (field "lrExempt" (TyApp (TyCon "Option") (TyCon "LintExempt"))) (field "lrBaseline" (TyCon "BaselineSource")) (field "lrFix" (TyCon "Bool")) (field "lrUnsafe" (TyCon "Bool")) (field "lrMulti" (TyCon "Bool"))))) ())
(DData Public "BaselineSource" () ((variant "NoBaseline" (ConPos)) (variant "SettingsBaseline" (ConPos)) (variant "GivenBaseline" (ConPos (TyCon "String") (TyCon "LintBaseline")))) ())
(DTypeSig true "lintRunOf" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "LintRun"))))))
(DFunDef false "lintRunOf" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny")) (ERecordCreate "LintRun" ((fa "lrIndex" (EVar "idx")) (fa "lrDisable" (EVar "disable")) (fa "lrOnly" (EVar "only")) (fa "lrDeny" (EVar "deny")) (fa "lrInternal" (EVar "False")) (fa "lrExempt" (EVar "None")) (fa "lrBaseline" (EVar "NoBaseline")) (fa "lrFix" (EVar "False")) (fa "lrUnsafe" (EVar "False")) (fa "lrMulti" (EVar "False")))))
(DTypeSig true "lintFilesGo" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LintEntry"))))))))
(DFunDef false "lintFilesGo" ((PVar "run") (PVar "cacheCtx") (PVar "files")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (ETuple (EVar "acc") (EListLit))) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "disable") (EBinOp "++" (EFieldAccess (EVar "run") "lrDisable") (EApp (EApp (EVar "fileDisabledFor") (EVar "run")) (EVar "f")))) (DoExpr (EIf (EFieldAccess (EVar "run") "lrFix") (EBlock (DoLet false false (PVar "hadErr") (EApp (EApp (EApp (EApp (EApp (EVar "lintOneFileFix") (EFieldAccess (EVar "run") "lrIndex")) (EFieldAccess (EVar "run") "lrUnsafe")) (EFieldAccess (EVar "run") "lrOnly")) (EVar "disable")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "||" (EVar "acc") (EVar "hadErr"))))) (EBlock (DoLet false false (PTuple (PVar "hadErr") (PVar "entries")) (EApp (EApp (EApp (EVar "lintOneFileReport") (ERecordUpdate (EVar "run") ((fa "lrDisable" (EVar "disable"))))) (EVar "cacheCtx")) (EVar "f"))) (DoLet false false (PTuple (PVar "restErr") (PVar "restEntries")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "||" (EVar "acc") (EVar "hadErr")))) (DoExpr (ETuple (EVar "restErr") (EBinOp "++" (EVar "entries") (EVar "restEntries"))))))))))) (EApp (EApp (EVar "go") (EVar "files")) (EVar "False"))))
(DTypeSig false "lintOneFileReport" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LintEntry"))))))))
(DFunDef false "lintOneFileReport" ((PVar "run") (PVar "cacheCtx") (PVar "target")) (EMatch (EApp (EApp (EVar "readVerbTarget") (ELit (LString "lint"))) (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (ETuple (EVar "True") (EListLit))))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "wantSummaries") (EBinOp "&&" (EFieldAccess (EVar "run") "lrMulti") (EApp (EApp (EVar "projectRuleSelected") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entryOfFile") (EFieldAccess (EVar "run") "lrIndex")) (EVar "cacheCtx")) (EFieldAccess (EVar "run") "lrDisable")) (EFieldAccess (EVar "run") "lrOnly")) (EVar "wantSummaries")) (EVar "target")) (EVar "src"))) (DoExpr (EMatch (EVar "found") (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "target")) (EVar "d"))))) (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "target")) (EVar "src")) (EVar "e")))) (DoExpr (ETuple (EVar "True") (EListLit))))) (arm (PCon "Ok" (PVar "entry")) () (EApp (EApp (EApp (EApp (EVar "lintOneFileRender") (EVar "run")) (EVar "target")) (EVar "src")) (EVar "entry")))))))))
(DTypeSig false "lintOneFileRender" (TyFun (TyCon "LintRun") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LintEntry") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "LintEntry")))))))))
(DFunDef false "lintOneFileRender" ((PVar "run") (PVar "target") (PVar "src") (PVar "entry")) (EBlock (DoLet false false (PVar "findings") (EApp (EApp (EApp (EVar "applyBaselineFindings") (EVar "run")) (EVar "target")) (EApp (EApp (EVar "reportedFindings") (EVar "run")) (EVar "entry")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "printFindings") (EFieldAccess (EVar "run") "lrMulti")) (EVar "target")) (EVar "src")) (EVar "findings"))) (DoExpr (ETuple (EApp (EApp (EVar "anyList") (EVar "isFindingError")) (EVar "findings")) (EListLit (EVar "entry"))))))
(DTypeSig true "reportedFindings" (TyFun (TyCon "LintRun") (TyFun (TyCon "LintEntry") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "reportedFindings" ((PVar "run") (PVar "entry")) (EBinOp "|>" (EApp (EApp (EVar "applySuppressionsDirs") (EFieldAccess (EVar "entry") "directives")) (EApp (EVar "entryFindings") (EVar "entry"))) (EApp (EApp (EApp (EVar "applyFindingFilters") (EFieldAccess (EVar "run") "lrDisable")) (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDeny"))))
(DTypeSig true "printFindings" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "printFindings" (PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "printFindings" ((PVar "withHeader") (PVar "target") (PVar "src") (PVar "findings")) (EBlock (DoLet false false (PVar "srcLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (DoExpr (EIf (EVar "withHeader") (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":")))) (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "srcLines")) (EVar "target")) (EApp (EVar "findingToDiag") (EVar "f"))))) (EVar "findings")))))))
(DTypeSig true "entryOfFile" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "LintEntry")))))))))))
(DFunDef false "entryOfFile" ((PVar "idx") (PCon "None") (PVar "disableNames") (PVar "onlyNames") (PVar "wantSummaries") (PVar "target") (PVar "src")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "decls") (PVar "pos"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "uncachedEntryOf") (EVar "idx")) (EVar "disableNames")) (EVar "onlyNames")) (EVar "wantSummaries")) (EVar "target")) (EVar "src")) (EVar "decls")) (EVar "pos")))) (EApp (EVar "lintParseSource") (EVar "src"))))
(DFunDef false "entryOfFile" ((PVar "idx") (PCon "Some" (PTuple (PVar "cacheDir") (PVar "stamp"))) PWild PWild PWild (PVar "target") (PVar "src")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cachedEntryOf") (EVar "allRules")) (EVar "indexKeyFor")) (EVar "idx")) (EVar "cacheDir")) (EVar "stamp")) (EVar "target")) (EVar "src")))
(DTypeSig true "cachedEntryOf" (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyCon "StdlibIndex") (TyCon "String"))) (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "LintEntry")))))))))))
(DFunDef false "cachedEntryOf" () (EApp (EVar "cachedEntryWith") (EVar "recordingStdlibIndex")))
(DTypeSig true "cachedEntryWith" (TyFun (TyFun (TyCon "StdlibIndex") (TyCon "StdlibIndex")) (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyCon "StdlibIndex") (TyCon "String"))) (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "LintEntry"))))))))))))
(DFunDef false "cachedEntryWith" ((PVar "view") (PVar "roster") (PVar "keyOf") (PVar "idx") (PVar "cacheDir") (PVar "stamp") (PVar "target") (PVar "src")) (EBlock (DoLet false false (PVar "hash") (EApp (EApp (EApp (EVar "shardKeyOf") (EApp (EVar "underStdlibDir") (EVar "target"))) (EApp (EVar "testSiblingSource") (EVar "target"))) (EVar "src"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "keyOf") (EVar "roster")) (EVar "idx"))) (DoLet false false (PVar "loaded") (EApp (EApp (EApp (EApp (EVar "localAnswersChecked") (EVar "idx")) (EVar "key")) (EVar "target")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "loadEntry") (EVar "cacheDir")) (EVar "stamp")) (EVar "key")) (EApp (EVar "indexAnswersHold") (EVar "idx"))) (EVar "target")) (EMethodRef "hash")))) (DoExpr (EMatch (EVar "loaded") (arm (PCon "ShardHit" (PVar "hit")) () (EApp (EVar "Ok") (EVar "hit"))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "decls") (PVar "pos"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "cachedEntryFrom") (EVar "roster")) (EVar "key")) (EApp (EVar "view") (EVar "idx"))) (EVar "loaded")) (EVar "target")) (EVar "src")) (EMethodRef "hash")) (EVar "decls")) (EVar "pos")))) (EApp (EVar "lintParseSource") (EVar "src"))))))))
(DTypeSig false "localAnswersChecked" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ShardLoad") (TyEffect ("IO") None (TyCon "ShardLoad")))))))
(DFunDef false "localAnswersChecked" ((PVar "idx") (PVar "key") (PVar "target") (PCon "ShardHit" (PVar "hit"))) (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "filterList") (EVar "isLocalAnswer")) (EFieldAccess (EVar "hit") "indexAnswers"))) (DoLet false false (PVar "states") (EApp (EApp (EVar "localModStates") (EVar "target")) (EApp (EApp (EDictApp "flatMap") (EVar "localModOf")) (EVar "asked")))) (DoExpr (EIf (EApp (EApp (EVar "stdlibAnswersHold") (EApp (EApp (EVar "withStdlibLocalMods") (EVar "states")) (EVar "idx"))) (EVar "asked")) (EApp (EVar "ShardHit") (EVar "hit")) (EApp (EApp (EVar "staleShard") (EVar "key")) (EVar "hit"))))))
(DFunDef false "localAnswersChecked" (PWild PWild PWild (PVar "other")) (EVar "other"))
(DTypeSig false "indexAnswersHold" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "Answer")) (TyCon "Bool"))))
(DFunDef false "indexAnswersHold" ((PVar "idx") (PVar "answers")) (EApp (EApp (EVar "stdlibAnswersHold") (EVar "idx")) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isLocalAnswer") (EVar "a"))))) (EVar "answers"))))
(DTypeSig false "isLocalAnswer" (TyFun (TyCon "Answer") (TyCon "Bool")))
(DFunDef false "isLocalAnswer" ((PVar "a")) (EApp (EVar "isSome") (EApp (EVar "localModOfQuestion") (EFieldAccess (EVar "a") "ansQuestion"))))
(DTypeSig false "localModOf" (TyFun (TyCon "Answer") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localModOf" ((PVar "a")) (EMatch (EApp (EVar "localModOfQuestion") (EFieldAccess (EVar "a") "ansQuestion")) (arm (PCon "Some" (PVar "modId")) () (EListLit (EVar "modId"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "uncachedEntryOf" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyEffect ("IO") None (TyCon "LintEntry")))))))))))
(DFunDef false "uncachedEntryOf" ((PVar "idx") (PVar "disableNames") (PVar "onlyNames") (PVar "wantSummaries") (PVar "target") (PVar "src") (PVar "decls") (PVar "pos")) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EApp (EApp (EVar "mkFileFactsAt") (EVar "target")) (EVar "src")) (EVar "decls")) (EVar "pos"))) (DoLet false false (PVar "rules") (EApp (EApp (EVar "selectRules") (EVar "onlyNames")) (EVar "disableNames"))) (DoExpr (ERecordCreate "LintEntry" ((fa "path" (EVar "target")) (fa "contentHash" (ELit (LString ""))) (fa "freeFindings" (EApp (EApp (EApp (EVar "lintProgramRanked") (EVar "idx")) (EApp (EVar "indexed") (EVar "rules"))) (EApp (EApp (EApp (EApp (EVar "LintedFile") (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls")))) (fa "indexFindings" (EListLit)) (fa "indexKey" (ELit (LString ""))) (fa "indexAnswers" (EListLit)) (fa "summaries" (EIf (EVar "wantSummaries") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileSummaries") (EVar "onlyNames")) (EVar "disableNames")) (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls")) (EListLit))) (fa "directives" (EApp (EVar "factDirectives") (EVar "facts"))) (fa "dirty" (EVar "True")))))))
(DTypeSig false "cachedEntryFrom" (TyFun (TyApp (TyCon "List") (TyCon "Rule")) (TyFun (TyCon "String") (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "ShardLoad") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyEffect ("IO") None (TyCon "LintEntry"))))))))))))
(DFunDef false "cachedEntryFrom" ((PVar "roster") PWild (PVar "view") (PCon "ShardStale" (PVar "stale")) (PVar "target") (PVar "src") PWild (PVar "decls") (PVar "pos")) (EBlock (DoLet false false (PTuple (PVar "idx") (PVar "facts")) (EApp (EApp (EApp (EApp (EApp (EVar "mkFileFactsIn") (EVar "view")) (EVar "target")) (EVar "src")) (EVar "decls")) (EVar "pos"))) (DoLet false false (PVar "indexed") (EApp (EApp (EApp (EVar "lintProgramRanked") (EVar "idx")) (EApp (EVar "rankedIndexRules") (EVar "roster"))) (EApp (EApp (EApp (EApp (EVar "LintedFile") (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls")))) (DoExpr (ERecordUpdate (EVar "stale") ((fa "indexFindings" (EVar "indexed")) (fa "indexAnswers" (EApp (EVar "stdlibRecorded") (EVar "idx"))) (fa "dirty" (EVar "True")))))))
(DFunDef false "cachedEntryFrom" ((PVar "roster") (PVar "key") (PVar "view") PWild (PVar "target") (PVar "src") (PVar "hash") (PVar "decls") (PVar "pos")) (EBlock (DoLet false false (PTuple (PVar "idx") (PVar "facts")) (EApp (EApp (EApp (EApp (EApp (EVar "mkFileFactsIn") (EVar "view")) (EVar "target")) (EVar "src")) (EVar "decls")) (EVar "pos"))) (DoLet false false (PVar "all") (EApp (EApp (EApp (EVar "lintProgramRanked") (EVar "idx")) (EApp (EVar "indexed") (EVar "roster"))) (EApp (EApp (EApp (EApp (EVar "LintedFile") (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls")))) (DoLet false false (PTuple (PVar "free") (PVar "indexed")) (EApp (EApp (EVar "splitByIndex") (EVar "roster")) (EDictApp "all"))) (DoExpr (ERecordCreate "LintEntry" ((fa "path" (EVar "target")) (fa "contentHash" (EMethodRef "hash")) (fa "freeFindings" (EVar "free")) (fa "indexFindings" (EVar "indexed")) (fa "indexKey" (EVar "key")) (fa "indexAnswers" (EApp (EVar "stdlibRecorded") (EVar "idx"))) (fa "summaries" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileSummaries") (EListLit)) (EListLit)) (EVar "target")) (EVar "facts")) (EVar "pos")) (EVar "decls"))) (fa "directives" (EApp (EVar "factDirectives") (EVar "facts"))) (fa "dirty" (EVar "True")))))))
(DTypeSig false "lintOneFileFix" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "lintOneFileFix" ((PVar "idx") (PVar "unsafeMode") (PVar "onlyNames") (PVar "disableNames") (PVar "target")) (EMatch (EApp (EApp (EVar "readKeptTarget") (ELit (LString "lint"))) (EVar "target")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "limit") (EIf (EVar "unsafeMode") (EVar "Unsafe") (EVar "Safe"))) (DoLet false false (PVar "place") (EApp (EApp (EVar "fixPlaceOf") (EVar "target")) (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fixSource") (EVar "idx")) (EVar "limit")) (EVar "onlyNames")) (EVar "disableNames")) (EVar "place")) (EVar "target")) (EVar "src")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "run")) () (EIf (EApp (EApp (EApp (EVar "writeFixed") (EVar "target")) (EVar "src")) (EVar "run")) (EVar "True") (EBlock (DoLet false false (PVar "fixed") (EApp (EVar "fst") (EApp (EVar "runParts") (EVar "run")))) (DoLet false false (PVar "left") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fixLeftovers") (EVar "idx")) (EVar "onlyNames")) (EVar "disableNames")) (EVar "place")) (EVar "target")) (EVar "fixed"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "leftoversText") (EVar "unsafeMode")) (EVar "target")) (EVar "left")) (arm (PCon "Some" (PVar "line")) () (EApp (EVar "putStrLn") (EVar "line"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EVar "False")))))))))))
(DTypeSig false "leftoversText" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Applicability"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "leftoversText" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "leftoversText" ((PVar "unsafeMode") (PVar "target") (PVar "left")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "listLen") (EVar "left"))) (DoLet false false (PVar "noFix") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "isNone")) (EVar "left")))) (DoLet false false (PVar "unsafe") (EIf (EVar "unsafeMode") (ELit (LInt 0)) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "Some") (EVar "Unsafe"))))) (EVar "left"))))) (DoLet false false (PVar "byHand") (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "Some") (EVar "Suggest"))))) (EVar "left")))) (DoLet false false (PVar "parts") (EApp (EApp (EMethodRef "filterMap") (EVar "identity")) (EListLit (EApp (EApp (EApp (EVar "countPart") (EVar "noFix")) (ELit (LString "has no automatic fix"))) (ELit (LString "have no automatic fix"))) (EApp (EApp (EApp (EVar "countPart") (EVar "unsafe")) (ELit (LString "needs `--unsafe-fixes`"))) (ELit (LString "need `--unsafe-fixes`"))) (EApp (EApp (EApp (EVar "countPart") (EVar "byHand")) (ELit (LString "has a fix to apply by hand"))) (ELit (LString "have a fix to apply by hand"))) (EApp (EApp (EApp (EVar "countPart") (EBinOp "-" (EBinOp "-" (EBinOp "-" (EVar "total") (EVar "noFix")) (EVar "unsafe")) (EVar "byHand"))) (ELit (LString "has a fix this run could not apply"))) (ELit (LString "have a fix this run could not apply")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " finding(s) left in "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "parts")))) (ELit (LString "; `medaka lint` lists them")))))))
(DTypeSig false "countPart" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "countPart" ((PVar "n") (PVar "one") (PVar "many")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "None") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "")))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "many"))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "writeFixed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "FixRun") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "writeFixed" ((PVar "target") (PVar "src") (PVar "run")) (EBlock (DoLet false false (PTuple (PVar "newSrc") (PVar "n")) (EApp (EVar "runParts") (EVar "run"))) (DoLet false false (PVar "failed") (EApp (EApp (EApp (EApp (EVar "writeFixedSource") (EVar "target")) (EVar "src")) (EVar "newSrc")) (EVar "n"))) (DoExpr (EMatch (EVar "run") (arm (PCon "Capped" PWild PWild) () (EIf (EVar "failed") (EVar "True") (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": stopped after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fixPassLimit")))) (ELit (LString " passes; run again"))))) (DoExpr (EVar "True"))))) (arm (PCon "Settled" PWild PWild) () (EVar "failed"))))))
(DTypeSig false "writeFixedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "writeFixedSource" ((PVar "target") (PVar "src") (PVar "newSrc") (PVar "n")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EVar "newSrc") (EVar "src"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "fixed 0 finding(s) in ")) (EVar "target")))) (DoExpr (EVar "False"))) (EMatch (EApp (EVar "pinnedRefusal") (EVar "target")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "target")) (EVar "src")) (EVar "newSrc")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "target")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EVar "True")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "fixed ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " finding(s) in "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ""))))) (DoExpr (EVar "False")))))))))
