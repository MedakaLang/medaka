# META
source_lines=437
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_baseline.mdk — the per-(file, rule) finding-count baseline
-- behind `medaka lint --baseline` / `--write-baseline`, and the hand-written path
-- exemption table behind `--exempt` (last section).
--
-- A rule is gated outright only once the whole tree has no finding of it.  For the
-- others the present count of each file is pinned: a file may go down freely, and
-- going up is an error.
--
-- ── THE INVARIANT (hold every change in this file to it) ─────────────────────
--   an unanswerable question is an error, never A PASS.
-- A missing baseline file, malformed TOML, a duplicate row, a negative count,
-- and — the one that matters most — a file that HAS findings for a rule but no
-- row for that (file, rule) all resolve to a violation.  There is no "assume
-- zero" and no "assume clean" branch and there must never be one: a baseline
-- that silently passes when it cannot answer is worth less than no baseline,
-- because it reports green.
--
-- ── KEYS ────────────────────────────────────────────────────────────────────
-- A row's `file` is the lint TARGET path as `medaka lint` was given it, made
-- relative to the process's working directory.  Both consumers (the pre-commit
-- hook and test/diff_compiler_lint_baseline.sh) run at the repo root, so the
-- rows read as ordinary repo-relative paths.  Run from elsewhere, a key stops
-- matching and the run fails closed with the key it looked for — the loud half
-- of the invariant above, not a wrong answer.

import support.path.{hostTextAt}
import support.replace_file.{writeWhole}
import driver.diagnostics.{Diag(..), diagIdText, Severity(..)}
import tools.lint.{Finding(..), applyFindingDeny}
import support.util.{
  anyList,
  contains,
  listLen,
  filterList,
  joinNl,
  joinWith,
  startsWith,
  sortUniqS,
  reverseL,
}
import list.{sortOn}
import string.{contains as holds, trim}
import hash_map.{HashMap, new, insertInPlace, getOr}
import toml.{Toml, parse, getArray, getString, getInt, tableEntries}

-- ── the data ────────────────────────────────────────────────────────────────

-- One `[[entry]]` of the baseline file: "file F is allowed COUNT findings of
-- rule R, and no more".
public export data BaselineRow = BaselineRow {
  file : String,
  rule : String,
  count : Int,
}

public export data LintBaseline = LintBaseline (List BaselineRow)

-- ── reading ─────────────────────────────────────────────────────────────────

-- Read and parse a baseline file.  `Err` on anything that leaves the baseline
-- unable to answer — including the file not existing, which is the case a
-- careless implementation would treat as "no rows, so nothing exceeds".
export
readLintBaseline : String -> <IO> Result String LintBaseline
readLintBaseline path = match readFile path
  Err msg => Err (missingBaselineErr path (hostTextAt path msg))
  Ok src => parseLintBaseline path src

-- The message for an unreadable baseline file, pulled out of `readLintBaseline`
-- so the "missing file" case is testable without an `<IO>` action.
missingBaselineErr : String -> String -> String
missingBaselineErr path msg = "cannot read lint baseline '\{path}': \{msg}"

parseLintBaseline : String -> String -> Result String LintBaseline
parseLintBaseline origin src = match parse src
  Err e => Err "\{origin}: not valid TOML: \{e}"
  Ok doc => match tableEntries "entry" doc
    Err e => Err "\{origin}: \{e}"
    Ok entries =>
      map
        (rows => LintBaseline (reverseL rows))
        (baselineRowsGo origin 0 entries (new ()) [])

-- Rows come back in reverse; `seen` maps a file to the rules already read for
-- it, so the duplicate check is a hash probe rather than a scan of `acc`.
baselineRowsGo : String ->
  Int ->
  List Toml ->
  HashMap String (List String) ->
  List BaselineRow ->
  Result String (List BaselineRow)
baselineRowsGo origin i0 entries0 seen acc0 = go i0 entries0 acc0
  where
    go _ [] acc = Ok acc
    go i (e :: rest) acc = match baselineRowAt origin i e
      Err msg => Err msg
      Ok r =>
        let rules = getOr [] r.file seen
        if contains r.rule rules then
          Err "\{origin}: duplicate row for '\{r.file}' / \{r.rule}"
        else
          insertInPlace r.file (r.rule :: rules) seen
          go (i + 1) rest (r :: acc)

baselineRowAt : String -> Int -> Toml -> Result String BaselineRow
baselineRowAt origin i e = match (
  getString "file" e,
  getString "rule" e,
  getInt "count" e,
)
  (Some f, Some r, Some c) =>
    if c < 0 then
      Err "\{origin}: [[entry]] #\{intToString i} has a negative count"
    else
      Ok BaselineRow { file = f, rule = r, count = c }
  _ => Err "\{origin}: [[entry]] #\{intToString i} needs file, rule and count"

-- ── the key ─────────────────────────────────────────────────────────────────

-- The baseline key for a lint target, given the canonical working directory:
-- the target with that directory's prefix (or a leading `./`) removed.  A path
-- that is neither is left alone — it will simply not match a row, which the
-- caller reports as a missing row.
export
baselineKeyOf : String -> String -> String
baselineKeyOf cwd target
  | startsWith "\{cwd}/" target =
    stringSlice (stringLength cwd + 1) (stringLength target) target
  | startsWith "./" target = stringSlice 2 (stringLength target) target
  | otherwise = target

-- ── comparing ───────────────────────────────────────────────────────────────

-- The allowance for one (file, rule), or `None` when the baseline has no row.
baselineAllowed : LintBaseline -> String -> String -> Option Int
baselineAllowed (LintBaseline rows) file rule = baselineAllowedGo rows file rule

baselineAllowedGo : List BaselineRow -> String -> String -> Option Int
baselineAllowedGo rows0 file rule = go rows0
  where
    go [] = None
    go (r :: rest)
      | r.file == file && r.rule == rule = Some r.count
      | otherwise = go rest

-- One entry per DISTINCT rule name in `names`, with how many times it occurs,
-- rule-sorted.  `names` is one entry per finding, so the count is the finding
-- count for that rule in that file.
export
ruleCounts : List String -> List (String, Int)
ruleCounts names = map (r => (r, occurrencesOf r names)) (sortUniqS names)

occurrencesOf : String -> List String -> Int
occurrencesOf r names = listLen (filterList (== r) names)

-- A rule whose count for a file the baseline does not cover: the count found and the
-- one allowed, `None` when there is no row at all.
public export data Overrun = Overrun {
  rule : String,
  found : Int,
  allowed : Option Int,
} deriving (Eq, Debug)

-- Every rule whose count for `file` is not covered by the baseline.
export
baselineViolations : LintBaseline -> String -> List String -> List Overrun
baselineViolations base file names =
  filterList
    baselineViolated
    (map (rc => baselineCheckOne base file rc) (ruleCounts names))

baselineCheckOne : LintBaseline -> String -> (String, Int) -> Overrun
baselineCheckOne base file (rule, n) =
  Overrun { rule = rule, found = n, allowed = baselineAllowed base file rule }

