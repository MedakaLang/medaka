# META
source_lines=257
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint.mdk — the `medaka lint` facade.  The framework lives in
-- `lint_core` (types), `lint_shared` (common helpers), the `lint_rule_*`
-- modules (rule bodies), `lint_registry` (THE REGISTRY) and `lint_walk` (the runner);
-- this module re-exports the surface the CLI, MCP server and tests consume.

import tools.lint_fix as LF
import driver.diag_text.{ppDiagCliSrc}
import driver.parse_failures.{parseFailureDiags}
import frontend.ast.{Decl}
import string.{join}
import frontend.parser.{ParseError, Positions}
import tools.lint_walk.{
  lintParseSource,
  lintProgramFacts,
  mkFileFacts,
  withFixPlace,
}
import tools.lint_registry.{selectRules}
import tools.lint_core.{memoGet}

export import tools.lint_core.{
  Applicability(..),
  Category(..),
  ProjectRule(..),
  DirScope(..),
  Directive(..),
  Finding(..),
  Fix(..),
  FixEdit(..),
  FixPlace(..),
  Fixability(..),
  Need(..),
  Ratchet(..),
  Rule(..),
  RuleMeta(..),
  Scope(..),
  SiblingReads(..),
  StdlibIndex(..),
  StdlibIndexError(..),
  Summary(..),
  applicabilityText,
  emptyStdlibIndex,
  maxApplicability,
  mkStdlibIndex,
  noPlace,
  projectIndexOf,
  ruleMetaName,
}
export import tools.lint_shared.{collectDirectives}
export import tools.lint_fix.{FixRun(..), fixPassLimit, runParts}
export import tools.lint_registry.{
  allProjectRules,
  allRuleNames,
  allRules,
  projectRuleMetaProblems,
  projectRuleSelected,
  selectRules,
}
export import tools.lint_walk.{
  applyFindingDeny,
  applyFindingFilters,
  applyFixes,
  applySuppressions,
  applySuppressionsDirs,
  applySuppressionsMulti,
  applySuppressionsMultiDirs,
  buildProjectIndexResult,
  buildStdlibIndexResult,
  factDirectives,
  fileSummaries,
  findingToDiag,
  fixPlaceOf,
  fixPlaceFor,
  indexForRosterIn,
  indexForRun,
  indexKeyFor,
  isFindingError,
  LintedSource(..),
  lintFileDiagTripleParsed,
  lintParsedFindings,
  lintParseSource,
  lintProgram,
  lintProgramFacts,
  LintedFile(..),
  lintProgramRanked,
  lintStdlibDir,
  lintToLines,
  PackageSplit(..),
  siblingReadsOf,
  splitByPackages,
  testSiblingSource,
  mergeProjectIntoTriples,
  mkFileFacts,
  mkFileFactsAt,
  mkFileFactsIn,
  withCanonPath,
  localModStates,
  projectIndexNeeded,
  projectWildMods,
  rankedIndexRules,
  rosterNeeds,
  runProjectRules,
  runProjectRulesOver,
  splitByIndex,
  splitLintNames,
  stdlibIndexNeeded,
  stdlibIndexNeededFor,
  wildIndexNeeded,
}

-- ── fixing ───────────────────────────────────────────────────────────────────
-- A source fixed to its fixed point: rounds of the span edits of the active rules and
-- then the whole-declaration fixers over the result, until a round leaves nothing for
-- the declaration fixers or `LF.fixPassLimit` of them have run.  Returns the fixed
-- source and the number of fixes made, or why it was left alone.  The CLI's `--fix` and
-- the fixture drivers share this one path.  `place` holds what the
-- rules read of the files around the source (`fixPlaceOf`).
export
fixSource : StdlibIndex ->
  Applicability ->
  List String ->
  List String ->
  FixPlace ->
  String ->
  String ->
  Result String LF.FixRun
fixSource idx limit only disable place path src = do
  parsed <- mapErr (parseFailure src path) (lintParseSource src)
  fixParsed idx limit only disable place path src parsed

