# META
source_lines=284
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_changed.mdk — `medaka lint --changed`: the findings a change
-- added, and no others.
--
-- Each changed file is linted as it is and as the commit has it, and a finding of the
-- first that the second has too is dropped.  Two findings are the same one when the
-- rule and the text of the line agree and the message says nothing new, so code that
-- only moved adds nothing, and a line the change rewrote counts as added.  The rules
-- that compare files (`allProjectRules`) are asked twice as well, over every file of
-- the tree the change is in, once with the changed files as they are and once as they
-- were; there the file stands for the line.

import array.{fromList, get as arrayGet}
import driver.search_roots.{findProjectRoot}
import driver.source_read.{readVerbTarget}
import driver.diag_text.{ppDiagCliSrc}
import driver.diagnostics.{Severity(..)}
import driver.parse_failures.{parseFailureDiags}
import frontend.ast.{Loc(..)}
import frontend.parser.{ParseError}
import hash_map.{HashMap, get, insertInPlace, new}
import list.{partition, sortOn, unique}
import string.{split, trim}
import support.path.{canonicalOrSelf, dirOf}
import support.util.{contains, gitAsksOnly, listLen, splitNl}
import tools.lint.{
  Finding(..), ProjectRule(..), allProjectRules, isFindingError,
  projectRuleSelected
}
import tools.lint_baseline.{Overrun(..), baselineKeyOf}
import tools.lint_cache.{LintEntry(..), storeEntries}
import tools.lint_cmd.{
  LintRun(..), Overruns(..), entryOfFile, fileDisabledFor, holdsGated,
  locFileOf, namedPaths, printFindings, projectFindings, ratcheted,
  reportBaselineViolations, reportProjectFindings, reportedFindings
}
import tools.lint_settings.{
  LintSettings(..), settingsFile, settingsLeavingOut, settingsOf
}
import tools.mcp_changed.{changedFiles, sourcesUnder}
import tools.repo_listing.{Base(..), changeUnknown}

-- The `.mdk` files under the working directory that differ from [ctBase] or that
-- git does not track: those to lint, and those a settings file
-- leaves outside.
public export data ChangedTargets = ChangedTargets {
  ctBase : Base,
  ctLinted : List String,
  ctOutside : List String,
}

export
changedTargets : Option String -> <IO> Result String ChangedTargets
changedTargets since = do
  (base, files) <- mapErr
    (changeUnknown since "medaka lint <path>...")
    (changedFiles "." since)
  let (outside, linted) = partition isLeftOut files
  Ok ChangedTargets { ctBase = base, ctLinted = linted, ctOutside = outside }

isLeftOut : String -> <IO> Bool
isLeftOut path = isSome (settingsLeavingOut path)

-- One changed file as it is and as the commit has it, where each could be read and
-- parsed, and whether an error was reported for it.
data Compared = Compared {
  now : Option LintEntry,
  before : Option LintEntry,
  addedCount : Int,
  hasError : Bool,
}

-- Prints what the change added and a line that counts it.  Whether any of it is an
-- error.
export
lintChanged : LintRun -> Option (String, String) -> ChangedTargets -> <IO> Bool
lintChanged run cacheCtx targets =
  let compared =
    map (compareFile run cacheCtx targets.ctBase.bsTree) targets.ctLinted
  let (around, crossing) =
    if projectRuleSelected run.lrOnly run.lrDisable then
      addedBetweenFiles run cacheCtx targets.ctLinted compared
    else
      ([], [])
  let crossError = reportProjectFindings crossing
  match cacheCtx
    Some (cacheDir, stamp) =>
      storeEntries cacheDir stamp (filterMap (c => c.now) compared ++ around)
    None => ()
  let added = sum (map (c => c.addedCount) compared) + listLen crossing
  putStrLn (summaryLine targets added)
  crossError || any (c => c.hasError) compared

summaryLine : ChangedTargets -> Int -> String
summaryLine targets added =
  let files = listLen targets.ctLinted
  let base = targets.ctBase
  let against =
    if base.bsUnborn then
      "\{base.bsName}, the repository having no commit yet"
    else
      base.bsName
  let linted =
    "\{intToString files} changed file(s) linted against \{against}: \{intToString added} finding(s) added"
  match targets.ctOutside
    [] => linted
    outside =>
      "\{linted}\nnot linted, since \{settingsFile} leaves them outside: \{namedPaths outside}"

-- ── one file ────────────────────────────────────────────────────────────────

compareFile : LintRun ->
  Option (String, String) ->
  String ->
  String ->
  <IO> Compared
compareFile run cacheCtx since path = match readVerbTarget "lint" path
  Err why =>
    ePutStrLn why
    unread
  Ok src => match entryAsAsked run cacheCtx path src
    Err e =>
      each
        (d => ePutStrLn (ppDiagCliSrc src path d))
        (parseFailureDiags path src e)
      unread
    Ok now =>
      let forFile =
        { run | lrDisable = run.lrDisable ++ fileDisabledFor run path }
      let old = textAt since path
      let before =
        andThen old (text => toOption (entryAsAsked run None path text))
      let (found, overruns) =
        ratcheted forFile path (reportedFindings forFile now)
      let earlier = option [] (reportedFindings forFile) before
      let added =
        addedFindings
          (lineTextOf src)
          (lineTextOf (optionOr "" old))
          found
          earlier
      let rules = map ruleOf added
      reportBaselineViolations
        overruns.key
        (filter (over => contains over.rule rules) overruns.found)
      printFindings True path src added
      Compared {
        now = Some now,
        before = before,
        addedCount = listLen added,
        hasError = any isFindingError added,
      }