baselineViolated : Overrun -> Bool
baselineViolated over = option True (over.found > _) over.allowed

export
baselineViolationLine : String -> Overrun -> String
baselineViolationLine file (Overrun { rule, found, allowed }) =
  let missed = match allowed
    None => "but no baseline row"
    Some n => "exceed the baseline of \{intToString n}"
  "\{file}: \{rule}: \{intToString found} finding(s) \{missed}"

-- The rules a file busted, as a plain name list — the input both promotion
-- surfaces below reduce to.
export
baselineBustedRules : LintBaseline -> String -> List String -> List String
baselineBustedRules base file names =
  map (v => bustedRuleOf v) (baselineViolations base file names)

bustedRuleOf : Overrun -> String
bustedRuleOf over = over.rule

-- ── promotion ───────────────────────────────────────────────────────────────
--
-- Promotion is `--deny`'s, conditioned on the count rather than on blanket rule
-- membership: once a file busts its row for a rule, EVERY finding of that rule
-- in that file becomes a `SevError`, so the exit code follows from the ordinary
-- `isFindingError` / `diagIsError` fold and no caller needs a second channel.
-- Findings, for the text report path:
export
applyBaselineToFindings : LintBaseline -> String -> List Finding -> List Finding
applyBaselineToFindings base file findings =
  applyFindingDeny
    (baselineBustedRules base file (map findingRuleOf findings))
    findings

-- Diags, for `--json` — `findingToDiag` puts the rule name in `code`, so the
-- same decision applies to the serialized form without re-deriving it.
-- The `baselineViolations` of a file's serialized diagnostics, so a `--json`
-- caller need not reach for the `code` accessor itself.
export
baselineDiagViolations : LintBaseline -> String -> List Diag -> List Overrun
baselineDiagViolations base file diags =
  baselineViolations base file (map diagCodeOf diags)

export
applyBaselineToDiags : LintBaseline -> String -> List Diag -> List Diag
applyBaselineToDiags base file diags =
  promoteDiags (baselineBustedRules base file (map diagCodeOf diags)) diags

-- Both promotion surfaces reduce their input to a plain rule-name list; these
-- two projections are where `Finding` and `Diag` say the same thing.  Named
-- rather than inlined as `f => f.rule`, which is ambiguous between `Finding` and
-- `BaselineRow` at the use site.
export
findingRuleOf : Finding -> String
findingRuleOf f = f.rule

export
diagCodeOf : Diag -> String
diagCodeOf (Diag _ code _ _ _ _ _) = diagIdText code

-- `applyFindingDeny` for serialized diagnostics.
export
promoteDiags : List String -> List Diag -> List Diag
promoteDiags [] diags = diags
promoteDiags names diags = map (d => promoteDiag names d) diags

promoteDiag : List String -> Diag -> Diag
promoteDiag names (Diag sev code msg loc help fix others)
  | contains (diagIdText code) names =
    Diag SevError code msg loc help fix others
  | otherwise = Diag sev code msg loc help fix others

-- ── writing ─────────────────────────────────────────────────────────────────

-- Render a whole baseline file from a real run's per-file rule occurrences
-- (`(key, one name per finding)`).  Rows are sorted by `file` then `rule` and
-- zero-count files are omitted, so a regeneration that changed nothing produces
-- a byte-identical file — the property that lets `--write-baseline` be the ONLY
-- sanctioned way to move a count.
export
renderLintBaseline : List (String, List String) -> String
renderLintBaseline perFile = stringConcat [
  baselineFileHeader,
  joinNl
    (map renderBaselineRow (sortOn baselineRowKey (baselineRowsOf perFile))),
  "\n",
]

export
baselineRowsOf : List (String, List String) -> List BaselineRow
baselineRowsOf perFile =
  flatMap ((file, names) => map (baselineRowOf file) (ruleCounts names)) perFile

baselineRowOf : String -> (String, Int) -> BaselineRow
baselineRowOf file (rule, n) =
  BaselineRow { file = file, rule = rule, count = n }

baselineRowKey : BaselineRow -> String
baselineRowKey r = "\{r.file}\n\{r.rule}"

renderBaselineRow : BaselineRow -> String
renderBaselineRow r =
  "[[entry]]\nfile = \"\{r.file}\"\nrule = \"\{r.rule}\"\ncount = \{intToString r.count}\n"

-- Whether [text] is a baseline, one that a merge left unreadable included: it
-- has a row or the header, or nothing at all.
isBaselineText : String -> Bool
isBaselineText text =
  trim text == "" || holds "[[entry]]" text || holds baselineTitle text

holdsBaseline : String -> <IO> Bool
holdsBaseline path = match readFile path
  Ok text => isBaselineText text
  Err _ => False

-- [text] as the baseline [out], which replaces a baseline and nothing else.
export
writeBaseline : String -> String -> <IO> Result String Unit
writeBaseline out text =
  if fileExists out && not (holdsBaseline out) then
    Err
      "it is not a baseline `--write-baseline` wrote; name another file, or delete it first"
  else
    writeWhole out text

baselineTitle : String
baselineTitle = "# lint finding-count baseline"

baselineFileHeader : String
baselineFileHeader = stringConcat [
  baselineTitle,
  " — GENERATED, never hand-edited (#2619).\n",
  "#\n",
  "# One [[entry]] per (file, rule) with at least one finding: the number of\n",
  "# findings that file is currently ALLOWED for that rule.  A file may drop\n",
  "# below its count freely; exceeding it is an error, and so is having\n",
  "# findings for a rule with no row here at all.\n",
  "#\n",
  "# Enforced by .githooks/pre-commit (every baselined rule the registry lists, per staged file)\n",
  "# and by test/diff_compiler_lint_baseline.sh (whole tree, so --no-verify\n",
  "# cannot smuggle an increase past the hook).\n",
  "#\n",
  "# Regenerate from the repo root, never by hand:\n",
  "#\n",
  "#   sh test/diff_compiler_lint_baseline.sh --write\n",
  "#\n",
  "# Paths are relative to the directory `medaka lint` runs in (the repo root\n",
  "# for both consumers above).\n",
  "\n",
]

-- ── the path exemption table (`--exempt`) ───────────────────────────────────
--
-- A hand-written table of `[[entry]]` rows `{ file, rules, reason }`: findings of
-- `rules` in `file` are dropped before `--deny` and the count baseline see them.
-- It exists for source whose bytes another gate pins, where neither an edit nor
-- an inline directive is possible.  It holds the same invariant as the baseline:
-- a row the table cannot justify (no reason, no rules, an unknown rule, a file
-- that does not exist, a second row for one file) is an error, never a row that
-- silently exempts nothing or everything.  `file` keys exactly as a baseline row
-- does (`baselineKeyOf`).

public export data ExemptRow = ExemptRow {
  exemptFile : String,
  exemptRules : List String,
  exemptReason : String,
}

-- The rows plus the working directory their keys are relative to.
public export data LintExempt = LintExempt String (List ExemptRow)