-- `fixSource` of a source whose parse, `lintParseSource src0`, is at hand.
export
fixParsed : StdlibIndex ->
  Applicability ->
  List String ->
  List String ->
  FixPlace ->
  String ->
  String ->
  (List Decl, Positions) ->
  Result String LF.FixRun
fixParsed idx limit only disable place path src0 parsed0 = rounds LF.fixPassLimit src0 parsed0 0
  where
    editRules = filter emitsEdits (selectRules only disable)
    rounds left src parsed made = do
      edited <- if isEmpty editRules then
        Ok (LF.Settled src 0)
      else
        mapErr
          (e => "\{path}: \{LF.fixErrorText e}")
          (LF.applyFixes
            (editLinter (EditRules idx editRules place) src parsed)
            limit
            path
            src)
      let (text, edits) = LF.runParts edited
      (decls, pos) <- if edits == 0 then
        Ok parsed
      else
        mapErr (parseFailure text path) (lintParseSource text)
      let (out, adapted) = applyFixes limit only disable text decls pos
      let total = made + edits + adapted
      if adapted == 0 || out == text then
        Ok (LF.sameCap edited text (made + edits))
      else match lintParseSource out
        Err e =>
          let why = parseFailure out path e
          Err "\{path}: \{LF.fixErrorText (LF.FixedOutputDoesNotParse 1 why)}"
        Ok reparsed =>
          if left <= 1 then
            Ok (LF.Capped out total)
          else
            rounds (left - 1) out reparsed total

parseFailure : String -> String -> ParseError -> String
parseFailure src path e =
  join "\n" (map (ppDiagCliSrc src path) (parseFailureDiags path src e))

-- The index the rules named by `only` are linted with: the CLI's when one of
-- them reads it, else the empty one.
export
indexForRules : List String -> <IO> Result String StdlibIndex
indexForRules only =
  if stdlibIndexNeeded only []
    || wildIndexNeeded only [] then match buildStdlibIndexResult ()
    Ok idx => Ok idx
    Err _ => Err "cannot build the stdlib index"
  else
    Ok emptyStdlibIndex

-- What `--fix` left in the fixed source `src`: one entry per finding the rules
-- `only` and `disable` select still report, holding its fix's applicability, or
-- `None` when it has no fix.  A fix over a comment counts as `Suggest`, as `--fix`
-- treats it.  A finding of a rule that rewrites whole declarations carries no fix of
-- its own, and is `Unsafe` where the rule is.  A source that does not parse leaves
-- nothing to report.
export
fixLeftovers : StdlibIndex ->
  List String ->
  List String ->
  FixPlace ->
  String ->
  String ->
  List (Option Applicability)
fixLeftovers idx only disable place path src = match lintParseSource src
  Err _ => []
  Ok parsed =>
    let active = selectRules only disable
    let found = editFindings (EditRules idx active place) path src parsed
    let unsafeRules =
      map
        (r => r.name)
        (filter
          (r =>
            isSome r.fix && maxApplicability r.meta.fixability == Some Unsafe)
          active)
    map
      (f => match memoGet f.fix
        Some fx => Some fx.fixApplicability
        None => if elem f.rule unsafeRules then Some Unsafe else None)
      (LF.demoteOverComments path src found)

-- A rule whose fixes are span edits rather than a whole-declaration rewrite:
-- fixable, yet carrying no declaration fixer.
emitsEdits : Rule -> Bool
emitsEdits r = match r.meta.fixability
  NotFixable => False
  _ => isNone r.fix

-- The rules whose fixes are applied, with the index and the place they read.
data EditRules = EditRules StdlibIndex (List Rule) FixPlace

-- The findings of a source under `rules`, or why it does not parse.  A finding
-- that an inline directive suppresses carries no fix: the directive says the
-- shape is deliberate.  `parsed` is the parse of `first`, which the first pass
-- reads again.
editLinter : EditRules ->
  String ->
  (List Decl, Positions) ->
  String ->
  String ->
  Result String (List Finding)