unread : Compared
unread = Compared { now = None, before = None, addedCount = 0, hasError = True }

entryAsAsked : LintRun ->
  Option (String, String) ->
  String ->
  String ->
  <IO> Result ParseError LintEntry
entryAsAsked run cacheCtx path src =
  entryOfFile
    run.lrIndex
    cacheCtx
    run.lrDisable
    run.lrOnly
    (projectRuleSelected run.lrOnly run.lrDisable)
    path
    src

-- The text of [path] in the commit or tree [since], or `None` for a file it does not have.
textAt : String -> String -> <IO> Option String
textAt since path =
  let asked = gitAsksOnly ++ ["cat-file", "blob", "\{since}:./\{path}"]
  match runCommand "git" asked
    Ok (0, text, _) => Some text
    _ => None

lineTextOf : String -> Finding -> String
lineTextOf src =
  let lines = fromList (splitNl src)
  f => match f.loc
    Some (Loc _ line _ _ _) => trim (optionOr "" (arrayGet (line - 1) lines))
    None => ""

ruleOf : Finding -> String
ruleOf f = f.rule

-- ── between files ───────────────────────────────────────────────────────────

-- The entries of the unchanged files around the change, and the findings of the
-- project rules that it added.
addedBetweenFiles : LintRun ->
  Option (String, String) ->
  List String ->
  List Compared ->
  <IO> (List LintEntry, List Finding)
addedBetweenFiles run cacheCtx changed compared =
  let around = filterMap (entryAround run cacheCtx) (unchangedAround changed)
  let found = projectFindings run (filterMap (c => c.now) compared ++ around)
  let earlier =
    projectFindings run (filterMap (c => c.before) compared ++ around)
  let added = addedFindings fileOf fileOf found earlier
  (around, map (heldToGate run) added)

heldToGate : LintRun -> Finding -> <IO> Finding
heldToGate run f =
  if holdsGated run (fileOf f) then { f | severity = SevError } else f

fileOf : Finding -> String
fileOf f = locFileOf f.loc

-- The files that git lists in the trees the [changed] files are in, without those
-- files and those a settings file leaves outside.  A file's tree is what its settings
-- file holds, else its project; a file with neither is compared with no other.
unchangedAround : List String -> <IO> List String
unchangedAround changed =
  let cwd = canonicalOrSelf "."
  let isChanged = new ()
  each (path => insertInPlace (canonicalOrSelf path) () isChanged) changed
  let listed root = resultOr [] (sourcesUnder root)
  unique (filterMap treeOf changed)
    |> flatMap listed
    |> filter (path => isNone (get path isChanged) && not (isLeftOut path))
    |> map (baselineKeyOf cwd)

treeOf : String -> <IO> Option String
treeOf path = match settingsOf path
  Ok (Some settings) => Some settings.lsRoot
  _ => findProjectRoot (dirOf (canonicalOrSelf path))

-- An unchanged file's summaries, and with a cache every finding of it, which the
-- cache holds with them.  A file that cannot be read or parsed has none.
entryAround : LintRun ->
  Option (String, String) ->
  String ->
  <IO> Option LintEntry
entryAround run cacheCtx path = match readFile path
  Err _ => None
  Ok src =>
    let only =
      filter (n => isEmpty run.lrOnly || contains n run.lrOnly) projectRuleNames
    toOption (entryOfFile run.lrIndex cacheCtx run.lrDisable only True path src)

projectRuleNames : List String
projectRuleNames = map ((r : ProjectRule) => r.name) allProjectRules

-- ── what was added ──────────────────────────────────────────────────────────

-- The findings of [after] that none of [before] accounts for.  One accounts for one:
-- it has the rule and the place, given by [placeAfter] and [placeBefore], and every
-- word of the message, so a group of copies that lost a member is not a new group.
addedFindings : (Finding -> String) ->
  (Finding -> String) ->
  List Finding ->
  List Finding ->
  List Finding
addedFindings placeAfter placeBefore after before =
  let left = new ()
  let keyBy place f = "\{f.rule}\t\{place f}"
  each
    (f =>
      let key = keyBy placeBefore f
      insertInPlace key (wordsOf f :: optionOr [] (get key left)) left)
    before
  filter (f => not (accountedFor (keyBy placeAfter f) (wordsOf f) left)) after

-- Takes the shortest message that has the [words] out of those [left] under [key].
accountedFor : String ->
  List String ->
  HashMap String (List (List String)) ->
  Bool
accountedFor key words left =
  let messages = sortOn listLen (optionOr [] (get key left))
  let (having, others) =
    partition (m => all (word => contains word m) words) messages
  match having
    [] => False
    _ :: rest =>
      insertInPlace key (rest ++ others) left
      True