-- The table `--exempt` was not given: it exempts nothing.
export
noExempt : LintExempt
noExempt = LintExempt "" []

-- Read, parse and validate an exemption table.  `known` is the registry's rule
-- names; `cwd` anchors the row keys and the existence check.
export
readLintExempt : List String ->
  String ->
  String ->
  <IO> Result String LintExempt
readLintExempt known cwd path = match readFile path
  Err msg =>
    Err "cannot read lint exemption table '\{path}': \{hostTextAt path msg}"
  Ok src => do
    rows <- parseLintExempt known path src
    match filter (r => not (fileExists "\{cwd}/\{r.exemptFile}")) rows
      [] => Ok (LintExempt cwd rows)
      r :: _ => Err (exemptMissingFileErr path r.exemptFile)

export
exemptMissingFileErr : String -> String -> String
exemptMissingFileErr origin file =
  "\{origin}: row for '\{file}' names a file that does not exist"

export
parseLintExempt : List String ->
  String ->
  String ->
  Result String (List ExemptRow)
parseLintExempt known origin src = match parse src
  Err e => Err "\{origin}: not valid TOML: \{e}"
  Ok doc => match tableEntries "entry" doc
    Err e => Err "\{origin}: \{e}"
    Ok entries => map reverseL (exemptRowsGo known origin 0 entries [])

exemptRowsGo : List String ->
  String ->
  Int ->
  List Toml ->
  List ExemptRow ->
  Result String (List ExemptRow)
exemptRowsGo known origin i0 entries0 acc0 = go i0 entries0 acc0
  where
    go _ [] acc = Ok acc
    go i (e :: rest) acc = match exemptRowAt known origin i e
      Err msg => Err msg
      Ok r =>
        if anyList (seen => seen.exemptFile == r.exemptFile) acc then
          Err "\{origin}: duplicate row for '\{r.exemptFile}'"
        else
          go (i + 1) rest (r :: acc)

exemptRowAt : List String -> String -> Int -> Toml -> Result String ExemptRow
exemptRowAt known origin i e = match (
  getString "file" e,
  getArray "rules" e,
  getString "reason" e,
)
  (Some f, Some rs, Some why) => checkExemptRow known origin i f rs why
  (Some f, _, _) =>
    Err
      "\{origin}: [[entry]] #\{intToString i} ('\{f}') needs file, rules and reason"
  _ => Err "\{origin}: [[entry]] #\{intToString i} needs file, rules and reason"

checkExemptRow : List String ->
  String ->
  Int ->
  String ->
  List String ->
  String ->
  Result String ExemptRow
checkExemptRow known origin i f rs why
  | trim why == "" = Err "\{rowName}has an empty reason"
  | isEmpty rs = Err "\{rowName}names no rules"
  | otherwise = match filter (r => not (contains r known)) rs
    [] => Ok ExemptRow { exemptFile = f, exemptRules = rs, exemptReason = why }
    bad => Err "\{rowName}names unknown rule \{joinWith ", " bad}"
  where
    rowName = "\{origin}: [[entry]] #\{intToString i} ('\{f}') "

-- The rules exempt for one lint target, by its baseline key.
export
exemptRulesFor : LintExempt -> String -> List String
exemptRulesFor (LintExempt cwd rows) target =
  let key = baselineKeyOf cwd target
  match filter (r => r.exemptFile == key) rows
    r :: _ => r.exemptRules
    [] => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeWhole" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "diagIdText" false) (mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" true) (mem "applyFindingDeny" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "listLen" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "startsWith" false) (mem "sortUniqS" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "holds") (mem "trim" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "getOr" false))))