editLinter rules first parsed path src =
  if src == first then
    Ok (editFindings rules path src parsed)
  else match lintParseSource src
    Err e => Err (parseFailure src path e)
    Ok reparsed => Ok (editFindings rules path src reparsed)

editFindings : EditRules ->
  String ->
  String ->
  (List Decl, Positions) ->
  List Finding
editFindings (EditRules idx rules place) path src (decls, pos) =
  let facts = withFixPlace place (mkFileFacts src decls pos)
  applySuppressions facts (lintProgramFacts idx rules path facts pos decls)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("tools" "lint_fix") "LF"))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliSrc" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "Positions" false))))
(DUse false (UseGroup ("tools" "lint_walk") ((mem "lintParseSource" false) (mem "lintProgramFacts" false) (mem "mkFileFacts" false) (mem "withFixPlace" false))))
(DUse false (UseGroup ("tools" "lint_registry") ((mem "selectRules" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "memoGet" false))))
(DUse true (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "ProjectRule" true) (mem "DirScope" true) (mem "Directive" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "FixPlace" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" true) (mem "RuleMeta" true) (mem "Scope" true) (mem "SiblingReads" true) (mem "StdlibIndex" true) (mem "StdlibIndexError" true) (mem "Summary" true) (mem "applicabilityText" false) (mem "emptyStdlibIndex" false) (mem "maxApplicability" false) (mem "mkStdlibIndex" false) (mem "noPlace" false) (mem "projectIndexOf" false) (mem "ruleMetaName" false))))
(DUse true (UseGroup ("tools" "lint_shared") ((mem "collectDirectives" false))))
(DUse true (UseGroup ("tools" "lint_fix") ((mem "FixRun" true) (mem "fixPassLimit" false) (mem "runParts" false))))
(DUse true (UseGroup ("tools" "lint_registry") ((mem "allProjectRules" false) (mem "allRuleNames" false) (mem "allRules" false) (mem "projectRuleMetaProblems" false) (mem "projectRuleSelected" false) (mem "selectRules" false))))
(DUse true (UseGroup ("tools" "lint_walk") ((mem "applyFindingDeny" false) (mem "applyFindingFilters" false) (mem "applyFixes" false) (mem "applySuppressions" false) (mem "applySuppressionsDirs" false) (mem "applySuppressionsMulti" false) (mem "applySuppressionsMultiDirs" false) (mem "buildProjectIndexResult" false) (mem "buildStdlibIndexResult" false) (mem "factDirectives" false) (mem "fileSummaries" false) (mem "findingToDiag" false) (mem "fixPlaceOf" false) (mem "fixPlaceFor" false) (mem "indexForRosterIn" false) (mem "indexForRun" false) (mem "indexKeyFor" false) (mem "isFindingError" false) (mem "LintedSource" true) (mem "lintFileDiagTripleParsed" false) (mem "lintParsedFindings" false) (mem "lintParseSource" false) (mem "lintProgram" false) (mem "lintProgramFacts" false) (mem "LintedFile" true) (mem "lintProgramRanked" false) (mem "lintStdlibDir" false) (mem "lintToLines" false) (mem "PackageSplit" true) (mem "siblingReadsOf" false) (mem "splitByPackages" false) (mem "testSiblingSource" false) (mem "mergeProjectIntoTriples" false) (mem "mkFileFacts" false) (mem "mkFileFactsAt" false) (mem "mkFileFactsIn" false) (mem "withCanonPath" false) (mem "localModStates" false) (mem "projectIndexNeeded" false) (mem "projectWildMods" false) (mem "rankedIndexRules" false) (mem "rosterNeeds" false) (mem "runProjectRules" false) (mem "runProjectRulesOver" false) (mem "splitByIndex" false) (mem "splitLintNames" false) (mem "stdlibIndexNeeded" false) (mem "stdlibIndexNeededFor" false) (mem "wildIndexNeeded" false))))
(DTypeSig true "fixSource" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Applicability") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FixPlace") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LF.FixRun"))))))))))
(DFunDef false "fixSource" ((PVar "idx") (PVar "limit") (PVar "only") (PVar "disable") (PVar "place") (PVar "path") (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "parseFailure") (EVar "src")) (EVar "path"))) (EApp (EVar "lintParseSource") (EVar "src")))) (ELam ((PVar "parsed")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fixParsed") (EVar "idx")) (EVar "limit")) (EVar "only")) (EVar "disable")) (EVar "place")) (EVar "path")) (EVar "src")) (EVar "parsed")))))
(DTypeSig true "fixParsed" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Applicability") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FixPlace") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LF.FixRun")))))))))))
(DFunDef false "fixParsed" ((PVar "idx") (PVar "limit") (PVar "only") (PVar "disable") (PVar "place") (PVar "path") (PVar "src0") (PVar "parsed0")) (ELetGroup ((lgb "editRules" (clause () (EApp (EApp (EVar "filter") (EVar "emitsEdits")) (EApp (EApp (EVar "selectRules") (EVar "only")) (EVar "disable"))))) (lgb "rounds" (clause ((PVar "left") (PVar "src") (PVar "parsed") (PVar "made")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "editRules")) (EApp (EVar "Ok") (EApp (EApp (EVar "LF.Settled") (EVar "src")) (ELit (LInt 0)))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "LF.fixErrorText") (EVar "e")))) (ELit (LString ""))))) (EApp (EApp (EApp (EApp (EVar "LF.applyFixes") (EApp (EApp (EApp (EVar "editLinter") (EApp (EApp (EApp (EVar "EditRules") (EVar "idx")) (EVar "editRules")) (EVar "place"))) (EVar "src")) (EVar "parsed"))) (EVar "limit")) (EVar "path")) (EVar "src"))))) (ELam ((PVar "edited")) (ELet false (PTuple (PVar "text") (PVar "edits")) (EApp (EVar "LF.runParts") (EVar "edited")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "edits") (ELit (LInt 0))) (EApp (EVar "Ok") (EVar "parsed")) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "parseFailure") (EVar "text")) (EVar "path"))) (EApp (EVar "lintParseSource") (EVar "text"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "decls") (PVar "pos")) () (ELet false (PTuple (PVar "out") (PVar "adapted")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "applyFixes") (EVar "limit")) (EVar "only")) (EVar "disable")) (EVar "text")) (EVar "decls")) (EVar "pos")) (ELet false (PVar "total") (EBinOp "+" (EBinOp "+" (EVar "made") (EVar "edits")) (EVar "adapted")) (EIf (EBinOp "||" (EBinOp "==" (EVar "adapted") (ELit (LInt 0))) (EBinOp "==" (EVar "out") (EVar "text"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "LF.sameCap") (EVar "edited")) (EVar "text")) (EBinOp "+" (EVar "made") (EVar "edits")))) (EMatch (EApp (EVar "lintParseSource") (EVar "out")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "why") (EApp (EApp (EApp (EVar "parseFailure") (EVar "out")) (EVar "path")) (EVar "e"))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "LF.fixErrorText") (EApp (EApp (EVar "LF.FixedOutputDoesNotParse") (ELit (LInt 1))) (EVar "why"))))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "reparsed")) () (EIf (EBinOp "<=" (EVar "left") (ELit (LInt 1))) (EApp (EVar "Ok") (EApp (EApp (EVar "LF.Capped") (EVar "out")) (EVar "total"))) (EApp (EApp (EApp (EApp (EVar "rounds") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "out")) (EVar "reparsed")) (EVar "total")))))))))))))))))) (EApp (EApp (EApp (EApp (EVar "rounds") (EVar "LF.fixPassLimit")) (EVar "src0")) (EVar "parsed0")) (ELit (LInt 0)))))
(DTypeSig false "parseFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyCon "String")))))
(DFunDef false "parseFailure" ((PVar "src") (PVar "path") (PVar "e")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path"))) (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "path")) (EVar "src")) (EVar "e")))))
(DTypeSig true "indexForRules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "StdlibIndex")))))
(DFunDef false "indexForRules" ((PVar "only")) (EIf (EBinOp "||" (EApp (EApp (EVar "stdlibIndexNeeded") (EVar "only")) (EListLit)) (EApp (EApp (EVar "wildIndexNeeded") (EVar "only")) (EListLit))) (EMatch (EApp (EVar "buildStdlibIndexResult") (ELit LUnit)) (arm (PCon "Ok" (PVar "idx")) () (EApp (EVar "Ok") (EVar "idx"))) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (ELit (LString "cannot build the stdlib index"))))) (EApp (EVar "Ok") (EVar "emptyStdlibIndex"))))
(DTypeSig true "fixLeftovers" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FixPlace") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Applicability"))))))))))
(DFunDef false "fixLeftovers" ((PVar "idx") (PVar "only") (PVar "disable") (PVar "place") (PVar "path") (PVar "src")) (EMatch (EApp (EVar "lintParseSource") (EVar "src")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "parsed")) () (EBlock (DoLet false false (PVar "active") (EApp (EApp (EVar "selectRules") (EVar "only")) (EVar "disable"))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "editFindings") (EApp (EApp (EApp (EVar "EditRules") (EVar "idx")) (EVar "active")) (EVar "place"))) (EVar "path")) (EVar "src")) (EVar "parsed"))) (DoLet false false (PVar "unsafeRules") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "name"))) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "r") "fix")) (EBinOp "==" (EApp (EVar "maxApplicability") (EFieldAccess (EFieldAccess (EVar "r") "meta") "fixability")) (EApp (EVar "Some") (EVar "Unsafe")))))) (EVar "active")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EMatch (EApp (EVar "memoGet") (EFieldAccess (EVar "f") "fix")) (arm (PCon "Some" (PVar "fx")) () (EApp (EVar "Some") (EFieldAccess (EVar "fx") "fixApplicability"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "elem") (EFieldAccess (EVar "f") "rule")) (EVar "unsafeRules")) (EApp (EVar "Some") (EVar "Unsafe")) (EVar "None")))))) (EApp (EApp (EApp (EVar "LF.demoteOverComments") (EVar "path")) (EVar "src")) (EVar "found"))))))))
(DTypeSig false "emitsEdits" (TyFun (TyCon "Rule") (TyCon "Bool")))
(DFunDef false "emitsEdits" ((PVar "r")) (EMatch (EFieldAccess (EFieldAccess (EVar "r") "meta") "fixability") (arm (PCon "NotFixable") () (EVar "False")) (arm PWild () (EApp (EVar "isNone") (EFieldAccess (EVar "r") "fix")))))
(DData Private "EditRules" () ((variant "EditRules" (ConPos (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "Rule")) (TyCon "FixPlace")))) ())
(DTypeSig false "editLinter" (TyFun (TyCon "EditRules") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "editLinter" ((PVar "rules") (PVar "first") (PVar "parsed") (PVar "path") (PVar "src")) (EIf (EBinOp "==" (EVar "src") (EVar "first")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "editFindings") (EVar "rules")) (EVar "path")) (EVar "src")) (EVar "parsed"))) (EMatch (EApp (EVar "lintParseSource") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "parseFailure") (EVar "src")) (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "reparsed")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "editFindings") (EVar "rules")) (EVar "path")) (EVar "src")) (EVar "reparsed")))))))
(DTypeSig false "editFindings" (TyFun (TyCon "EditRules") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "editFindings" ((PCon "EditRules" (PVar "idx") (PVar "rules") (PVar "place")) (PVar "path") (PVar "src") (PTuple (PVar "decls") (PVar "pos"))) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "withFixPlace") (EVar "place")) (EApp (EApp (EApp (EVar "mkFileFacts") (EVar "src")) (EVar "decls")) (EVar "pos")))) (DoExpr (EApp (EApp (EVar "applySuppressions") (EVar "facts")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lintProgramFacts") (EVar "idx")) (EVar "rules")) (EVar "path")) (EVar "facts")) (EVar "pos")) (EVar "decls"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("tools" "lint_fix") "LF"))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliSrc" false))))
(DUse false (UseGroup ("driver" "parse_failures") ((mem "parseFailureDiags" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "Positions" false))))
(DUse false (UseGroup ("tools" "lint_walk") ((mem "lintParseSource" false) (mem "lintProgramFacts" false) (mem "mkFileFacts" false) (mem "withFixPlace" false))))
(DUse false (UseGroup ("tools" "lint_registry") ((mem "selectRules" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "memoGet" false))))
(DUse true (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "ProjectRule" true) (mem "DirScope" true) (mem "Directive" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "FixPlace" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" true) (mem "RuleMeta" true) (mem "Scope" true) (mem "SiblingReads" true) (mem "StdlibIndex" true) (mem "StdlibIndexError" true) (mem "Summary" true) (mem "applicabilityText" false) (mem "emptyStdlibIndex" false) (mem "maxApplicability" false) (mem "mkStdlibIndex" false) (mem "noPlace" false) (mem "projectIndexOf" false) (mem "ruleMetaName" false))))
(DUse true (UseGroup ("tools" "lint_shared") ((mem "collectDirectives" false))))
(DUse true (UseGroup ("tools" "lint_fix") ((mem "FixRun" true) (mem "fixPassLimit" false) (mem "runParts" false))))
(DUse true (UseGroup ("tools" "lint_registry") ((mem "allProjectRules" false) (mem "allRuleNames" false) (mem "allRules" false) (mem "projectRuleMetaProblems" false) (mem "projectRuleSelected" false) (mem "selectRules" false))))
(DUse true (UseGroup ("tools" "lint_walk") ((mem "applyFindingDeny" false) (mem "applyFindingFilters" false) (mem "applyFixes" false) (mem "applySuppressions" false) (mem "applySuppressionsDirs" false) (mem "applySuppressionsMulti" false) (mem "applySuppressionsMultiDirs" false) (mem "buildProjectIndexResult" false) (mem "buildStdlibIndexResult" false) (mem "factDirectives" false) (mem "fileSummaries" false) (mem "findingToDiag" false) (mem "fixPlaceOf" false) (mem "fixPlaceFor" false) (mem "indexForRosterIn" false) (mem "indexForRun" false) (mem "indexKeyFor" false) (mem "isFindingError" false) (mem "LintedSource" true) (mem "lintFileDiagTripleParsed" false) (mem "lintParsedFindings" false) (mem "lintParseSource" false) (mem "lintProgram" false) (mem "lintProgramFacts" false) (mem "LintedFile" true) (mem "lintProgramRanked" false) (mem "lintStdlibDir" false) (mem "lintToLines" false) (mem "PackageSplit" true) (mem "siblingReadsOf" false) (mem "splitByPackages" false) (mem "testSiblingSource" false) (mem "mergeProjectIntoTriples" false) (mem "mkFileFacts" false) (mem "mkFileFactsAt" false) (mem "mkFileFactsIn" false) (mem "withCanonPath" false) (mem "localModStates" false) (mem "projectIndexNeeded" false) (mem "projectWildMods" false) (mem "rankedIndexRules" false) (mem "rosterNeeds" false) (mem "runProjectRules" false) (mem "runProjectRulesOver" false) (mem "splitByIndex" false) (mem "splitLintNames" false) (mem "stdlibIndexNeeded" false) (mem "stdlibIndexNeededFor" false) (mem "wildIndexNeeded" false))))
(DTypeSig true "fixSource" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Applicability") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FixPlace") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LF.FixRun"))))))))))
(DFunDef false "fixSource" ((PVar "idx") (PVar "limit") (PVar "only") (PVar "disable") (PVar "place") (PVar "path") (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "parseFailure") (EVar "src")) (EVar "path"))) (EApp (EVar "lintParseSource") (EVar "src")))) (ELam ((PVar "parsed")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fixParsed") (EVar "idx")) (EVar "limit")) (EVar "only")) (EVar "disable")) (EVar "place")) (EVar "path")) (EVar "src")) (EVar "parsed")))))
(DTypeSig true "fixParsed" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "Applicability") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FixPlace") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LF.FixRun")))))))))))
(DFunDef false "fixParsed" ((PVar "idx") (PVar "limit") (PVar "only") (PVar "disable") (PVar "place") (PVar "path") (PVar "src0") (PVar "parsed0")) (ELetGroup ((lgb "editRules" (clause () (EApp (EApp (EMethodRef "filter") (EVar "emitsEdits")) (EApp (EApp (EVar "selectRules") (EVar "only")) (EVar "disable"))))) (lgb "rounds" (clause ((PVar "left") (PVar "src") (PVar "parsed") (PVar "made")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "editRules")) (EApp (EVar "Ok") (EApp (EApp (EVar "LF.Settled") (EVar "src")) (ELit (LInt 0)))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "LF.fixErrorText") (EVar "e")))) (ELit (LString ""))))) (EApp (EApp (EApp (EApp (EVar "LF.applyFixes") (EApp (EApp (EApp (EVar "editLinter") (EApp (EApp (EApp (EVar "EditRules") (EVar "idx")) (EVar "editRules")) (EVar "place"))) (EVar "src")) (EVar "parsed"))) (EVar "limit")) (EVar "path")) (EVar "src"))))) (ELam ((PVar "edited")) (ELet false (PTuple (PVar "text") (PVar "edits")) (EApp (EVar "LF.runParts") (EVar "edited")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "edits") (ELit (LInt 0))) (EApp (EVar "Ok") (EVar "parsed")) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "parseFailure") (EVar "text")) (EVar "path"))) (EApp (EVar "lintParseSource") (EVar "text"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "decls") (PVar "pos")) () (ELet false (PTuple (PVar "out") (PVar "adapted")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "applyFixes") (EVar "limit")) (EVar "only")) (EVar "disable")) (EVar "text")) (EVar "decls")) (EVar "pos")) (ELet false (PVar "total") (EBinOp "+" (EBinOp "+" (EVar "made") (EVar "edits")) (EVar "adapted")) (EIf (EBinOp "||" (EBinOp "==" (EVar "adapted") (ELit (LInt 0))) (EBinOp "==" (EVar "out") (EVar "text"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "LF.sameCap") (EVar "edited")) (EVar "text")) (EBinOp "+" (EVar "made") (EVar "edits")))) (EMatch (EApp (EVar "lintParseSource") (EVar "out")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "why") (EApp (EApp (EApp (EVar "parseFailure") (EVar "out")) (EVar "path")) (EVar "e"))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "LF.fixErrorText") (EApp (EApp (EVar "LF.FixedOutputDoesNotParse") (ELit (LInt 1))) (EVar "why"))))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "reparsed")) () (EIf (EBinOp "<=" (EVar "left") (ELit (LInt 1))) (EApp (EVar "Ok") (EApp (EApp (EVar "LF.Capped") (EVar "out")) (EVar "total"))) (EApp (EApp (EApp (EApp (EVar "rounds") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "out")) (EVar "reparsed")) (EVar "total")))))))))))))))))) (EApp (EApp (EApp (EApp (EVar "rounds") (EVar "LF.fixPassLimit")) (EVar "src0")) (EVar "parsed0")) (ELit (LInt 0)))))
(DTypeSig false "parseFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyCon "String")))))
(DFunDef false "parseFailure" ((PVar "src") (PVar "path") (PVar "e")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "path"))) (EApp (EApp (EApp (EVar "parseFailureDiags") (EVar "path")) (EVar "src")) (EVar "e")))))
(DTypeSig true "indexForRules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "StdlibIndex")))))
(DFunDef false "indexForRules" ((PVar "only")) (EIf (EBinOp "||" (EApp (EApp (EVar "stdlibIndexNeeded") (EVar "only")) (EListLit)) (EApp (EApp (EVar "wildIndexNeeded") (EVar "only")) (EListLit))) (EMatch (EApp (EVar "buildStdlibIndexResult") (ELit LUnit)) (arm (PCon "Ok" (PVar "idx")) () (EApp (EVar "Ok") (EVar "idx"))) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (ELit (LString "cannot build the stdlib index"))))) (EApp (EVar "Ok") (EVar "emptyStdlibIndex"))))
(DTypeSig true "fixLeftovers" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FixPlace") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Applicability"))))))))))
(DFunDef false "fixLeftovers" ((PVar "idx") (PVar "only") (PVar "disable") (PVar "place") (PVar "path") (PVar "src")) (EMatch (EApp (EVar "lintParseSource") (EVar "src")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "parsed")) () (EBlock (DoLet false false (PVar "active") (EApp (EApp (EVar "selectRules") (EVar "only")) (EVar "disable"))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "editFindings") (EApp (EApp (EApp (EVar "EditRules") (EVar "idx")) (EVar "active")) (EVar "place"))) (EVar "path")) (EVar "src")) (EVar "parsed"))) (DoLet false false (PVar "unsafeRules") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "name"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "r") "fix")) (EBinOp "==" (EApp (EVar "maxApplicability") (EFieldAccess (EFieldAccess (EVar "r") "meta") "fixability")) (EApp (EVar "Some") (EVar "Unsafe")))))) (EVar "active")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EMatch (EApp (EVar "memoGet") (EFieldAccess (EVar "f") "fix")) (arm (PCon "Some" (PVar "fx")) () (EApp (EVar "Some") (EFieldAccess (EVar "fx") "fixApplicability"))) (arm (PCon "None") () (EIf (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "f") "rule")) (EVar "unsafeRules")) (EApp (EVar "Some") (EVar "Unsafe")) (EVar "None")))))) (EApp (EApp (EApp (EVar "LF.demoteOverComments") (EVar "path")) (EVar "src")) (EVar "found"))))))))
(DTypeSig false "emitsEdits" (TyFun (TyCon "Rule") (TyCon "Bool")))
(DFunDef false "emitsEdits" ((PVar "r")) (EMatch (EFieldAccess (EFieldAccess (EVar "r") "meta") "fixability") (arm (PCon "NotFixable") () (EVar "False")) (arm PWild () (EApp (EVar "isNone") (EFieldAccess (EVar "r") "fix")))))
(DData Private "EditRules" () ((variant "EditRules" (ConPos (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "Rule")) (TyCon "FixPlace")))) ())
(DTypeSig false "editLinter" (TyFun (TyCon "EditRules") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "editLinter" ((PVar "rules") (PVar "first") (PVar "parsed") (PVar "path") (PVar "src")) (EIf (EBinOp "==" (EVar "src") (EVar "first")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "editFindings") (EVar "rules")) (EVar "path")) (EVar "src")) (EVar "parsed"))) (EMatch (EApp (EVar "lintParseSource") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "parseFailure") (EVar "src")) (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "reparsed")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "editFindings") (EVar "rules")) (EVar "path")) (EVar "src")) (EVar "reparsed")))))))
(DTypeSig false "editFindings" (TyFun (TyCon "EditRules") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "editFindings" ((PCon "EditRules" (PVar "idx") (PVar "rules") (PVar "place")) (PVar "path") (PVar "src") (PTuple (PVar "decls") (PVar "pos"))) (EBlock (DoLet false false (PVar "facts") (EApp (EApp (EVar "withFixPlace") (EVar "place")) (EApp (EApp (EApp (EVar "mkFileFacts") (EVar "src")) (EVar "decls")) (EVar "pos")))) (DoExpr (EApp (EApp (EVar "applySuppressions") (EVar "facts")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lintProgramFacts") (EVar "idx")) (EVar "rules")) (EVar "path")) (EVar "facts")) (EVar "pos")) (EVar "decls"))))))