wordsOf : Finding -> List String
wordsOf f = filter (/= "") (flatMap (split ",") (split " " f.message))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "get" false "arrayGet"))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readVerbTarget" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliSrc" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false) (mem "insertInPlace" false) (mem "new" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortOn" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "gitAsksOnly" false) (mem "listLen" false) (mem "splitNl" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" true) (mem "ProjectRule" true) (mem "allProjectRules" false) (mem "isFindingError" false) (mem "projectRuleSelected" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "Overrun" true) (mem "baselineKeyOf" false))))
(DUse false (UseGroup ("tools" "lint_cache") ((mem "LintEntry" true) (mem "storeEntries" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "LintRun" true) (mem "Overruns" true) (mem "entryOfFile" false) (mem "fileDisabledFor" false) (mem "holdsGated" false) (mem "locFileOf" false) (mem "namedPaths" false) (mem "printFindings" false) (mem "projectFindings" false) (mem "ratcheted" false) (mem "reportBaselineViolations" false) (mem "reportProjectFindings" false) (mem "reportedFindings" false))))
(DUse false (UseGroup ("tools" "lint_settings") ((mem "LintSettings" true) (mem "settingsFile" false) (mem "settingsLeavingOut" false) (mem "settingsOf" false))))
(DUse false (UseGroup ("tools" "mcp_changed") ((mem "changedFiles" false) (mem "sourcesUnder" false))))
(DUse false (UseGroup ("tools" "repo_listing") ((mem "Base" true) (mem "changeUnknown" false))))
(DData Public "ChangedTargets" () ((variant "ChangedTargets" (ConNamed (field "ctBase" (TyCon "Base")) (field "ctLinted" (TyApp (TyCon "List") (TyCon "String"))) (field "ctOutside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "changedTargets" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ChangedTargets")))))
(DFunDef false "changedTargets" ((PVar "since")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "changeUnknown") (EVar "since")) (ELit (LString "medaka lint <path>...")))) (EApp (EApp (EVar "changedFiles") (ELit (LString "."))) (EVar "since")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "base") (PVar "files")) () (ELet false (PTuple (PVar "outside") (PVar "linted")) (EApp (EApp (EVar "partition") (EVar "isLeftOut")) (EVar "files")) (EApp (EVar "Ok") (ERecordCreate "ChangedTargets" ((fa "ctBase" (EVar "base")) (fa "ctLinted" (EVar "linted")) (fa "ctOutside" (EVar "outside")))))))))))
(DTypeSig false "isLeftOut" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLeftOut" ((PVar "path")) (EApp (EVar "isSome") (EApp (EVar "settingsLeavingOut") (EVar "path"))))
(DData Private "Compared" () ((variant "Compared" (ConNamed (field "now" (TyApp (TyCon "Option") (TyCon "LintEntry"))) (field "before" (TyApp (TyCon "Option") (TyCon "LintEntry"))) (field "addedCount" (TyCon "Int")) (field "hasError" (TyCon "Bool"))))) ())
(DTypeSig true "lintChanged" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "ChangedTargets") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "lintChanged" ((PVar "run") (PVar "cacheCtx") (PVar "targets")) (EBlock (DoLet false false (PVar "compared") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "compareFile") (EVar "run")) (EVar "cacheCtx")) (EFieldAccess (EFieldAccess (EVar "targets") "ctBase") "bsTree"))) (EFieldAccess (EVar "targets") "ctLinted"))) (DoLet false false (PTuple (PVar "around") (PVar "crossing")) (EIf (EApp (EApp (EVar "projectRuleSelected") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable")) (EApp (EApp (EApp (EApp (EVar "addedBetweenFiles") (EVar "run")) (EVar "cacheCtx")) (EFieldAccess (EVar "targets") "ctLinted")) (EVar "compared")) (ETuple (EListLit) (EListLit)))) (DoLet false false (PVar "crossError") (EApp (EVar "reportProjectFindings") (EVar "crossing"))) (DoExpr (EMatch (EVar "cacheCtx") (arm (PCon "Some" (PTuple (PVar "cacheDir") (PVar "stamp"))) () (EApp (EApp (EApp (EVar "storeEntries") (EVar "cacheDir")) (EVar "stamp")) (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "now"))) (EVar "compared")) (EVar "around")))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "added") (EBinOp "+" (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "addedCount"))) (EVar "compared"))) (EApp (EVar "listLen") (EVar "crossing")))) (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "summaryLine") (EVar "targets")) (EVar "added")))) (DoExpr (EBinOp "||" (EVar "crossError") (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "hasError"))) (EVar "compared"))))))
(DTypeSig false "summaryLine" (TyFun (TyCon "ChangedTargets") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "summaryLine" ((PVar "targets") (PVar "added")) (EBlock (DoLet false false (PVar "files") (EApp (EVar "listLen") (EFieldAccess (EVar "targets") "ctLinted"))) (DoLet false false (PVar "base") (EFieldAccess (EVar "targets") "ctBase")) (DoLet false false (PVar "against") (EIf (EFieldAccess (EVar "base") "bsUnborn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "base") "bsName"))) (ELit (LString ", the repository having no commit yet"))) (EFieldAccess (EVar "base") "bsName"))) (DoLet false false (PVar "linted") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "files")))) (ELit (LString " changed file(s) linted against "))) (EApp (EVar "$core.display") (EVar "against"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "added")))) (ELit (LString " finding(s) added")))) (DoExpr (EMatch (EFieldAccess (EVar "targets") "ctOutside") (arm (PList) () (EVar "linted")) (arm (PVar "outside") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "linted"))) (ELit (LString "\nnot linted, since "))) (EApp (EVar "$core.display") (EVar "settingsFile"))) (ELit (LString " leaves them outside: "))) (EApp (EVar "$core.display") (EApp (EVar "namedPaths") (EVar "outside")))) (ELit (LString ""))))))))
(DTypeSig false "compareFile" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Compared")))))))
(DFunDef false "compareFile" ((PVar "run") (PVar "cacheCtx") (PVar "since") (PVar "path")) (EMatch (EApp (EApp (EVar "readVerbTarget") (ELit (LString "lint"))) (EVar "path")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "why"))) (DoExpr (EVar "unread")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EApp (EApp (EVar "entryAsAsked") (EVar "run")) (EVar "cacheCtx")) (EVar "path")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path")) (EVar "d"))))) (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "path")) (EVar "src")) (EVar "e")))) (DoExpr (EVar "unread")))) (arm (PCon "Ok" (PVar "now")) () (EBlock (DoLet false false (PVar "forFile") (ERecordUpdate (EVar "run") ((fa "lrDisable" (EBinOp "++" (EFieldAccess (EVar "run") "lrDisable") (EApp (EApp (EVar "fileDisabledFor") (EVar "run")) (EVar "path"))))))) (DoLet false false (PVar "old") (EApp (EApp (EVar "textAt") (EVar "since")) (EVar "path"))) (DoLet false false (PVar "before") (EApp (EApp (EVar "andThen") (EVar "old")) (ELam ((PVar "text")) (EApp (EVar "toOption") (EApp (EApp (EApp (EApp (EVar "entryAsAsked") (EVar "run")) (EVar "None")) (EVar "path")) (EVar "text")))))) (DoLet false false (PTuple (PVar "found") (PVar "overruns")) (EApp (EApp (EApp (EVar "ratcheted") (EVar "forFile")) (EVar "path")) (EApp (EApp (EVar "reportedFindings") (EVar "forFile")) (EVar "now")))) (DoLet false false (PVar "earlier") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "reportedFindings") (EVar "forFile"))) (EVar "before"))) (DoLet false false (PVar "added") (EApp (EApp (EApp (EApp (EVar "addedFindings") (EApp (EVar "lineTextOf") (EVar "src"))) (EApp (EVar "lineTextOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "old")))) (EVar "found")) (EVar "earlier"))) (DoLet false false (PVar "rules") (EApp (EApp (EVar "map") (EVar "ruleOf")) (EVar "added"))) (DoExpr (EApp (EApp (EVar "reportBaselineViolations") (EFieldAccess (EVar "overruns") "key")) (EApp (EApp (EVar "filter") (ELam ((PVar "over")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "over") "rule")) (EVar "rules")))) (EFieldAccess (EVar "overruns") "found")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "printFindings") (EVar "True")) (EVar "path")) (EVar "src")) (EVar "added"))) (DoExpr (ERecordCreate "Compared" ((fa "now" (EApp (EVar "Some") (EVar "now"))) (fa "before" (EVar "before")) (fa "addedCount" (EApp (EVar "listLen") (EVar "added"))) (fa "hasError" (EApp (EApp (EVar "any") (EVar "isFindingError")) (EVar "added"))))))))))))
(DTypeSig false "unread" (TyCon "Compared"))
(DFunDef false "unread" () (ERecordCreate "Compared" ((fa "now" (EVar "None")) (fa "before" (EVar "None")) (fa "addedCount" (ELit (LInt 0))) (fa "hasError" (EVar "True")))))
(DTypeSig false "entryAsAsked" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "LintEntry"))))))))
(DFunDef false "entryAsAsked" ((PVar "run") (PVar "cacheCtx") (PVar "path") (PVar "src")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entryOfFile") (EFieldAccess (EVar "run") "lrIndex")) (EVar "cacheCtx")) (EFieldAccess (EVar "run") "lrDisable")) (EFieldAccess (EVar "run") "lrOnly")) (EApp (EApp (EVar "projectRuleSelected") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable"))) (EVar "path")) (EVar "src")))
(DTypeSig false "textAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "textAt" ((PVar "since") (PVar "path")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "cat-file")) (ELit (LString "blob")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString ":./"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "text") PWild)) () (EApp (EVar "Some") (EVar "text"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "lineTextOf" (TyFun (TyCon "String") (TyFun (TyCon "Finding") (TyCon "String"))))
(DFunDef false "lineTextOf" ((PVar "src")) (EBlock (DoLet false false (PVar "lines") (EApp (EVar "fromList") (EApp (EVar "splitNl") (EVar "src")))) (DoExpr (ELam ((PVar "f")) (EMatch (EFieldAccess (EVar "f") "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "arrayGet") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "lines"))))) (arm (PCon "None") () (ELit (LString ""))))))))
(DTypeSig false "ruleOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "ruleOf" ((PVar "f")) (EFieldAccess (EVar "f") "rule"))
(DTypeSig false "addedBetweenFiles" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Compared")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "LintEntry")) (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "addedBetweenFiles" ((PVar "run") (PVar "cacheCtx") (PVar "changed") (PVar "compared")) (EBlock (DoLet false false (PVar "around") (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "entryAround") (EVar "run")) (EVar "cacheCtx"))) (EApp (EVar "unchangedAround") (EVar "changed")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "projectFindings") (EVar "run")) (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "now"))) (EVar "compared")) (EVar "around")))) (DoLet false false (PVar "earlier") (EApp (EApp (EVar "projectFindings") (EVar "run")) (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "before"))) (EVar "compared")) (EVar "around")))) (DoLet false false (PVar "added") (EApp (EApp (EApp (EApp (EVar "addedFindings") (EVar "fileOf")) (EVar "fileOf")) (EVar "found")) (EVar "earlier"))) (DoExpr (ETuple (EVar "around") (EApp (EApp (EVar "map") (EApp (EVar "heldToGate") (EVar "run"))) (EVar "added"))))))
(DTypeSig false "heldToGate" (TyFun (TyCon "LintRun") (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "Finding")))))
(DFunDef false "heldToGate" ((PVar "run") (PVar "f")) (EIf (EApp (EApp (EVar "holdsGated") (EVar "run")) (EApp (EVar "fileOf") (EVar "f"))) (ERecordUpdate (EVar "f") ((fa "severity" (EVar "SevError")))) (EVar "f")))
(DTypeSig false "fileOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "fileOf" ((PVar "f")) (EApp (EVar "locFileOf") (EFieldAccess (EVar "f") "loc")))
(DTypeSig false "unchangedAround" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unchangedAround" ((PVar "changed")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "isChanged") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (ELit LUnit)) (EVar "isChanged")))) (EVar "changed"))) (DoLet false true (PVar "listed") (ELam ((PVar "root")) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "sourcesUnder") (EVar "root"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (EVar "treeOf")) (EVar "changed"))) (EApp (EVar "flatMap") (EVar "listed"))) (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (EVar "path")) (EVar "isChanged"))) (EApp (EVar "not") (EApp (EVar "isLeftOut") (EVar "path"))))))) (EApp (EVar "map") (EApp (EVar "baselineKeyOf") (EVar "cwd")))))))
(DTypeSig false "treeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "treeOf" ((PVar "path")) (EMatch (EApp (EVar "settingsOf") (EVar "path")) (arm (PCon "Ok" (PCon "Some" (PVar "settings"))) () (EApp (EVar "Some") (EFieldAccess (EVar "settings") "lsRoot"))) (arm PWild () (EApp (EVar "findProjectRoot") (EApp (EVar "dirOf") (EApp (EVar "canonicalOrSelf") (EVar "path")))))))
(DTypeSig false "entryAround" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LintEntry")))))))
(DFunDef false "entryAround" ((PVar "run") (PVar "cacheCtx") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "only") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "||" (EApp (EVar "isEmpty") (EFieldAccess (EVar "run") "lrOnly")) (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "run") "lrOnly"))))) (EVar "projectRuleNames"))) (DoExpr (EApp (EVar "toOption") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entryOfFile") (EFieldAccess (EVar "run") "lrIndex")) (EVar "cacheCtx")) (EFieldAccess (EVar "run") "lrDisable")) (EVar "only")) (EVar "True")) (EVar "path")) (EVar "src"))))))))
(DTypeSig false "projectRuleNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "projectRuleNames" () (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "ProjectRule")) (EFieldAccess (EVar "r") "name")))) (EVar "allProjectRules")))
(DTypeSig false "addedFindings" (TyFun (TyFun (TyCon "Finding") (TyCon "String")) (TyFun (TyFun (TyCon "Finding") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "addedFindings" ((PVar "placeAfter") (PVar "placeBefore") (PVar "after") (PVar "before")) (EBlock (DoLet false false (PVar "left") (EApp (EVar "new") (ELit LUnit))) (DoLet false true (PVar "keyBy") (ELam ((PVar "place")) (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "rule"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "place") (EVar "f")))) (ELit (LString "")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "keyBy") (EVar "placeBefore")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "::" (EApp (EVar "wordsOf") (EVar "f")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "get") (EVar "key")) (EVar "left"))))) (EVar "left")))))) (EVar "before"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "accountedFor") (EApp (EApp (EVar "keyBy") (EVar "placeAfter")) (EVar "f"))) (EApp (EVar "wordsOf") (EVar "f"))) (EVar "left"))))) (EVar "after")))))
(DTypeSig false "accountedFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool")))))
(DFunDef false "accountedFor" ((PVar "key") (PVar "words") (PVar "left")) (EBlock (DoLet false false (PVar "messages") (EApp (EApp (EVar "sortOn") (EVar "listLen")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "get") (EVar "key")) (EVar "left"))))) (DoLet false false (PTuple (PVar "having") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "m")) (EApp (EApp (EVar "all") (ELam ((PVar "word")) (EApp (EApp (EVar "contains") (EVar "word")) (EVar "m")))) (EVar "words")))) (EVar "messages"))) (DoExpr (EMatch (EVar "having") (arm (PList) () (EVar "False")) (arm (PCons PWild (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "++" (EVar "rest") (EVar "others"))) (EVar "left"))) (DoExpr (EVar "True"))))))))
(DTypeSig false "wordsOf" (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wordsOf" ((PVar "f")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "flatMap") (EApp (EVar "split") (ELit (LString ",")))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EFieldAccess (EVar "f") "message")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "fromList" false) (mem "get" false "arrayGet"))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readVerbTarget" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliSrc" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false) (mem "insertInPlace" false) (mem "new" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortOn" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "gitAsksOnly" false) (mem "listLen" false) (mem "splitNl" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" true) (mem "ProjectRule" true) (mem "allProjectRules" false) (mem "isFindingError" false) (mem "projectRuleSelected" false))))
(DUse false (UseGroup ("tools" "lint_baseline") ((mem "Overrun" true) (mem "baselineKeyOf" false))))
(DUse false (UseGroup ("tools" "lint_cache") ((mem "LintEntry" true) (mem "storeEntries" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "LintRun" true) (mem "Overruns" true) (mem "entryOfFile" false) (mem "fileDisabledFor" false) (mem "holdsGated" false) (mem "locFileOf" false) (mem "namedPaths" false) (mem "printFindings" false) (mem "projectFindings" false) (mem "ratcheted" false) (mem "reportBaselineViolations" false) (mem "reportProjectFindings" false) (mem "reportedFindings" false))))
(DUse false (UseGroup ("tools" "lint_settings") ((mem "LintSettings" true) (mem "settingsFile" false) (mem "settingsLeavingOut" false) (mem "settingsOf" false))))
(DUse false (UseGroup ("tools" "mcp_changed") ((mem "changedFiles" false) (mem "sourcesUnder" false))))
(DUse false (UseGroup ("tools" "repo_listing") ((mem "Base" true) (mem "changeUnknown" false))))
(DData Public "ChangedTargets" () ((variant "ChangedTargets" (ConNamed (field "ctBase" (TyCon "Base")) (field "ctLinted" (TyApp (TyCon "List") (TyCon "String"))) (field "ctOutside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "changedTargets" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ChangedTargets")))))
(DFunDef false "changedTargets" ((PVar "since")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "changeUnknown") (EVar "since")) (ELit (LString "medaka lint <path>...")))) (EApp (EApp (EVar "changedFiles") (ELit (LString "."))) (EVar "since")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "base") (PVar "files")) () (ELet false (PTuple (PVar "outside") (PVar "linted")) (EApp (EApp (EVar "partition") (EVar "isLeftOut")) (EVar "files")) (EApp (EVar "Ok") (ERecordCreate "ChangedTargets" ((fa "ctBase" (EVar "base")) (fa "ctLinted" (EVar "linted")) (fa "ctOutside" (EVar "outside")))))))))))
(DTypeSig false "isLeftOut" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLeftOut" ((PVar "path")) (EApp (EVar "isSome") (EApp (EVar "settingsLeavingOut") (EVar "path"))))
(DData Private "Compared" () ((variant "Compared" (ConNamed (field "now" (TyApp (TyCon "Option") (TyCon "LintEntry"))) (field "before" (TyApp (TyCon "Option") (TyCon "LintEntry"))) (field "addedCount" (TyCon "Int")) (field "hasError" (TyCon "Bool"))))) ())
(DTypeSig true "lintChanged" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "ChangedTargets") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "lintChanged" ((PVar "run") (PVar "cacheCtx") (PVar "targets")) (EBlock (DoLet false false (PVar "compared") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "compareFile") (EVar "run")) (EVar "cacheCtx")) (EFieldAccess (EFieldAccess (EVar "targets") "ctBase") "bsTree"))) (EFieldAccess (EVar "targets") "ctLinted"))) (DoLet false false (PTuple (PVar "around") (PVar "crossing")) (EIf (EApp (EApp (EVar "projectRuleSelected") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable")) (EApp (EApp (EApp (EApp (EVar "addedBetweenFiles") (EVar "run")) (EVar "cacheCtx")) (EFieldAccess (EVar "targets") "ctLinted")) (EVar "compared")) (ETuple (EListLit) (EListLit)))) (DoLet false false (PVar "crossError") (EApp (EVar "reportProjectFindings") (EVar "crossing"))) (DoExpr (EMatch (EVar "cacheCtx") (arm (PCon "Some" (PTuple (PVar "cacheDir") (PVar "stamp"))) () (EApp (EApp (EApp (EVar "storeEntries") (EVar "cacheDir")) (EVar "stamp")) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "now"))) (EVar "compared")) (EVar "around")))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false (PVar "added") (EBinOp "+" (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "addedCount"))) (EVar "compared"))) (EApp (EVar "listLen") (EVar "crossing")))) (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EVar "summaryLine") (EVar "targets")) (EVar "added")))) (DoExpr (EBinOp "||" (EVar "crossError") (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "hasError"))) (EVar "compared"))))))
(DTypeSig false "summaryLine" (TyFun (TyCon "ChangedTargets") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "summaryLine" ((PVar "targets") (PVar "added")) (EBlock (DoLet false false (PVar "files") (EApp (EVar "listLen") (EFieldAccess (EVar "targets") "ctLinted"))) (DoLet false false (PVar "base") (EFieldAccess (EVar "targets") "ctBase")) (DoLet false false (PVar "against") (EIf (EFieldAccess (EVar "base") "bsUnborn") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "base") "bsName"))) (ELit (LString ", the repository having no commit yet"))) (EFieldAccess (EVar "base") "bsName"))) (DoLet false false (PVar "linted") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "files")))) (ELit (LString " changed file(s) linted against "))) (EApp (EVar "$core.display") (EVar "against"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "added")))) (ELit (LString " finding(s) added")))) (DoExpr (EMatch (EFieldAccess (EVar "targets") "ctOutside") (arm (PList) () (EVar "linted")) (arm (PVar "outside") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "linted"))) (ELit (LString "\nnot linted, since "))) (EApp (EVar "$core.display") (EVar "settingsFile"))) (ELit (LString " leaves them outside: "))) (EApp (EVar "$core.display") (EApp (EVar "namedPaths") (EVar "outside")))) (ELit (LString ""))))))))
(DTypeSig false "compareFile" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Compared")))))))
(DFunDef false "compareFile" ((PVar "run") (PVar "cacheCtx") (PVar "since") (PVar "path")) (EMatch (EApp (EApp (EVar "readVerbTarget") (ELit (LString "lint"))) (EVar "path")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "why"))) (DoExpr (EVar "unread")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EApp (EApp (EVar "entryAsAsked") (EVar "run")) (EVar "cacheCtx")) (EVar "path")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path")) (EVar "d"))))) (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "path")) (EVar "src")) (EVar "e")))) (DoExpr (EVar "unread")))) (arm (PCon "Ok" (PVar "now")) () (EBlock (DoLet false false (PVar "forFile") (ERecordUpdate (EVar "run") ((fa "lrDisable" (EBinOp "++" (EFieldAccess (EVar "run") "lrDisable") (EApp (EApp (EVar "fileDisabledFor") (EVar "run")) (EVar "path"))))))) (DoLet false false (PVar "old") (EApp (EApp (EVar "textAt") (EVar "since")) (EVar "path"))) (DoLet false false (PVar "before") (EApp (EApp (EMethodRef "andThen") (EVar "old")) (ELam ((PVar "text")) (EApp (EVar "toOption") (EApp (EApp (EApp (EApp (EVar "entryAsAsked") (EVar "run")) (EVar "None")) (EVar "path")) (EVar "text")))))) (DoLet false false (PTuple (PVar "found") (PVar "overruns")) (EApp (EApp (EApp (EVar "ratcheted") (EVar "forFile")) (EVar "path")) (EApp (EApp (EVar "reportedFindings") (EVar "forFile")) (EVar "now")))) (DoLet false false (PVar "earlier") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "reportedFindings") (EVar "forFile"))) (EVar "before"))) (DoLet false false (PVar "added") (EApp (EApp (EApp (EApp (EVar "addedFindings") (EApp (EVar "lineTextOf") (EVar "src"))) (EApp (EVar "lineTextOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "old")))) (EVar "found")) (EVar "earlier"))) (DoLet false false (PVar "rules") (EApp (EApp (EMethodRef "map") (EVar "ruleOf")) (EVar "added"))) (DoExpr (EApp (EApp (EVar "reportBaselineViolations") (EFieldAccess (EVar "overruns") "key")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "over")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "over") "rule")) (EVar "rules")))) (EFieldAccess (EVar "overruns") "found")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "printFindings") (EVar "True")) (EVar "path")) (EVar "src")) (EVar "added"))) (DoExpr (ERecordCreate "Compared" ((fa "now" (EApp (EVar "Some") (EVar "now"))) (fa "before" (EVar "before")) (fa "addedCount" (EApp (EVar "listLen") (EVar "added"))) (fa "hasError" (EApp (EApp (EDictApp "any") (EVar "isFindingError")) (EVar "added"))))))))))))
(DTypeSig false "unread" (TyCon "Compared"))
(DFunDef false "unread" () (ERecordCreate "Compared" ((fa "now" (EVar "None")) (fa "before" (EVar "None")) (fa "addedCount" (ELit (LInt 0))) (fa "hasError" (EVar "True")))))
(DTypeSig false "entryAsAsked" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyCon "LintEntry"))))))))
(DFunDef false "entryAsAsked" ((PVar "run") (PVar "cacheCtx") (PVar "path") (PVar "src")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entryOfFile") (EFieldAccess (EVar "run") "lrIndex")) (EVar "cacheCtx")) (EFieldAccess (EVar "run") "lrDisable")) (EFieldAccess (EVar "run") "lrOnly")) (EApp (EApp (EVar "projectRuleSelected") (EFieldAccess (EVar "run") "lrOnly")) (EFieldAccess (EVar "run") "lrDisable"))) (EVar "path")) (EVar "src")))
(DTypeSig false "textAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "textAt" ((PVar "since") (PVar "path")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "cat-file")) (ELit (LString "blob")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString ":./"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "text") PWild)) () (EApp (EVar "Some") (EVar "text"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "lineTextOf" (TyFun (TyCon "String") (TyFun (TyCon "Finding") (TyCon "String"))))
(DFunDef false "lineTextOf" ((PVar "src")) (EBlock (DoLet false false (PVar "lines") (EApp (EVar "fromList") (EApp (EVar "splitNl") (EVar "src")))) (DoExpr (ELam ((PVar "f")) (EMatch (EFieldAccess (EVar "f") "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "arrayGet") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "lines"))))) (arm (PCon "None") () (ELit (LString ""))))))))
(DTypeSig false "ruleOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "ruleOf" ((PVar "f")) (EFieldAccess (EVar "f") "rule"))
(DTypeSig false "addedBetweenFiles" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Compared")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "LintEntry")) (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "addedBetweenFiles" ((PVar "run") (PVar "cacheCtx") (PVar "changed") (PVar "compared")) (EBlock (DoLet false false (PVar "around") (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "entryAround") (EVar "run")) (EVar "cacheCtx"))) (EApp (EVar "unchangedAround") (EVar "changed")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "projectFindings") (EVar "run")) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "now"))) (EVar "compared")) (EVar "around")))) (DoLet false false (PVar "earlier") (EApp (EApp (EVar "projectFindings") (EVar "run")) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "before"))) (EVar "compared")) (EVar "around")))) (DoLet false false (PVar "added") (EApp (EApp (EApp (EApp (EVar "addedFindings") (EVar "fileOf")) (EVar "fileOf")) (EVar "found")) (EVar "earlier"))) (DoExpr (ETuple (EVar "around") (EApp (EApp (EMethodRef "map") (EApp (EVar "heldToGate") (EVar "run"))) (EVar "added"))))))
(DTypeSig false "heldToGate" (TyFun (TyCon "LintRun") (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "Finding")))))
(DFunDef false "heldToGate" ((PVar "run") (PVar "f")) (EIf (EApp (EApp (EVar "holdsGated") (EVar "run")) (EApp (EVar "fileOf") (EVar "f"))) (ERecordUpdate (EVar "f") ((fa "severity" (EVar "SevError")))) (EVar "f")))
(DTypeSig false "fileOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "fileOf" ((PVar "f")) (EApp (EVar "locFileOf") (EFieldAccess (EVar "f") "loc")))
(DTypeSig false "unchangedAround" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unchangedAround" ((PVar "changed")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "isChanged") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (ELit LUnit)) (EVar "isChanged")))) (EVar "changed"))) (DoLet false true (PVar "listed") (ELam ((PVar "root")) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "sourcesUnder") (EVar "root"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (EVar "treeOf")) (EVar "changed"))) (EApp (EDictApp "flatMap") (EVar "listed"))) (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (EVar "path")) (EVar "isChanged"))) (EApp (EVar "not") (EApp (EVar "isLeftOut") (EVar "path"))))))) (EApp (EMethodRef "map") (EApp (EVar "baselineKeyOf") (EVar "cwd")))))))
(DTypeSig false "treeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "treeOf" ((PVar "path")) (EMatch (EApp (EVar "settingsOf") (EVar "path")) (arm (PCon "Ok" (PCon "Some" (PVar "settings"))) () (EApp (EVar "Some") (EFieldAccess (EVar "settings") "lsRoot"))) (arm PWild () (EApp (EVar "findProjectRoot") (EApp (EVar "dirOf") (EApp (EVar "canonicalOrSelf") (EVar "path")))))))
(DTypeSig false "entryAround" (TyFun (TyCon "LintRun") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LintEntry")))))))
(DFunDef false "entryAround" ((PVar "run") (PVar "cacheCtx") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "only") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "||" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "run") "lrOnly")) (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "run") "lrOnly"))))) (EVar "projectRuleNames"))) (DoExpr (EApp (EVar "toOption") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "entryOfFile") (EFieldAccess (EVar "run") "lrIndex")) (EVar "cacheCtx")) (EFieldAccess (EVar "run") "lrDisable")) (EVar "only")) (EVar "True")) (EVar "path")) (EVar "src"))))))))
(DTypeSig false "projectRuleNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "projectRuleNames" () (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "ProjectRule")) (EFieldAccess (EVar "r") "name")))) (EVar "allProjectRules")))
(DTypeSig false "addedFindings" (TyFun (TyFun (TyCon "Finding") (TyCon "String")) (TyFun (TyFun (TyCon "Finding") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "addedFindings" ((PVar "placeAfter") (PVar "placeBefore") (PVar "after") (PVar "before")) (EBlock (DoLet false false (PVar "left") (EApp (EVar "new") (ELit LUnit))) (DoLet false true (PVar "keyBy") (ELam ((PVar "place")) (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "rule"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "place") (EVar "f")))) (ELit (LString "")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "keyBy") (EVar "placeBefore")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "::" (EApp (EVar "wordsOf") (EVar "f")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "get") (EVar "key")) (EVar "left"))))) (EVar "left")))))) (EVar "before"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "accountedFor") (EApp (EApp (EVar "keyBy") (EVar "placeAfter")) (EVar "f"))) (EApp (EVar "wordsOf") (EVar "f"))) (EVar "left"))))) (EVar "after")))))
(DTypeSig false "accountedFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool")))))
(DFunDef false "accountedFor" ((PVar "key") (PVar "words") (PVar "left")) (EBlock (DoLet false false (PVar "messages") (EApp (EApp (EVar "sortOn") (EVar "listLen")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "get") (EVar "key")) (EVar "left"))))) (DoLet false false (PTuple (PVar "having") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "m")) (EApp (EApp (EDictApp "all") (ELam ((PVar "word")) (EApp (EApp (EVar "contains") (EVar "word")) (EVar "m")))) (EVar "words")))) (EVar "messages"))) (DoExpr (EMatch (EVar "having") (arm (PList) () (EVar "False")) (arm (PCons PWild (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "++" (EVar "rest") (EVar "others"))) (EVar "left"))) (DoExpr (EVar "True"))))))))
(DTypeSig false "wordsOf" (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wordsOf" ((PVar "f")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "split") (ELit (LString ",")))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EFieldAccess (EVar "f") "message")))))