(DUse false (UseGroup ("toml") ((mem "Toml" false) (mem "parse" false) (mem "getArray" false) (mem "getString" false) (mem "getInt" false) (mem "tableEntries" false))))
(DData Public "BaselineRow" () ((variant "BaselineRow" (ConNamed (field "file" (TyCon "String")) (field "rule" (TyCon "String")) (field "count" (TyCon "Int"))))) ())
(DData Public "LintBaseline" () ((variant "LintBaseline" (ConPos (TyApp (TyCon "List") (TyCon "BaselineRow"))))) ())
(DTypeSig true "readLintBaseline" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintBaseline")))))
(DFunDef false "readLintBaseline" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EApp (EApp (EVar "missingBaselineErr") (EVar "path")) (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "msg"))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "parseLintBaseline") (EVar "path")) (EVar "src")))))
(DTypeSig false "missingBaselineErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "missingBaselineErr" ((PVar "path") (PVar "msg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read lint baseline '")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))
(DTypeSig false "parseLintBaseline" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintBaseline")))))
(DFunDef false "parseLintBaseline" ((PVar "origin") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": not valid TOML: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EApp (EVar "tableEntries") (ELit (LString "entry"))) (EVar "doc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EVar "map") (ELam ((PVar "rows")) (EApp (EVar "LintBaseline") (EApp (EVar "reverseL") (EVar "rows"))))) (EApp (EApp (EApp (EApp (EApp (EVar "baselineRowsGo") (EVar "origin")) (ELit (LInt 0))) (EVar "entries")) (EApp (EVar "new") (ELit LUnit))) (EListLit))))))))
(DTypeSig false "baselineRowsGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Toml")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "BaselineRow")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "BaselineRow")))))))))
(DFunDef false "baselineRowsGo" ((PVar "origin") (PVar "i0") (PVar "entries0") (PVar "seen") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc"))) (clause ((PVar "i") (PCons (PVar "e") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EApp (EVar "baselineRowAt") (EVar "origin")) (EVar "i")) (EVar "e")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PVar "r")) () (EBlock (DoLet false false (PVar "rules") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EFieldAccess (EVar "r") "file")) (EVar "seen"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EVar "r") "rule")) (EVar "rules")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": duplicate row for '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "file"))) (ELit (LString "' / "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "rule"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EFieldAccess (EVar "r") "file")) (EBinOp "::" (EFieldAccess (EVar "r") "rule") (EVar "rules"))) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "r") (EVar "acc"))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "entries0")) (EVar "acc0"))))
(DTypeSig false "baselineRowAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Toml") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BaselineRow"))))))
(DFunDef false "baselineRowAt" ((PVar "origin") (PVar "i") (PVar "e")) (EMatch (ETuple (EApp (EApp (EVar "getString") (ELit (LString "file"))) (EVar "e")) (EApp (EApp (EVar "getString") (ELit (LString "rule"))) (EVar "e")) (EApp (EApp (EVar "getInt") (ELit (LString "count"))) (EVar "e"))) (arm (PTuple (PCon "Some" (PVar "f")) (PCon "Some" (PVar "r")) (PCon "Some" (PVar "c"))) () (EIf (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " has a negative count")))) (EApp (EVar "Ok") (ERecordCreate "BaselineRow" ((fa "file" (EVar "f")) (fa "rule" (EVar "r")) (fa "count" (EVar "c"))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " needs file, rule and count")))))))
(DTypeSig true "baselineKeyOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "baselineKeyOf" ((PVar "cwd") (PVar "target")) (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString "/")))) (EVar "target")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "cwd")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "target"))) (EVar "target")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "target")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "target"))) (EVar "target")) (EIf (EVar "otherwise") (EVar "target") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "baselineAllowed" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "baselineAllowed" ((PCon "LintBaseline" (PVar "rows")) (PVar "file") (PVar "rule")) (EApp (EApp (EApp (EVar "baselineAllowedGo") (EVar "rows")) (EVar "file")) (EVar "rule")))
(DTypeSig false "baselineAllowedGo" (TyFun (TyApp (TyCon "List") (TyCon "BaselineRow")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "baselineAllowedGo" ((PVar "rows0") (PVar "file") (PVar "rule")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "r") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "file") (EVar "file")) (EBinOp "==" (EFieldAccess (EVar "r") "rule") (EVar "rule"))) (EApp (EVar "Some") (EFieldAccess (EVar "r") "count")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "rows0"))))
(DTypeSig true "ruleCounts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "ruleCounts" ((PVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EApp (EApp (EVar "occurrencesOf") (EVar "r")) (EVar "names"))))) (EApp (EVar "sortUniqS") (EVar "names"))))
(DTypeSig false "occurrencesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "occurrencesOf" ((PVar "r") (PVar "names")) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "r")))) (EVar "names"))))
(DData Public "Overrun" () ((variant "Overrun" (ConNamed (field "rule" (TyCon "String")) (field "found" (TyCon "Int")) (field "allowed" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "Overrun")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Overrun" ((rf "rule" (PVar "$der$a0")) (rf "found" (PVar "$der$a1")) (rf "allowed" (PVar "$der$a2"))) false) (PRec "Overrun" ((rf "rule" (PVar "$der$b0")) (rf "found" (PVar "$der$b1")) (rf "allowed" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Overrun")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Overrun" ((rf "rule" (PVar "$der$a0")) (rf "found" (PVar "$der$a1")) (rf "allowed" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Overrun {")) (ELit (LString " rule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", found = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", allowed = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "baselineViolations" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Overrun"))))))
(DFunDef false "baselineViolations" ((PVar "base") (PVar "file") (PVar "names")) (EApp (EApp (EVar "filterList") (EVar "baselineViolated")) (EApp (EApp (EVar "map") (ELam ((PVar "rc")) (EApp (EApp (EApp (EVar "baselineCheckOne") (EVar "base")) (EVar "file")) (EVar "rc")))) (EApp (EVar "ruleCounts") (EVar "names")))))
(DTypeSig false "baselineCheckOne" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "Overrun")))))
(DFunDef false "baselineCheckOne" ((PVar "base") (PVar "file") (PTuple (PVar "rule") (PVar "n"))) (ERecordCreate "Overrun" ((fa "rule" (EVar "rule")) (fa "found" (EVar "n")) (fa "allowed" (EApp (EApp (EApp (EVar "baselineAllowed") (EVar "base")) (EVar "file")) (EVar "rule"))))))
(DTypeSig false "baselineViolated" (TyFun (TyCon "Overrun") (TyCon "Bool")))
(DFunDef false "baselineViolated" ((PVar "over")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp ">" (EFieldAccess (EVar "over") "found") (EVar "$sec$s")))) (EFieldAccess (EVar "over") "allowed")))
(DTypeSig true "baselineViolationLine" (TyFun (TyCon "String") (TyFun (TyCon "Overrun") (TyCon "String"))))
(DFunDef false "baselineViolationLine" ((PVar "file") (PRec "Overrun" ((rf "rule" None) (rf "found" None) (rf "allowed" None)) false)) (EBlock (DoLet false false (PVar "missed") (EMatch (EVar "allowed") (arm (PCon "None") () (ELit (LString "but no baseline row"))) (arm (PCon "Some" (PVar "n")) () (EBinOp "++" (EBinOp "++" (ELit (LString "exceed the baseline of ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "rule"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "found")))) (ELit (LString " finding(s) "))) (EApp (EVar "$core.display") (EVar "missed"))) (ELit (LString ""))))))
(DTypeSig true "baselineBustedRules" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "baselineBustedRules" ((PVar "base") (PVar "file") (PVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EVar "bustedRuleOf") (EVar "v")))) (EApp (EApp (EApp (EVar "baselineViolations") (EVar "base")) (EVar "file")) (EVar "names"))))
(DTypeSig false "bustedRuleOf" (TyFun (TyCon "Overrun") (TyCon "String")))
(DFunDef false "bustedRuleOf" ((PVar "over")) (EFieldAccess (EVar "over") "rule"))
(DTypeSig true "applyBaselineToFindings" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "applyBaselineToFindings" ((PVar "base") (PVar "file") (PVar "findings")) (EApp (EApp (EVar "applyFindingDeny") (EApp (EApp (EApp (EVar "baselineBustedRules") (EVar "base")) (EVar "file")) (EApp (EApp (EVar "map") (EVar "findingRuleOf")) (EVar "findings")))) (EVar "findings")))
(DTypeSig true "baselineDiagViolations" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Overrun"))))))
(DFunDef false "baselineDiagViolations" ((PVar "base") (PVar "file") (PVar "diags")) (EApp (EApp (EApp (EVar "baselineViolations") (EVar "base")) (EVar "file")) (EApp (EApp (EVar "map") (EVar "diagCodeOf")) (EVar "diags"))))
(DTypeSig true "applyBaselineToDiags" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "applyBaselineToDiags" ((PVar "base") (PVar "file") (PVar "diags")) (EApp (EApp (EVar "promoteDiags") (EApp (EApp (EApp (EVar "baselineBustedRules") (EVar "base")) (EVar "file")) (EApp (EApp (EVar "map") (EVar "diagCodeOf")) (EVar "diags")))) (EVar "diags")))
(DTypeSig true "findingRuleOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "findingRuleOf" ((PVar "f")) (EFieldAccess (EVar "f") "rule"))
(DTypeSig true "diagCodeOf" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "diagCodeOf" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild)) (EApp (EVar "diagIdText") (EVar "code")))
(DTypeSig true "promoteDiags" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "promoteDiags" ((PList) (PVar "diags")) (EVar "diags"))
(DFunDef false "promoteDiags" ((PVar "names") (PVar "diags")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EVar "promoteDiag") (EVar "names")) (EVar "d")))) (EVar "diags")))
(DTypeSig false "promoteDiag" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "Diag"))))
(DFunDef false "promoteDiag" ((PVar "names") (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") (PVar "others"))) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "diagIdText") (EVar "code"))) (EVar "names")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "renderLintBaseline" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "String")))
(DFunDef false "renderLintBaseline" ((PVar "perFile")) (EApp (EVar "stringConcat") (EListLit (EVar "baselineFileHeader") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "renderBaselineRow")) (EApp (EApp (EVar "sortOn") (EVar "baselineRowKey")) (EApp (EVar "baselineRowsOf") (EVar "perFile"))))) (ELit (LString "\n")))))
(DTypeSig true "baselineRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "BaselineRow"))))
(DFunDef false "baselineRowsOf" ((PVar "perFile")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "file") (PVar "names"))) (EApp (EApp (EVar "map") (EApp (EVar "baselineRowOf") (EVar "file"))) (EApp (EVar "ruleCounts") (EVar "names"))))) (EVar "perFile")))
(DTypeSig false "baselineRowOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "BaselineRow"))))
(DFunDef false "baselineRowOf" ((PVar "file") (PTuple (PVar "rule") (PVar "n"))) (ERecordCreate "BaselineRow" ((fa "file" (EVar "file")) (fa "rule" (EVar "rule")) (fa "count" (EVar "n")))))
(DTypeSig false "baselineRowKey" (TyFun (TyCon "BaselineRow") (TyCon "String")))
(DFunDef false "baselineRowKey" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "file"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "rule"))) (ELit (LString ""))))
(DTypeSig false "renderBaselineRow" (TyFun (TyCon "BaselineRow") (TyCon "String")))
(DFunDef false "renderBaselineRow" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[[entry]]\nfile = \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "file"))) (ELit (LString "\"\nrule = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "rule"))) (ELit (LString "\"\ncount = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "count")))) (ELit (LString "\n"))))
(DTypeSig false "isBaselineText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBaselineText" ((PVar "text")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "trim") (EVar "text")) (ELit (LString ""))) (EApp (EApp (EVar "holds") (ELit (LString "[[entry]]"))) (EVar "text"))) (EApp (EApp (EVar "holds") (EVar "baselineTitle")) (EVar "text"))))
(DTypeSig false "holdsBaseline" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "holdsBaseline" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "isBaselineText") (EVar "text"))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "writeBaseline" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeBaseline" ((PVar "out") (PVar "text")) (EIf (EBinOp "&&" (EApp (EVar "fileExists") (EVar "out")) (EApp (EVar "not") (EApp (EVar "holdsBaseline") (EVar "out")))) (EApp (EVar "Err") (ELit (LString "it is not a baseline `--write-baseline` wrote; name another file, or delete it first"))) (EApp (EApp (EVar "writeWhole") (EVar "out")) (EVar "text"))))
(DTypeSig false "baselineTitle" (TyCon "String"))
(DFunDef false "baselineTitle" () (ELit (LString "# lint finding-count baseline")))
(DTypeSig false "baselineFileHeader" (TyCon "String"))
(DFunDef false "baselineFileHeader" () (EApp (EVar "stringConcat") (EListLit (EVar "baselineTitle") (ELit (LString " — GENERATED, never hand-edited (#2619).\n")) (ELit (LString "#\n")) (ELit (LString "# One [[entry]] per (file, rule) with at least one finding: the number of\n")) (ELit (LString "# findings that file is currently ALLOWED for that rule.  A file may drop\n")) (ELit (LString "# below its count freely; exceeding it is an error, and so is having\n")) (ELit (LString "# findings for a rule with no row here at all.\n")) (ELit (LString "#\n")) (ELit (LString "# Enforced by .githooks/pre-commit (every baselined rule the registry lists, per staged file)\n")) (ELit (LString "# and by test/diff_compiler_lint_baseline.sh (whole tree, so --no-verify\n")) (ELit (LString "# cannot smuggle an increase past the hook).\n")) (ELit (LString "#\n")) (ELit (LString "# Regenerate from the repo root, never by hand:\n")) (ELit (LString "#\n")) (ELit (LString "#   sh test/diff_compiler_lint_baseline.sh --write\n")) (ELit (LString "#\n")) (ELit (LString "# Paths are relative to the directory `medaka lint` runs in (the repo root\n")) (ELit (LString "# for both consumers above).\n")) (ELit (LString "\n")))))
(DData Public "ExemptRow" () ((variant "ExemptRow" (ConNamed (field "exemptFile" (TyCon "String")) (field "exemptRules" (TyApp (TyCon "List") (TyCon "String"))) (field "exemptReason" (TyCon "String"))))) ())
(DData Public "LintExempt" () ((variant "LintExempt" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "ExemptRow"))))) ())
(DTypeSig true "noExempt" (TyCon "LintExempt"))
(DFunDef false "noExempt" () (EApp (EApp (EVar "LintExempt") (ELit (LString ""))) (EListLit)))
(DTypeSig true "readLintExempt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintExempt")))))))
(DFunDef false "readLintExempt" ((PVar "known") (PVar "cwd") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read lint exemption table '")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseLintExempt") (EVar "known")) (EVar "path")) (EVar "src"))) (ELam ((PVar "rows")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "exemptFile"))) (ELit (LString ""))))))) (EVar "rows")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EVar "LintExempt") (EVar "cwd")) (EVar "rows")))) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "exemptMissingFileErr") (EVar "path")) (EFieldAccess (EVar "r") "exemptFile"))))))))))
(DTypeSig true "exemptMissingFileErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "exemptMissingFileErr" ((PVar "origin") (PVar "file")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": row for '"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' names a file that does not exist"))))
(DTypeSig true "parseLintExempt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExemptRow")))))))
(DFunDef false "parseLintExempt" ((PVar "known") (PVar "origin") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": not valid TOML: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EApp (EVar "tableEntries") (ELit (LString "entry"))) (EVar "doc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EVar "map") (EVar "reverseL")) (EApp (EApp (EApp (EApp (EApp (EVar "exemptRowsGo") (EVar "known")) (EVar "origin")) (ELit (LInt 0))) (EVar "entries")) (EListLit))))))))
(DTypeSig false "exemptRowsGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Toml")) (TyFun (TyApp (TyCon "List") (TyCon "ExemptRow")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExemptRow")))))))))
(DFunDef false "exemptRowsGo" ((PVar "known") (PVar "origin") (PVar "i0") (PVar "entries0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc"))) (clause ((PVar "i") (PCons (PVar "e") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "exemptRowAt") (EVar "known")) (EVar "origin")) (EVar "i")) (EVar "e")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PVar "r")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "seen")) (EBinOp "==" (EFieldAccess (EVar "seen") "exemptFile") (EFieldAccess (EVar "r") "exemptFile")))) (EVar "acc")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": duplicate row for '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "exemptFile"))) (ELit (LString "'")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "r") (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "entries0")) (EVar "acc0"))))
(DTypeSig false "exemptRowAt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Toml") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExemptRow")))))))
(DFunDef false "exemptRowAt" ((PVar "known") (PVar "origin") (PVar "i") (PVar "e")) (EMatch (ETuple (EApp (EApp (EVar "getString") (ELit (LString "file"))) (EVar "e")) (EApp (EApp (EVar "getArray") (ELit (LString "rules"))) (EVar "e")) (EApp (EApp (EVar "getString") (ELit (LString "reason"))) (EVar "e"))) (arm (PTuple (PCon "Some" (PVar "f")) (PCon "Some" (PVar "rs")) (PCon "Some" (PVar "why"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkExemptRow") (EVar "known")) (EVar "origin")) (EVar "i")) (EVar "f")) (EVar "rs")) (EVar "why"))) (arm (PTuple (PCon "Some" (PVar "f")) PWild PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " ('"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "') needs file, rules and reason"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " needs file, rules and reason")))))))
(DTypeSig false "checkExemptRow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExemptRow")))))))))
(DFunDef false "checkExemptRow" ((PVar "known") (PVar "origin") (PVar "i") (PVar "f") (PVar "rs") (PVar "why")) (ELetGroup ((lgb "rowName" (clause () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " ('"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "') ")))))) (EIf (EBinOp "==" (EApp (EVar "trim") (EVar "why")) (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowName"))) (ELit (LString "has an empty reason")))) (EIf (EApp (EVar "isEmpty") (EVar "rs")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowName"))) (ELit (LString "names no rules")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "r")) (EVar "known"))))) (EVar "rs")) (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "ExemptRow" ((fa "exemptFile" (EVar "f")) (fa "exemptRules" (EVar "rs")) (fa "exemptReason" (EVar "why")))))) (arm (PVar "bad") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowName"))) (ELit (LString "names unknown rule "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString "")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "exemptRulesFor" (TyFun (TyCon "LintExempt") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "exemptRulesFor" ((PCon "LintExempt" (PVar "cwd") (PVar "rows")) (PVar "target")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "baselineKeyOf") (EVar "cwd")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "exemptFile") (EVar "key")))) (EVar "rows")) (arm (PCons (PVar "r") PWild) () (EFieldAccess (EVar "r") "exemptRules")) (arm (PList) () (EListLit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeWhole" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "diagIdText" false) (mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" true) (mem "applyFindingDeny" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "listLen" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "startsWith" false) (mem "sortUniqS" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "holds") (mem "trim" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "getOr" false))))
(DUse false (UseGroup ("toml") ((mem "Toml" false) (mem "parse" false) (mem "getArray" false) (mem "getString" false) (mem "getInt" false) (mem "tableEntries" false))))
(DData Public "BaselineRow" () ((variant "BaselineRow" (ConNamed (field "file" (TyCon "String")) (field "rule" (TyCon "String")) (field "count" (TyCon "Int"))))) ())
(DData Public "LintBaseline" () ((variant "LintBaseline" (ConPos (TyApp (TyCon "List") (TyCon "BaselineRow"))))) ())
(DTypeSig true "readLintBaseline" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintBaseline")))))
(DFunDef false "readLintBaseline" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EApp (EApp (EVar "missingBaselineErr") (EVar "path")) (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "msg"))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "parseLintBaseline") (EVar "path")) (EVar "src")))))
(DTypeSig false "missingBaselineErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "missingBaselineErr" ((PVar "path") (PVar "msg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read lint baseline '")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))
(DTypeSig false "parseLintBaseline" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintBaseline")))))
(DFunDef false "parseLintBaseline" ((PVar "origin") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": not valid TOML: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EApp (EVar "tableEntries") (ELit (LString "entry"))) (EVar "doc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "rows")) (EApp (EVar "LintBaseline") (EApp (EVar "reverseL") (EVar "rows"))))) (EApp (EApp (EApp (EApp (EApp (EVar "baselineRowsGo") (EVar "origin")) (ELit (LInt 0))) (EVar "entries")) (EApp (EVar "new") (ELit LUnit))) (EListLit))))))))
(DTypeSig false "baselineRowsGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Toml")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "BaselineRow")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "BaselineRow")))))))))
(DFunDef false "baselineRowsGo" ((PVar "origin") (PVar "i0") (PVar "entries0") (PVar "seen") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc"))) (clause ((PVar "i") (PCons (PVar "e") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EApp (EVar "baselineRowAt") (EVar "origin")) (EVar "i")) (EVar "e")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PVar "r")) () (EBlock (DoLet false false (PVar "rules") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EFieldAccess (EVar "r") "file")) (EVar "seen"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EVar "r") "rule")) (EVar "rules")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": duplicate row for '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "file"))) (ELit (LString "' / "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "rule"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EFieldAccess (EVar "r") "file")) (EBinOp "::" (EFieldAccess (EVar "r") "rule") (EVar "rules"))) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "r") (EVar "acc"))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "entries0")) (EVar "acc0"))))
(DTypeSig false "baselineRowAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Toml") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BaselineRow"))))))
(DFunDef false "baselineRowAt" ((PVar "origin") (PVar "i") (PVar "e")) (EMatch (ETuple (EApp (EApp (EVar "getString") (ELit (LString "file"))) (EVar "e")) (EApp (EApp (EVar "getString") (ELit (LString "rule"))) (EVar "e")) (EApp (EApp (EVar "getInt") (ELit (LString "count"))) (EVar "e"))) (arm (PTuple (PCon "Some" (PVar "f")) (PCon "Some" (PVar "r")) (PCon "Some" (PVar "c"))) () (EIf (EBinOp "<" (EVar "c") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " has a negative count")))) (EApp (EVar "Ok") (ERecordCreate "BaselineRow" ((fa "file" (EVar "f")) (fa "rule" (EVar "r")) (fa "count" (EVar "c"))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " needs file, rule and count")))))))
(DTypeSig true "baselineKeyOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "baselineKeyOf" ((PVar "cwd") (PVar "target")) (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString "/")))) (EVar "target")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "cwd")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "target"))) (EVar "target")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "target")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "target"))) (EVar "target")) (EIf (EVar "otherwise") (EVar "target") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "baselineAllowed" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "baselineAllowed" ((PCon "LintBaseline" (PVar "rows")) (PVar "file") (PVar "rule")) (EApp (EApp (EApp (EVar "baselineAllowedGo") (EVar "rows")) (EVar "file")) (EVar "rule")))
(DTypeSig false "baselineAllowedGo" (TyFun (TyApp (TyCon "List") (TyCon "BaselineRow")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "baselineAllowedGo" ((PVar "rows0") (PVar "file") (PVar "rule")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "r") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "file") (EVar "file")) (EBinOp "==" (EFieldAccess (EVar "r") "rule") (EVar "rule"))) (EApp (EVar "Some") (EFieldAccess (EVar "r") "count")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "rows0"))))
(DTypeSig true "ruleCounts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "ruleCounts" ((PVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EApp (EApp (EVar "occurrencesOf") (EVar "r")) (EVar "names"))))) (EApp (EVar "sortUniqS") (EVar "names"))))
(DTypeSig false "occurrencesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "occurrencesOf" ((PVar "r") (PVar "names")) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "r")))) (EVar "names"))))
(DData Public "Overrun" () ((variant "Overrun" (ConNamed (field "rule" (TyCon "String")) (field "found" (TyCon "Int")) (field "allowed" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "Overrun")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Overrun" ((rf "rule" (PVar "$der$a0")) (rf "found" (PVar "$der$a1")) (rf "allowed" (PVar "$der$a2"))) false) (PRec "Overrun" ((rf "rule" (PVar "$der$b0")) (rf "found" (PVar "$der$b1")) (rf "allowed" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Overrun")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Overrun" ((rf "rule" (PVar "$der$a0")) (rf "found" (PVar "$der$a1")) (rf "allowed" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Overrun {")) (ELit (LString " rule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", found = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", allowed = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "baselineViolations" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Overrun"))))))
(DFunDef false "baselineViolations" ((PVar "base") (PVar "file") (PVar "names")) (EApp (EApp (EVar "filterList") (EVar "baselineViolated")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rc")) (EApp (EApp (EApp (EVar "baselineCheckOne") (EVar "base")) (EVar "file")) (EVar "rc")))) (EApp (EVar "ruleCounts") (EVar "names")))))
(DTypeSig false "baselineCheckOne" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "Overrun")))))
(DFunDef false "baselineCheckOne" ((PVar "base") (PVar "file") (PTuple (PVar "rule") (PVar "n"))) (ERecordCreate "Overrun" ((fa "rule" (EVar "rule")) (fa "found" (EVar "n")) (fa "allowed" (EApp (EApp (EApp (EVar "baselineAllowed") (EVar "base")) (EVar "file")) (EVar "rule"))))))
(DTypeSig false "baselineViolated" (TyFun (TyCon "Overrun") (TyCon "Bool")))
(DFunDef false "baselineViolated" ((PVar "over")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp ">" (EFieldAccess (EVar "over") "found") (EVar "$sec$s")))) (EFieldAccess (EVar "over") "allowed")))
(DTypeSig true "baselineViolationLine" (TyFun (TyCon "String") (TyFun (TyCon "Overrun") (TyCon "String"))))
(DFunDef false "baselineViolationLine" ((PVar "file") (PRec "Overrun" ((rf "rule" None) (rf "found" None) (rf "allowed" None)) false)) (EBlock (DoLet false false (PVar "missed") (EMatch (EVar "allowed") (arm (PCon "None") () (ELit (LString "but no baseline row"))) (arm (PCon "Some" (PVar "n")) () (EBinOp "++" (EBinOp "++" (ELit (LString "exceed the baseline of ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "rule"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "found")))) (ELit (LString " finding(s) "))) (EApp (EVar "$core.display") (EVar "missed"))) (ELit (LString ""))))))
(DTypeSig true "baselineBustedRules" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "baselineBustedRules" ((PVar "base") (PVar "file") (PVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EVar "bustedRuleOf") (EVar "v")))) (EApp (EApp (EApp (EVar "baselineViolations") (EVar "base")) (EVar "file")) (EVar "names"))))
(DTypeSig false "bustedRuleOf" (TyFun (TyCon "Overrun") (TyCon "String")))
(DFunDef false "bustedRuleOf" ((PVar "over")) (EFieldAccess (EVar "over") "rule"))
(DTypeSig true "applyBaselineToFindings" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "applyBaselineToFindings" ((PVar "base") (PVar "file") (PVar "findings")) (EApp (EApp (EVar "applyFindingDeny") (EApp (EApp (EApp (EVar "baselineBustedRules") (EVar "base")) (EVar "file")) (EApp (EApp (EMethodRef "map") (EVar "findingRuleOf")) (EVar "findings")))) (EVar "findings")))
(DTypeSig true "baselineDiagViolations" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Overrun"))))))
(DFunDef false "baselineDiagViolations" ((PVar "base") (PVar "file") (PVar "diags")) (EApp (EApp (EApp (EVar "baselineViolations") (EVar "base")) (EVar "file")) (EApp (EApp (EMethodRef "map") (EVar "diagCodeOf")) (EVar "diags"))))
(DTypeSig true "applyBaselineToDiags" (TyFun (TyCon "LintBaseline") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "applyBaselineToDiags" ((PVar "base") (PVar "file") (PVar "diags")) (EApp (EApp (EVar "promoteDiags") (EApp (EApp (EApp (EVar "baselineBustedRules") (EVar "base")) (EVar "file")) (EApp (EApp (EMethodRef "map") (EVar "diagCodeOf")) (EVar "diags")))) (EVar "diags")))
(DTypeSig true "findingRuleOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "findingRuleOf" ((PVar "f")) (EFieldAccess (EVar "f") "rule"))
(DTypeSig true "diagCodeOf" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "diagCodeOf" ((PCon "Diag" PWild (PVar "code") PWild PWild PWild PWild PWild)) (EApp (EVar "diagIdText") (EVar "code")))
(DTypeSig true "promoteDiags" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "promoteDiags" ((PList) (PVar "diags")) (EVar "diags"))
(DFunDef false "promoteDiags" ((PVar "names") (PVar "diags")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EVar "promoteDiag") (EVar "names")) (EVar "d")))) (EVar "diags")))
(DTypeSig false "promoteDiag" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "Diag"))))
(DFunDef false "promoteDiag" ((PVar "names") (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") (PVar "others"))) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "diagIdText") (EVar "code"))) (EVar "names")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "others")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "renderLintBaseline" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "String")))
(DFunDef false "renderLintBaseline" ((PVar "perFile")) (EApp (EVar "stringConcat") (EListLit (EVar "baselineFileHeader") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "renderBaselineRow")) (EApp (EApp (EVar "sortOn") (EVar "baselineRowKey")) (EApp (EVar "baselineRowsOf") (EVar "perFile"))))) (ELit (LString "\n")))))
(DTypeSig true "baselineRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "BaselineRow"))))
(DFunDef false "baselineRowsOf" ((PVar "perFile")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "file") (PVar "names"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "baselineRowOf") (EVar "file"))) (EApp (EVar "ruleCounts") (EVar "names"))))) (EVar "perFile")))
(DTypeSig false "baselineRowOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "BaselineRow"))))
(DFunDef false "baselineRowOf" ((PVar "file") (PTuple (PVar "rule") (PVar "n"))) (ERecordCreate "BaselineRow" ((fa "file" (EVar "file")) (fa "rule" (EVar "rule")) (fa "count" (EVar "n")))))
(DTypeSig false "baselineRowKey" (TyFun (TyCon "BaselineRow") (TyCon "String")))
(DFunDef false "baselineRowKey" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "file"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "rule"))) (ELit (LString ""))))
(DTypeSig false "renderBaselineRow" (TyFun (TyCon "BaselineRow") (TyCon "String")))
(DFunDef false "renderBaselineRow" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[[entry]]\nfile = \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "file"))) (ELit (LString "\"\nrule = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "rule"))) (ELit (LString "\"\ncount = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "count")))) (ELit (LString "\n"))))
(DTypeSig false "isBaselineText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBaselineText" ((PVar "text")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "trim") (EVar "text")) (ELit (LString ""))) (EApp (EApp (EVar "holds") (ELit (LString "[[entry]]"))) (EVar "text"))) (EApp (EApp (EVar "holds") (EVar "baselineTitle")) (EVar "text"))))
(DTypeSig false "holdsBaseline" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "holdsBaseline" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "isBaselineText") (EVar "text"))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "writeBaseline" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeBaseline" ((PVar "out") (PVar "text")) (EIf (EBinOp "&&" (EApp (EVar "fileExists") (EVar "out")) (EApp (EVar "not") (EApp (EVar "holdsBaseline") (EVar "out")))) (EApp (EVar "Err") (ELit (LString "it is not a baseline `--write-baseline` wrote; name another file, or delete it first"))) (EApp (EApp (EVar "writeWhole") (EVar "out")) (EVar "text"))))
(DTypeSig false "baselineTitle" (TyCon "String"))
(DFunDef false "baselineTitle" () (ELit (LString "# lint finding-count baseline")))
(DTypeSig false "baselineFileHeader" (TyCon "String"))
(DFunDef false "baselineFileHeader" () (EApp (EVar "stringConcat") (EListLit (EVar "baselineTitle") (ELit (LString " — GENERATED, never hand-edited (#2619).\n")) (ELit (LString "#\n")) (ELit (LString "# One [[entry]] per (file, rule) with at least one finding: the number of\n")) (ELit (LString "# findings that file is currently ALLOWED for that rule.  A file may drop\n")) (ELit (LString "# below its count freely; exceeding it is an error, and so is having\n")) (ELit (LString "# findings for a rule with no row here at all.\n")) (ELit (LString "#\n")) (ELit (LString "# Enforced by .githooks/pre-commit (every baselined rule the registry lists, per staged file)\n")) (ELit (LString "# and by test/diff_compiler_lint_baseline.sh (whole tree, so --no-verify\n")) (ELit (LString "# cannot smuggle an increase past the hook).\n")) (ELit (LString "#\n")) (ELit (LString "# Regenerate from the repo root, never by hand:\n")) (ELit (LString "#\n")) (ELit (LString "#   sh test/diff_compiler_lint_baseline.sh --write\n")) (ELit (LString "#\n")) (ELit (LString "# Paths are relative to the directory `medaka lint` runs in (the repo root\n")) (ELit (LString "# for both consumers above).\n")) (ELit (LString "\n")))))
(DData Public "ExemptRow" () ((variant "ExemptRow" (ConNamed (field "exemptFile" (TyCon "String")) (field "exemptRules" (TyApp (TyCon "List") (TyCon "String"))) (field "exemptReason" (TyCon "String"))))) ())
(DData Public "LintExempt" () ((variant "LintExempt" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "ExemptRow"))))) ())
(DTypeSig true "noExempt" (TyCon "LintExempt"))
(DFunDef false "noExempt" () (EApp (EApp (EVar "LintExempt") (ELit (LString ""))) (EListLit)))
(DTypeSig true "readLintExempt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LintExempt")))))))
(DFunDef false "readLintExempt" ((PVar "known") (PVar "cwd") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read lint exemption table '")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "msg")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseLintExempt") (EVar "known")) (EVar "path")) (EVar "src"))) (ELam ((PVar "rows")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "exemptFile"))) (ELit (LString ""))))))) (EVar "rows")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EVar "LintExempt") (EVar "cwd")) (EVar "rows")))) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "exemptMissingFileErr") (EVar "path")) (EFieldAccess (EVar "r") "exemptFile"))))))))))
(DTypeSig true "exemptMissingFileErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "exemptMissingFileErr" ((PVar "origin") (PVar "file")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": row for '"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' names a file that does not exist"))))
(DTypeSig true "parseLintExempt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExemptRow")))))))
(DFunDef false "parseLintExempt" ((PVar "known") (PVar "origin") (PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": not valid TOML: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EApp (EVar "tableEntries") (ELit (LString "entry"))) (EVar "doc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EMethodRef "map") (EVar "reverseL")) (EApp (EApp (EApp (EApp (EApp (EVar "exemptRowsGo") (EVar "known")) (EVar "origin")) (ELit (LInt 0))) (EVar "entries")) (EListLit))))))))
(DTypeSig false "exemptRowsGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Toml")) (TyFun (TyApp (TyCon "List") (TyCon "ExemptRow")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ExemptRow")))))))))
(DFunDef false "exemptRowsGo" ((PVar "known") (PVar "origin") (PVar "i0") (PVar "entries0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc"))) (clause ((PVar "i") (PCons (PVar "e") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "exemptRowAt") (EVar "known")) (EVar "origin")) (EVar "i")) (EVar "e")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PVar "r")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "seen")) (EBinOp "==" (EFieldAccess (EVar "seen") "exemptFile") (EFieldAccess (EVar "r") "exemptFile")))) (EVar "acc")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": duplicate row for '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "exemptFile"))) (ELit (LString "'")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "r") (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "entries0")) (EVar "acc0"))))
(DTypeSig false "exemptRowAt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Toml") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExemptRow")))))))
(DFunDef false "exemptRowAt" ((PVar "known") (PVar "origin") (PVar "i") (PVar "e")) (EMatch (ETuple (EApp (EApp (EVar "getString") (ELit (LString "file"))) (EVar "e")) (EApp (EApp (EVar "getArray") (ELit (LString "rules"))) (EVar "e")) (EApp (EApp (EVar "getString") (ELit (LString "reason"))) (EVar "e"))) (arm (PTuple (PCon "Some" (PVar "f")) (PCon "Some" (PVar "rs")) (PCon "Some" (PVar "why"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkExemptRow") (EVar "known")) (EVar "origin")) (EVar "i")) (EVar "f")) (EVar "rs")) (EVar "why"))) (arm (PTuple (PCon "Some" (PVar "f")) PWild PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " ('"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "') needs file, rules and reason"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " needs file, rules and reason")))))))
(DTypeSig false "checkExemptRow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExemptRow")))))))))
(DFunDef false "checkExemptRow" ((PVar "known") (PVar "origin") (PVar "i") (PVar "f") (PVar "rs") (PVar "why")) (ELetGroup ((lgb "rowName" (clause () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": [[entry]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " ('"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "') ")))))) (EIf (EBinOp "==" (EApp (EVar "trim") (EVar "why")) (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowName"))) (ELit (LString "has an empty reason")))) (EIf (EApp (EMethodRef "isEmpty") (EVar "rs")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowName"))) (ELit (LString "names no rules")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "r")) (EVar "known"))))) (EVar "rs")) (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "ExemptRow" ((fa "exemptFile" (EVar "f")) (fa "exemptRules" (EVar "rs")) (fa "exemptReason" (EVar "why")))))) (arm (PVar "bad") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowName"))) (ELit (LString "names unknown rule "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "bad")))) (ELit (LString "")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "exemptRulesFor" (TyFun (TyCon "LintExempt") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "exemptRulesFor" ((PCon "LintExempt" (PVar "cwd") (PVar "rows")) (PVar "target")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "baselineKeyOf") (EVar "cwd")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "exemptFile") (EVar "key")))) (EVar "rows")) (arm (PCons (PVar "r") PWild) () (EFieldAccess (EVar "r") "exemptRules")) (arm (PList) () (EListLit))))))
