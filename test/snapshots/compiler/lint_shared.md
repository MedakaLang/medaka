# META
source_lines=1487
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_shared.mdk — helpers used by more than one lint module:
-- the rule-name constants, location and trimming helpers, the suppression
-- directive parser, and the stdlib path predicates.

import frontend.ast.{
  Constraint(..), Loc(..), Expr(..), Decl(..), orElseLoc, noBinderId, noDeclLoc,
  Ty(..), Pat(..), UseMember(..), Guard(..), Arm(..), patBoundNames,
  ImplMethod(..), DoStmt(..), Section(..), InterpPart(..), GuardArm(..),
  FieldAssign(..), LetBind(..), FunClause(..), Ns(..), bareDecl, guardMissName
}
import frontend.name_scope.{spellingNs}
import frontend.parser.{
  Positions(..), DeclPos, positionsDecls, declPosLine, declPosEndLine
}
import support.util.{
  contains, filterList, splitOnChar, joinWith, startsWith, listLen, anyList,
  joinNl, dedupBy, insertNames
}
import list.{drop, last, reverse, findMap, partition, take, zip}
import array.{get as arrayGet}
import string.{words, unwords, trim, trimLeft, lines}
import support.path.{stripMdk}
import regex.{Regex, compileOrPanic, find as reFind, escape, isMatch}
import frontend.lexer.{Comment, commentLine, commentText, commentCol}
import tools.lint_core.{
  Applicability(..), CommentBlock(..), Ctx(..), DirScope(..), Directive(..),
  FileFacts(..), ProseComments(..), Finding(..), Fix(..), FixEdit(..), Memo,
  StdlibIndex, Visitor(..), factLines, factScopes, fixLater, stdlibKnowsModule,
  stdlibSigIn
}
import tools.lint_fix.{Binding(..), parenIfNeeded}
import tools.lint_scope.{
  BinderKind(..), Binder(..), binderOf, bindersNamed, wildImports
}
export import frontend.ast_walk.{childExprs, mapChildExprs, stmtExprs}
import frontend.ast_walk.{DeclBody(..), declBodies}
import hash_map.{HashMap, new}
import map as M
import tools.printer.{exprToString}
import ir.sexp.{exprSexp}
import frontend.exhaust.{Oracle, oGetCtorSiblings}

-- ── rule names (kept in sync between the Rule entry and its Findings) ─────────
export
ruleNameMatchParam : String
ruleNameMatchParam = "rule-match-on-param"

export
ruleNameDerivable : String
ruleNameDerivable = "rule-hand-rolled-derivable"

export
ruleNameStdlibReimpl : String
ruleNameStdlibReimpl = "rule-stdlib-reimpl"

export
ruleNameDuplicateBody : String
ruleNameDuplicateBody = "rule-duplicate-body"

export
ruleNameListRecursion : String
ruleNameListRecursion = "rule-list-recursion"

export
ruleNameTupleResult : String
ruleNameTupleResult = "rule-tuple-result"

export
ruleNameAdjacentBools : String
ruleNameAdjacentBools = "rule-adjacent-bools"

export
ruleNameBindThenDestructure : String
ruleNameBindThenDestructure = "rule-bind-then-destructure"

export
ruleNameLambdaSection : String
ruleNameLambdaSection = "rule-lambda-section"

export
ruleNameIfMaxMin : String
ruleNameIfMaxMin = "rule-if-max-min"

export
ruleNameAndThenPureMap : String
ruleNameAndThenPureMap = "rule-andthen-pure-map"

export
ruleNameDestructureInParam : String
ruleNameDestructureInParam = "rule-destructure-in-param"

export
ruleNameMissingSignature : String
ruleNameMissingSignature = "rule-missing-signature"

export
ruleNameNotEq : String
ruleNameNotEq = "rule-not-eq"

export
ruleNameBoolSimplify : String
ruleNameBoolSimplify = "rule-bool-simplify"

export
ruleNameRemParity : String
ruleNameRemParity = "rule-rem-parity"

export
ruleNameDoubleReverse : String
ruleNameDoubleReverse = "rule-double-reverse"

export
ruleNameFuseListPipeline : String
ruleNameFuseListPipeline = "rule-fuse-list-pipeline"

export
ruleNameWhenUnless : String
ruleNameWhenUnless = "rule-when-unless"

export
ruleNameComplementPredicate : String
ruleNameComplementPredicate = "rule-complement-predicate"

export
ruleNameMatchToMap : String
ruleNameMatchToMap = "rule-match-to-map"

export
ruleNameEagerDefault : String
ruleNameEagerDefault = "rule-eager-default"

export
ruleNameOptionEliminators : String
ruleNameOptionEliminators = "rule-option-eliminators"

export
ruleNameBindChainToDo : String
ruleNameBindChainToDo = "rule-bind-chain-to-do"

export
ruleNameDeadCode : String
ruleNameDeadCode = "rule-dead-code"

export
ruleNameConcatToInterp : String
ruleNameConcatToInterp = "rule-concat-to-interp"

export
ruleNameSelfShadowExtern : String
ruleNameSelfShadowExtern = "rule-self-shadow-extern"

export
ruleNameUnusedImport : String
ruleNameUnusedImport = "rule-unused-import"

export
ruleNameUnusedParam : String
ruleNameUnusedParam = "rule-unused-param"

export
ruleNameUnusedLocal : String
ruleNameUnusedLocal = "rule-unused-local"

export
ruleNameLetUnderscoreUnit : String
ruleNameLetUnderscoreUnit = "rule-let-underscore-unit"

export
ruleNameDiscardedResult : String
ruleNameDiscardedResult = "rule-discarded-result"

export
ruleNameFoldableOnResult : String
ruleNameFoldableOnResult = "rule-foldable-on-result"

export
ruleNameAccumulatorAppend : String
ruleNameAccumulatorAppend = "rule-accumulator-append"

export
ruleNamePreferAssignOp : String
ruleNamePreferAssignOp = "rule-prefer-assign-op"

export
ruleNamePromissoryReader : String
ruleNamePromissoryReader = "rule-promissory-reader"

export
ruleNameOrElseStaircase : String
ruleNameOrElseStaircase = "rule-orelse-staircase"

export
ruleNameCloneType : String
ruleNameCloneType = "rule-clone-type"

export
ruleNameParamClump : String
ruleNameParamClump = "rule-param-clump"

export
ruleNameClauseMap : String
ruleNameClauseMap = "rule-clause-map"

export
ruleNameDirectiveReason : String
ruleNameDirectiveReason = "rule-directive-reason"

export
ruleNameRegexLiteral : String
ruleNameRegexLiteral = "rule-regex-literal"

export
ruleNameTestBoolLiteralEqual : String
ruleNameTestBoolLiteralEqual = "rule-test-bool-literal-equal"

export
ruleNameTestEqualNone : String
ruleNameTestEqualNone = "rule-test-equal-none"

export
ruleNameEscapedProgram : String
ruleNameEscapedProgram = "rule-escaped-program"

export
ruleNameTestBoolHelper : String
ruleNameTestBoolHelper = "rule-test-bool-helper"

export
ruleNameTestEqualInTrue : String
ruleNameTestEqualInTrue = "rule-test-equal-in-true"

export
ruleNameShellInterpolation : String
ruleNameShellInterpolation = "rule-shell-interpolation"

export
ruleNameHashedRawBlock : String
ruleNameHashedRawBlock = "rule-hashed-raw-block"

export
ruleNamePreludeShadow : String
ruleNamePreludeShadow = "rule-prelude-shadow"

-- Is the target file part of the stdlib itself?  A `stdlib` path SEGMENT (so
-- `stdlib/core.mdk`, `./stdlib/list.mdk`, `/abs/medaka/stdlib/map.mdk` all match,
-- but `test/lint_fixtures/foo.mdk` does not).
--
-- `rule-hand-rolled-derivable` uses this blanket path test as-is: a hand-
-- written `impl Eq/Ord/Debug` anywhere inside the stdlib is legitimate
-- regardless of which stdlib file it lives in or which type it's for
-- (bootstrap ordering, a ctor/class name clash, or a non-structural instance
-- whose `deriving` would be semantically WRONG) — the exemption there is
-- "this is stdlib code," not "this file owns this particular name."
--
-- `rule-stdlib-reimpl` does NOT use this: its exemption is per (path, name)
-- OWNERSHIP, not per path — see `firstMatchingModule` below.  A blanket path skip
-- would wrongly exempt a stdlib file that only CONSUMES a name it doesn't own
-- (`stdlib/toml.mdk` reimplementing `list.reverse` as listReverse) right
-- alongside the file that legitimately defines it.
isStdlibPath : String -> Bool
isStdlibPath path = contains "stdlib" (splitOnChar '/' path)

-- The path a rule scopes the file by: its canonical path when the caller looked
-- (`withCanonPath`), else the path as typed.  A link into the stdlib is the
-- stdlib's file, so a rule that asks where the file lives asks of this path.
export
factFilePath : FileFacts -> String -> String
factFilePath facts path =
  if facts.ffCanonPath == "" then path else facts.ffCanonPath

-- Is the linted file part of the stdlib?  Its canonical path lies under the
-- canonical stdlib directory (a link into the stdlib is the stdlib's file), or
-- the path as typed has a `stdlib` segment.  A `stdlib` segment among the
-- canonical path's own ancestors does not count: a project checked out under a
-- directory named `stdlib` is not the stdlib.  The typed-segment half is kept so
-- the verdict of a path typed under `stdlib/` does not move, which makes one
-- project's verdict depend on how its files are typed.
export
isStdlibFile : FileFacts -> String -> Bool
isStdlibFile facts path = isSome facts.ffStdlibRel || isStdlibPath path

-- The stdlib module a linted file defines, by the same two tests as
-- `isStdlibFile`; `None` for a file that is not the stdlib's.
export
stdlibModuleOfFile : FileFacts -> String -> Option String
stdlibModuleOfFile facts path = match facts.ffStdlibRel
  Some rel => stdlibModuleOf "stdlib/\{rel}"
  None => stdlibModuleOf path

-- The import id a path under `stdlib/` names: the segments after the last
-- `stdlib` segment, dot-joined, so `stdlib/crypto/hmac.mdk` is `crypto.hmac`.
-- `None` for a path with no `stdlib` segment.  Not a loader module id: it names
-- the stdlib module a linted file defines, from the path text alone (the file
-- need not exist and no load runs), and only `rule-stdlib-reimpl` reads it, to
-- tell which stdlib module owns a name.
stdlibModuleOf : String -> Option String
stdlibModuleOf path = stdlibModuleGo (splitOnChar '/' (stripMdk path)) None

stdlibModuleGo : List String -> Option String -> Option String
stdlibModuleGo [] found = found
stdlibModuleGo (seg :: rest) found =
  if seg == "stdlib" then
    stdlibModuleGo rest (Some (joinWith "." rest))
  else
    stdlibModuleGo rest found

export
collectDirectives : List Comment -> List Directive
collectDirectives cmts = flatMap (c => dirToList (parseDirective c)) cmts

-- The first and last line of a declaration.
export
declPosSpan : DeclPos -> (Int, Int)
declPosSpan p = (declPosLine p, declPosEndLine p)

-- For each type signature directly followed by a clause of the same name, the
-- signature's first line and the line of the clause's name, which stands below
-- the clause's attributes: the two lines of a declaration's header.
export
signatureHeads : List Decl -> Positions -> List (Int, Int)
signatureHeads prog pos = headsOf (zip (map bareDecl prog) (positionsDecls pos))

headsOf : List (Decl, DeclPos) -> List (Int, Int)
headsOf ((DTypeSig _ n _ _, p) :: rest@((DFunDef _ m _ _ (Loc _ l _ _ _) _, _) :: _)) =
  if n == m then (declPosLine p, l) :: headsOf rest else headsOf rest
headsOf (_ :: rest) = headsOf rest
headsOf [] = []

-- `collectDirectives`, with a `lint-disable-next-line` whose target is the first
-- line of a declaration widened to cover the whole declaration (`spans` are the
-- declarations' first and last lines).  A finding about an expression is located
-- at the expression, so the directive above its declaration has to reach it.  A
-- `lint-disable-line` stays on its own line.
--
-- A directive written above the declaration's doc comment targets the
-- declaration too, and one above a signature (or above its `export` line)
-- reaches the first clause's first line as well (`heads`, from
-- `signatureHeads`), because a finding about the function is reported there.
-- Only that first line: a later clause or the clause's body is not covered.
export
collectDirectivesIn : List (Int, Int) ->
  List (Int, Int) ->
  List Comment ->
  List Directive
collectDirectivesIn spans heads cmts =
  let ends = M.fromList spans
  let headEnds = M.fromList heads
  let extents = M.fromList (map commentExtent cmts)
  flatMap
    (c =>
      dirToList
        (map (widenDirective ends headEnds extents c) (parseDirective c)))
    cmts

-- A comment's first line, with its last line and whether it opens a doc comment.
commentExtent : Comment -> (Int, (Int, Bool))
commentExtent c =
  let text = commentText c
  (
    commentLine c,
    (
      commentLine c + listLen (lines text) - 1,
      startsWith "-- |" text || startsWith "{- |" text,
    ),
  )

-- The line a directive on the line above `target` is about: `target`, or the
-- line after the doc comment that starts there.
anchorLine : M.Map Int (Int, Bool) -> Int -> Int
anchorLine extents target = match M.get target extents
  Some (_, True) => afterComments extents target + 1
  _ => target

-- The last line of the run of consecutive comments that starts at line `t`.
afterComments : M.Map Int (Int, Bool) -> Int -> Int
afterComments extents t = match M.get t extents
  Some (lastLine, _) => match M.get (lastLine + 1) extents
    Some _ => afterComments extents (lastLine + 1)
    None => lastLine
  None => t - 1

widenDirective : M.Map Int Int ->
  M.Map Int Int ->
  M.Map Int (Int, Bool) ->
  Comment ->
  Directive ->
  Directive
widenDirective ends headEnds extents c (Directive own (DScopeLine target) names)
  | target == commentLine c + 1 =
    let anchor = anchorLine extents target
    match M.get anchor ends
      Some lastLine =>
        let headLine = optionOr anchor (M.get anchor headEnds)
        Directive
          own
          (DScopeSpan target (max headLine (max target lastLine)))
          names
      None => Directive own (DScopeLine target) names
widenDirective _ _ _ _ d = d

dirToList : Option Directive -> List Directive
dirToList None = []
dirToList (Some d) = [d]

-- A comment becomes a directive iff it is a `--` line comment whose trimmed body
-- (after the `--`) starts with a directive keyword.  `commentText` includes the
-- delimiters, so we strip a leading `--` then re-trim.
export
parseDirective : Comment -> Option Directive
parseDirective c =
  let body = trimWs (commentText c)
  if startsWith "--" body then
    parseDirectiveBody
      (commentLine c)
      (trimWs (stringSlice 2 (stringLength body) body))
  else
    None

lintDisableNextLineRe : Regex
lintDisableNextLineRe = keywordRe "lint-disable-next-line"

lintDisableLineRe : Regex
lintDisableLineRe = keywordRe "lint-disable-line"

lintDisableFileRe : Regex
lintDisableFileRe = keywordRe "lint-disable-file"

-- `kw` at the start of `s`, followed by end-of-string or whitespace (so
-- `lint-disable-lineXYZ` does NOT match `lint-disable-line`), with the
-- remainder captured in group 1.
keywordRe : String -> Regex
keywordRe kw = compileOrPanic ("^" ++ escape kw ++ "($|[ \\t].*)$")

parseDirectiveBody : Int -> String -> Option Directive
parseDirectiveBody line s =
  if startsWith "lint-" s then parseDirectiveKeyword line s else None

-- Every directive keyword begins `lint-`, so `parseDirectiveBody` only reaches
-- the regexes for text that can match one.
parseDirectiveKeyword : Int -> String -> Option Directive
parseDirectiveKeyword line s = match matchKeyword lintDisableNextLineRe s
  Some names =>
    Some (Directive line (DScopeLine (line + 1)) (parseRuleNames names))
  None => match matchKeyword lintDisableLineRe s
    Some names => Some (Directive line (DScopeLine line) (parseRuleNames names))
    None =>
      map
        (names => Directive line DScopeFile (parseRuleNames names))
        (matchKeyword lintDisableFileRe s)

-- If `s` matches `re` (`keywordRe`'s keyword-plus-boundary shape), return the
-- trimmed remainder (the rule-name list) captured in group 1; else None.
matchKeyword : Regex -> String -> Option String
matchKeyword re s = do
  m <- reFind re s
  match m.groups
    (Some g) :: _ => Some (trimWs g.text)
    _ => None

-- Split a rule-name list on commas and/or spaces, dropping empty fragments.
parseRuleNames : String -> List String
parseRuleNames s =
  filterList nonEmptyStr (flatMap (splitOnChar ' ') (splitOnChar ',' s))

nonEmptyStr : String -> Bool
nonEmptyStr n = n /= ""

-- trim ASCII whitespace from both ends. Narrower than stdlib `string.trim`
-- (space/tab/CR/LF only, vs. `isSpace`'s VT, FF, the control separators and
-- the non-ASCII spaces) — inputs here are
-- lint-directive comment bodies, where a stray VT/FF is plausible source
-- text and swapping to `trim` would silently change what counts as a
-- directive boundary.
export
trimWs : String -> String
-- lint-disable-next-line rule-stdlib-reimpl
trimWs s =
  let cs = stringToChars s
  let n = arrayLength cs
  let a = trimWsStart cs n 0
  let b = trimWsEnd cs a n
  stringSlice a b s

trimWsStart : Array Char -> Int -> Int -> Int
trimWsStart cs n i0 = go i0
  where
    go i
      | i >= n = i
      | isWsChar (arrayGetUnsafe i cs) = go (i + 1)
      | otherwise = i

trimWsEnd : Array Char -> Int -> Int -> Int
trimWsEnd cs a n0 = go n0
  where
    go n
      | n <= a = a
      | isWsChar (arrayGetUnsafe (n - 1) cs) = go (n - 1)
      | otherwise = n

isWsChar : Char -> Bool
isWsChar c = c == ' ' || c == '\t' || c == '\r' || c == '\n'

-- ── small AST helpers ─────────────────────────────────────────────────────────

-- strip the transparent ELoc wrapper(s) to reach the real node
export
unwrapLoc : Expr -> Expr
unwrapLoc (ELoc _ e) = unwrapLoc e
unwrapLoc e = e

-- The span of the first located node in `e`.
export
firstLoc : Expr -> Option Loc
firstLoc (ELoc l _) = Some l
firstLoc e = findMap firstLoc (childExprs e)

-- ── per-decl source locations (Task B) ─────────────────────────────────────────
-- `Positions` carries one `DeclPos` per top-level decl, parallel to the decl
-- list.  We pair each decl with `Some (Loc … startLine 0 startLine 0)` so a rule
-- can stamp its finding with the decl's REAL start line (decls themselves carry
-- no `Loc`).  This is the only location source the carat path (CLI) needs; the
-- golden line format (`findingLine`) ignores it, so goldens stay location-stripped.
export
declLocList : Positions -> List Decl -> List (Decl, Option Loc)
declLocList pos prog = zipDeclLoc prog (positionsDecls pos)

zipDeclLoc : List Decl -> List DeclPos -> List (Decl, Option Loc)
zipDeclLoc [] _ = []
zipDeclLoc (d :: ds) [] = (d, None) :: zipDeclLoc ds []
zipDeclLoc (d :: ds) (p :: ps) = (d, Some (declPosToLoc p)) :: zipDeclLoc ds ps

declPosToLoc : DeclPos -> Loc
declPosToLoc p = lineLoc "" (declPosLine p)

-- The location of a finding that has a line and no column: the start of the
-- line, at column 0 as every other location counts.
export
lineLoc : String -> Int -> Loc
lineLoc file line = Loc file line 0 line 0

-- ── helpers used by two or more rules ───────────────────────────────────────────

export
isBareParam : String -> Pat -> Bool
isBareParam p (PVar q _ _) = p == q
isBareParam _ _ = False

-- ── SHARED detector (rule-match-on-param + rule-destructure-in-param) ──────────
-- The function-clause body (under `ELoc`) is a `match <p>` whose scrutinee is a
-- bare-`PVar p` parameter at position `k` in `pats`.  Returns `(p, k, arms)`.
-- Arm-count / guard / irrefutability gates live in each rule.  `paramIndex`
-- only yields `Some` when a bare `PVar p` parameter exists, so a `Some` result
-- already guarantees the scrutinee is a bare parameter.
export
matchBodyOnBareParam : List Pat -> Expr -> Option (String, Int, List Arm)
matchBodyOnBareParam pats body = match unwrapLoc body
  EMatch scrut arms => match unwrapLoc scrut
    EVar p => map (k => (p, k, arms)) (paramIndex p pats)
    _ => None
  _ => None

export
patIsWild : Pat -> Bool
patIsWild PWild = True
patIsWild (PVar n _ _) = n == guardMissName
patIsWild _ = False

-- Does the arm's pattern, in the place of parameter `k`, bind a name that another
-- parameter binds too?  The arm shadows it, and a parameter list may not.
export
armRebindsParam : List Pat -> Int -> Arm -> Bool
armRebindsParam pats k (Arm pat _ _) =
  let others = flatMap patBoundNames (take k pats ++ drop (k + 1) pats)
  any (n => elem n others) (patBoundNames pat)

-- position of the first bare-`PVar p` parameter
paramIndex : String -> List Pat -> Option Int
paramIndex p pats = paramIndexGo p pats 0

paramIndexGo : String -> List Pat -> Int -> Option Int
paramIndexGo _ [] _ = None
paramIndexGo p (pat :: rest) i
  | isBareParam p pat = Some i
  | otherwise = paramIndexGo p rest (i + 1)

-- one clause: replace the param at position k with the arm pattern, body = arm
-- rhs.  Special case: a `PWild` arm whose body references the scrutinee `p` is
-- rendered with `PVar p` instead of `_`, re-binding the scrutinee so the body's
-- reference stays valid (the bail in the match-param fix has already rejected any
-- UNSAFE — non-wildcard — mention).
export
armToClause : Bool -> String -> String -> List Pat -> Int -> Arm -> Decl
armToClause vis name p pats k (Arm pat _ body) =
  let cpat =
    if patIsWild pat && wholeWordIn p (exprToString body) then
      PVar p (Loc "" 0 0 0 0) noBinderId
    else
      pat
  DFunDef vis name (replaceAt k cpat pats) body noDeclLoc noBinderId

replaceAt : Int -> a -> List a -> List a
replaceAt _ _ [] = []
replaceAt 0 x (_ :: rest) = x :: rest
replaceAt n x (y :: rest) = y :: replaceAt (n - 1) x rest

-- whole-word (identifier-token) occurrence of `name` in `s`.  Boundaries are any
-- non-identifier char (isAlnum covers alnum/_/').  Over-matches into string
-- literals etc. — that only makes the fix gate MORE conservative, never less.
--
-- The boundary is a hand-built CONSUMING class around the escaped name
-- (`(?:^|[^A-Za-z0-9_'])…(?:$|[^A-Za-z0-9_'])`) rather than the engine's
-- built-in `\b`, which is ASCII `[A-Za-z0-9_]` only and would narrow a name
-- ending in `'`. `isMatch` tries every start position independently (it is
-- not a left-to-right non-overlapping scan), so this is safe for a plain
-- existence check even though the class is consuming.
export
wholeWordIn : String -> String -> Bool
wholeWordIn name s = isMatch (compileOrPanic (wholeWordPattern name)) s

wholeWordPattern : String -> String
wholeWordPattern name =
  "(?:^|[^A-Za-z0-9_'])" ++ escape name ++ "(?:$|[^A-Za-z0-9_'])"

-- the constructor `c` belongs to a type declared (or built-in) with EXACTLY one
-- constructor — so a `c …` pattern can never fail to match.  An unknown ctor
-- (its type isn't visible in this file) is NOT provably single → False (SKIP).
export
ctorIsSingle : Oracle -> String -> Bool
ctorIsSingle orc c = match oGetCtorSiblings orc c
  -- the constructor's OWN declaration's set, not a round trip through its
  -- type's spelling, which two same-named types share
  Some ctors => listLen ctors == 1
  None => False

export
tyHeadName : Ty -> Option String
tyHeadName (TyCon { tyConName = n }) = Some n
tyHeadName (TyApp f _) = tyHeadName f
tyHeadName _ = None

-- The type variables of a type, in order and with repeats.
export
tyVarsOf : Ty -> List String
tyVarsOf (TyVar v) = [v]
tyVarsOf (TyCon {} | TyRow _ _ _ | TyAuth _ _) = []
tyVarsOf (TyApp a b | TyFun a b) = tyVarsOf a ++ tyVarsOf b
tyVarsOf (TyTuple ts) = flatMap tyVarsOf ts
tyVarsOf (TyConstrained cs t) = flatMap constrTyVars cs ++ tyVarsOf t
tyVarsOf (TyEffect _ _ t | TyNamed _ t _ | TyQual t _ _) = tyVarsOf t

-- Whether a type names the type constructor [n].
export
tyMentionsCon : String -> Ty -> Bool
tyMentionsCon n (TyCon { tyConName, ... }) = tyConName == n
tyMentionsCon _ (TyVar _ | TyRow _ _ _ | TyAuth _ _) = False
tyMentionsCon n (TyApp a b | TyFun a b) = tyMentionsCon n a || tyMentionsCon n b
tyMentionsCon n (TyTuple ts) = any (tyMentionsCon n) ts
tyMentionsCon n (TyConstrained _ t) = tyMentionsCon n t
tyMentionsCon n (TyEffect _ _ t | TyNamed _ t _ | TyQual t _ _) =
  tyMentionsCon n t

constrTyVars : Constraint -> List String
constrTyVars c = flatMap tyVarsOf c.constraintArgs

export
topDefNameL : (Decl, Option Loc) -> List (String, Option Loc)
topDefNameL (DFunDef _ name _ _ _ _, loc) = [(name, loc)]
topDefNameL (DAttrib _ d, loc) = topDefNameL (d, loc)
topDefNameL _ = []

-- keep the first (name, loc) per distinct name, preserving order
export
dedupeNamesLoc : List (String, Option Loc) -> List (String, Option Loc)
dedupeNamesLoc xs = dedupBy fst xs

-- Every top-level `DFunDef` clause keyed by function name, in source order:
-- one pass, so a rule that asks about each name does not rescan the file for it.
export
clauseTable : List Decl -> M.Map String (List (List Pat, Expr))
clauseTable prog =
  M.mapWithKey (_ cs => reverse cs) (fold clauseTableAdd (M.fromList []) prog)

clauseTableAdd : M.Map String (List (List Pat, Expr)) ->
  Decl ->
  M.Map String (List (List Pat, Expr))
clauseTableAdd m (DAttrib _ d) = clauseTableAdd m d
clauseTableAdd m (DFunDef _ n ps body _ _) = M.insertWith (++) n [(ps, body)] m
clauseTableAdd m _ = m

-- The parser wraps every expr production in a transparent `ELoc` (span info
-- for diagnostics) — mirrors `frontend/parser.mdk`'s own private `stripLoc`,
-- unexported there, so a shape match here must peel it locally.
export
stripELoc : Expr -> Expr
stripELoc (ELoc _ e) = stripELoc e
stripELoc e = e

-- Flattens a curried application spine: `f a b` is `EApp (EApp f a) b`.
export
appSpineOf : Expr -> (Expr, List Expr)
appSpineOf e = appSpineGo e []

-- The arguments of a curried application spine.
export
appArgsOf : Expr -> List Expr
appArgsOf e = match appSpineOf e
  (_, args) => args

appSpineGo : Expr -> List Expr -> (Expr, List Expr)
appSpineGo e acc = match stripELoc e
  EApp f a => appSpineGo f (a :: acc)
  other => (other, acc)

export
paramNameOf : Pat -> Option String
paramNameOf (PVar n _ _) = Some n
paramNameOf _ = None

export
memberLocalIfOrigin : String -> UseMember -> Option String
memberLocalIfOrigin stdName (UseMember origin _ _ alias) =
  if origin == stdName then Some (optionOr origin alias) else None

export
lastSegOf : List String -> String
lastSegOf segments = optionOr "" (last segments)

-- an `EVar x` leaf (under any ELoc wrapper)
export
isEVarNamed : String -> Expr -> Bool
isEVarNamed x e = match unwrapLoc e
  EVar w => w == x
  _ => False

-- does `x` occur (conservatively: anywhere) in `e`?  A nested binder re-binding
-- `x` only makes this OVER-count → we bail (safe), never rewrite unsoundly.
export
mentionsVar : String -> Expr -> Bool
mentionsVar x e = match unwrapLoc e
  EVar w => w == x
  e2 => anyList (mentionsVar x) (childExprs e2)

-- How often `x` occurs in `e`.  A nested binder of the same name only makes this
-- count more.
export
countVar : String -> Expr -> Int
countVar x e = match unwrapLoc e
  EVar w => if w == x then 1 else 0
  e2 => sum (map (countVar x) (childExprs e2))

implMethodsBodyKey : List ImplMethod -> String
implMethodsBodyKey ms = joinNl (map implMethodBodySexp ms)

implMethodBodySexp : ImplMethod -> String
implMethodBodySexp (ImplMethod _ _ body) = exprSexp body

-- if `arg` is `f x` — x as the SOLE final argument, `f` not mentioning x —
-- return `Some f` (the eta-reduced function); else `None`.
export
andThenEtaFn : String -> Expr -> Option Expr
andThenEtaFn x arg = match unwrapLoc arg
  EApp f lastArg if isEVarNamed x lastArg && not (mentionsVar x f) => Some f
  _ => None

-- The function a lambda `x => arg` can be replaced by without moving work out of its
-- calls: `f` where `arg` is `f x`.  In `g y x` the call `g y` is made once for each
-- element, and not at all for none; as the argument itself it would be made once.
export
etaNameFn : String -> Expr -> Option Expr
etaNameFn x arg = do
  f <- andThenEtaFn x arg
  if isName f then Some f else None

export
isName : Expr -> Bool
isName e = match unwrapLoc e
  EVar _ => True
  _ => False

-- ══ local-expression rewrite rules (shared generic walk) ═══════════════════════
-- A rule whose finding is one AST node replaced by an equivalent one supplies
-- only:
--   * a detector `Expr -> Option Expr` matching the RAW node (NOT under its outer
--     `ELoc` — `childExprs` descends through `ELoc`, so matching the wrapper too
--     would double-count).  It returns the rewritten node.
--   * an excluded-decl-name predicate (a rule whose target idiom IS the body of a
--     stdlib primitive it rewrites TO — `isEven`/`isOdd` for rule-rem-parity,
--     `when`/`unless` for rule-when-unless — must skip that primitive's own
--     definition, or it would rewrite the body to an infinite self-reference).
-- The check is a visitor; the fix is the one bottom-up rewriter below.  Every
-- rewrite is EXACTLY equivalent (see each rule's soundness note), so the
-- self-compile fixpoint stays byte-identical after the tree is fixed.

-- generic bottom-up rewrite: rebuild children first, THEN apply the node-local
-- transform `f` at this (child-rewritten) node.  Bottom-up so a rewrite exposed by
-- an inner one (`not (not (not x))`) is re-collapsed by the enclosing node.
rewriteExprBU : (Expr -> Expr) -> Expr -> Expr
rewriteExprBU f e = f (mapChildExprs (rewriteExprBU f) e)

-- turn a detector into a total node transform (identity where it does not fire).
export
detApply : (Expr -> Option Expr) -> Expr -> Expr
detApply det e = optionOr e (det e)

-- ── generic check driver ──────────────────────────────────────────────────────
-- The visitor a detector-based rule registers: one finding per detector hit on
-- any node of any body the dispatch walk reaches (clause, impl method, interface
-- default, test, prop, let-group binding), skipping bodies whose owner name the
-- exclusion predicate rejects.  `mkFinding loc rewritten` builds the rule's
-- message from the rewritten node; `loc` is the hit's own location, the
-- nearest `ELoc` enclosing it, else the declaration's.
export
exprRuleVisitors : (String -> Bool) ->
  (Expr -> Option Expr) ->
  (Option Loc -> Expr -> Finding) ->
  List Visitor
exprRuleVisitors excl det mkFinding =
  exprRuleEditVisitors excl det (_ _ _ => None) (loc hit _ => mkFinding loc hit)

-- `exprRuleVisitors` whose findings carry a span fix: the same detector and the
-- same gate, with `fixOf ctx e rewritten` as each finding's fix.  The fix is
-- `None` where the rule withholds it; the finding is reported either way.
export
exprRuleEditVisitors : (String -> Bool) ->
  (Expr -> Option Expr) ->
  (Ctx -> Expr -> Expr -> Option Fix) ->
  (Option Loc -> Expr -> Memo (Option Fix) -> Finding) ->
  List Visitor
exprRuleEditVisitors excl det fixOf mkFinding =
  [OnAnyExpr (exprRuleEditHit excl det fixOf mkFinding)]

exprRuleEditHit : (String -> Bool) ->
  (Expr -> Option Expr) ->
  (Ctx -> Expr -> Expr -> Option Fix) ->
  (Option Loc -> Expr -> Memo (Option Fix) -> Finding) ->
  Ctx ->
  Expr ->
  List Finding
exprRuleEditHit excl det fixOf mkFinding ctx e
  | not ctx.ctxInTest && excl ctx.ctxDeclName = []
  | otherwise = match det e
    Some hit =>
      [mkFinding (nodeLoc ctx e) hit (fixLater (_ => fixOf ctx e hit))]
    None => []

-- [fix] on the declaration under the attributes of a declaration, which keeps
-- them.  A fix that makes several declarations of it is dropped: the attributes
-- stand over one.
export
underAttributes : (Decl -> Option (List Decl)) -> Decl -> Option (List Decl)
underAttributes fix (DAttrib attrs d) = match underAttributes fix d
  Some [d2] => Some [DAttrib attrs d2]
  _ => None
underAttributes fix d = fix d

-- ── generic fix driver ────────────────────────────────────────────────────────
-- Rebuild the decl's bodies with `rw` and return `Some [newDecl]` only when the
-- location-stripped sexp changed (the change-detection every fixer uses).  `excl`
-- skips a function by name.  `tests` also descends into a `test` or `prop` body:
-- the other rules' findings reach test bodies but their fixers leave them alone,
-- and a rewrite there is each rule's own decision (the test-import
-- reconciliation in `lint_walk` is what makes it safe for the verb rules).  A
-- fixer sees a `Decl`, not a `Ctx`, so "in a test" is the decl's own shape.
declBodyFix : Bool ->
  (String -> Bool) ->
  (Expr -> Expr) ->
  Decl ->
  Option (List Decl)
declBodyFix tests excl rw d0 = go d0
  where
    go (DFunDef vis name pats body site bid)
      | excl name = None
      | otherwise = bodyFix (b => DFunDef vis name pats b site bid) rw body
    go (d@(DAttrib _ _)) = underAttributes go d
    go (d@(DImpl { implOrigin = _, methods })) =
      let methods2 = map (fixImplMethodWith excl rw) methods
      if implMethodsBodyKey methods2 == implMethodsBodyKey methods then
        None
      else
        -- An update, since a declaration built anew would lose its identity.
        Some [DImpl { d | methods = methods2 }]
    go (DTest pub name loc body)
      | tests = bodyFix (DTest pub name loc) rw body
    go (DProp pub name ps loc body)
      | tests = bodyFix (DProp pub name ps loc) rw body
    go (DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DInterface {} | DTypeAlias {} | DNewtype {} | DLetGroup _ _ | DTest _ _ _ _ | DProp _ _ _ _ _) =
      None

fixImplMethodWith : (String -> Bool) ->
  (Expr -> Expr) ->
  ImplMethod ->
  ImplMethod
fixImplMethodWith excl rw (ImplMethod nm ps body)
  | excl nm = ImplMethod nm ps body
  | otherwise = ImplMethod nm ps (rw body)

-- `rebuild` is the constructor with everything but the body already applied.
bodyFix : (Expr -> Decl) -> (Expr -> Expr) -> Expr -> Option (List Decl)
bodyFix rebuild rw body =
  let body2 = rw body
  if exprSexp body2 == exprSexp body then None else Some [rebuild body2]

-- Fix by a node-local transform `f` applied bottom-up.
export
exprRuleFix : (String -> Bool) -> (Expr -> Expr) -> Decl -> Option (List Decl)
exprRuleFix excl f d = declBodyFix False excl (rewriteExprBU f) d

-- no decls are excluded by name (the common case)
export
noExcl : String -> Bool
noExcl _ = False

-- `exprRuleFix` that also rewrites `test` and `prop` bodies.
export
exprRuleFixTestDecls : (String -> Bool) ->
  (Expr -> Expr) ->
  Decl ->
  Option (List Decl)
exprRuleFixTestDecls excl f d = declBodyFix True excl (rewriteExprBU f) d

-- ── head collection ───────────────────────────────────────────────────────────
-- For a rule that reports a pattern's outermost node and then CONSUMES it: `pick`
-- returns the finding payload plus the sub-expressions to keep searching (the
-- parts of the matched node that are not themselves the pattern); on no match
-- the search continues into every child.  `declHeadHits` runs it over each body
-- of a declaration.
collectHeads : (Expr -> Option (a, List Expr)) -> Expr -> List a
collectHeads pick e = match pick e
  Some (hit, rest) => hit :: flatMap (collectHeads pick) rest
  None => flatMap (collectHeads pick) (childExprs e)

export
declHeadHits : (Expr -> Option (a, List Expr)) -> Decl -> List a
declHeadHits pick d = flatMap (declBodyHeads pick) (declBodies d)

declBodyHeads : (Expr -> Option (a, List Expr)) -> DeclBody -> List a
declBodyHeads pick (DeclBody _ body) = collectHeads pick body

-- ── shared node predicates ────────────────────────────────────────────────────

-- `e` is a logical negation `not X`; return the negated operand `X`.  `not` parses
-- to `EApp (EVar "not") X`.
--
-- `!x` is no negation: it reads a `Ref`.
export
notArgOf : Expr -> Option Expr
notArgOf (EApp hd x) = if isEVarNamed "not" hd then Some x else None
notArgOf _ = None

export
isTrueLit : Expr -> Bool
isTrueLit e = isEVarNamed "True" e

export
isFalseLit : Expr -> Bool
isFalseLit e = isEVarNamed "False" e

export
isBoolLit : Expr -> Bool
isBoolLit e = isTrueLit e || isFalseLit e

-- ── span-edit fixes ──────────────────────────────────────────────────────────
-- A rule that rewrites one expression builds its fix from these.  The edit
-- replaces the node's own span, with the replacement bracketed for the
-- kind of expression it now sits in.

-- The span covering two spans, in source order.
joinLocs : Option Loc -> Option Loc -> Option Loc
joinLocs (Some (Loc f sl sc _ _)) (Some (Loc _ _ _ el ec)) =
  Some (Loc f sl sc el ec)
joinLocs _ _ = None

-- The extent of an application or operator expression the parser leaves
-- bare: from the `ELoc`s of its operands, `None` when an operand is a node
-- whose own tokens no `ELoc` covers (a prefix operator, a field access).
export
tightSpan : Expr -> Option Loc
tightSpan (ELoc l _) = Some l
tightSpan (EApp f x) = joinLocs (tightSpan f) (tightSpan x)
tightSpan (EBinOp _ a b _) = joinLocs (tightSpan a) (tightSpan b)
tightSpan (ELit _ | EVar _ | ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EAnnot _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  None

-- Where a finding about the node being visited points: the node's own extent,
-- else the nearest located node around it, else its declaration's first line.
export
exprLoc : Ctx -> Option Loc
exprLoc ctx = orElseLoc ctx.ctxOwn (orElseLoc ctx.ctxSpan ctx.ctxDeclLoc)

-- The span a replacement of the node being visited takes: the node's own
-- wrapper, brackets included, else the extent of its operands.
nodeSpan : Ctx -> Expr -> Option Loc
nodeSpan ctx e = match ctx.ctxOwn
  Some l => Some l
  None => tightSpan e

-- Where a finding about the visited node `e` points: the node's own extent,
-- else the nearest located node around it.  A bare application or operator
-- inside a `do` block or a `match` arm therefore reports at its own first
-- token, and only a node with no extent of its own reports where its enclosing
-- node starts.
export
nodeLoc : Ctx -> Expr -> Option Loc
nodeLoc ctx e = orElseLoc (nodeSpan ctx e) ctx.ctxSpan

-- The same for a sub-node `e` a rule holds, which has no `Ctx` of its own: its
-- operands' extent, else `fallback`.
export
subNodeLoc : Option Loc -> Expr -> Option Loc
subNodeLoc fallback e = orElseLoc (tightSpan e) fallback

-- How tightly the printed `e` binds: an atom reads the same in any position,
-- anything else is bracketed where its parent would regroup it.
export
bindingOf : Expr -> Binding
bindingOf e = match unwrapLoc e
  EVar _ => Closed
  ELit _ => Closed
  ENumLit _ _ _ => Closed
  EApp _ _ => Applied
  ETuple _ => Closed
  EListLit _ => Closed
  EArrayLit _ => Closed
  EStringInterp _ => Closed
  ESection _ => Closed
  EFieldAccess _ _ _ => Closed
  _ => Open

-- A fix of the given applicability replacing `span` with `text` bracketed for
-- `ctx`'s parent, or `None` when there is no span or the text spans lines (the
-- printer knows nothing of the indentation it lands in).
export
replaceFix : Applicability ->
  String ->
  Option Loc ->
  Binding ->
  Ctx ->
  String ->
  Option Fix
replaceFix applicability message span binding ctx text
  | elem '\n' (stringToChars text) = None
  | otherwise =
    map
      (loc => Fix {
        fixApplicability = applicability,
        fixEdits = [FixEdit loc (parenIfNeeded binding ctx.ctxParent text)],
        fixMessage = message,
      })
      span

-- `replaceFix` for the rewrite of the expression `e` itself: `rewritten` replaces
-- `e`'s node and is bracketed by its own binding strength.
export
replaceNodeFix : Applicability -> String -> Ctx -> Expr -> Expr -> Option Fix
replaceNodeFix applicability message ctx e rewritten =
  replaceFix
    applicability
    message
    (nodeSpan ctx e)
    (bindingOf rewritten)
    ctx
    (exprToString rewritten)

-- A constructor spelling: `Some`, `M.Tip`.  Its application builds data.
-- `name_scope.spellingNs` is the one copy of the rule.
export
isCtorName : String -> Bool
isCtorName n = spellingNs n == NsCtor

-- A constructor or a module qualifier standing alone.
export
isCtorRef : Expr -> Bool
isCtorRef e = match unwrapLoc e
  EVar n => isCtorName n
  _ => False

-- `C x => x`: the arm hands the payload of `C` back.
export
isIdentityArm : String -> Pat -> Expr -> Bool
isIdentityArm ctor (PCon c _ [PVar x _ _]) body =
  c == ctor && isEVarNamed x body
isIdentityArm _ _ _ = False

-- Whether `e` can be passed where a lazily evaluated arm stood without changing
-- when it is evaluated or whether it is: a literal, a constructor, or a name
-- bound by a parameter, lambda, `let`, `match` arm or `do` bind.  A file-level
-- name is excluded: it may be a top-level value or an imported one, and this check
-- does not tell which, so it is not assumed safe to pass eagerly.
export
movableDefault : FileFacts -> Expr -> Bool
movableDefault facts e = match unwrapLoc e
  ELit _ => True
  ENumLit _ _ _ => True
  EVar n => isCtorName n || strictLocal facts e
  _ => False

strictLocal : FileFacts -> Expr -> Bool
strictLocal facts e = match varSite e
  Some l => match binderOf (factScopes facts) l
    Some b => strictKind b.binderKind
    None => False
  None => False

strictKind : BinderKind -> Bool
strictKind BParam = True
strictKind BLet = True
strictKind BLambda = True
strictKind BMatchArm = True
strictKind BDoBind = True
strictKind _ = False

-- The span of the `ELoc` around `e`, which takes in the brackets of a
-- parenthesised node.
export
outerStart : Expr -> Option Loc
outerStart (ELoc l _) = Some l
outerStart _ = None

-- The location that starts first.
export
earlier : Loc -> Loc -> Loc
earlier a b = match (a, b)
  (Loc _ al ac _ _, Loc _ bl bc _ _) =>
    if al < bl || al == bl && ac <= bc then a else b

-- A finding message is one line; the printer wraps a long rewrite, so its line
-- breaks are folded back into single spaces.
export
oneLine : String -> String
oneLine t = unwords (words t)

-- The name an application spine calls, "" when its head is not a name.
export
calledName : Expr -> String
calledName e = match unwrapLoc e
  EApp f _ => calledName f
  EVar n => n
  _ => ""

-- The span of the identifier a use stands on: the innermost `ELoc` over an `EVar`.
export
varSite : Expr -> Option Loc
varSite (ELoc l inner) = match varSite inner
  Some inner2 => Some inner2
  None => match inner
    EVar _ => Some l
    _ => None
varSite _ = None

-- Whether an `import m.*` of the file may bring `name` into scope: `m` exports
-- it, or `m` is a module the stdlib index cannot vouch for: unknown to the
-- stdlib, or a file of the project that shadows the stdlib module's name.
wildBinds : StdlibIndex -> FileFacts -> String -> Bool
wildBinds idx facts name =
  any (wildMayBind idx facts.ffLocalMods name) (wildImports (factScopes facts))

wildMayBind : StdlibIndex -> List String -> String -> List String -> Bool
wildMayBind idx localMods name path =
  let modName = joinWith "." path
  elem modName localMods
    || not (stdlibKnowsModule idx modName)
    || isSome (stdlibSigIn idx modName name)

varName : Expr -> String
varName e = match unwrapLoc e
  EVar n => n
  _ => ""

-- Whether the use `hd` of a prelude name means the prelude's: no binder in
-- the file resolves it and no wildcard import may bring the name.  A use whose
-- site is unknown is not provable, so it counts as rebound.
export
usesPreludeName : StdlibIndex -> FileFacts -> Expr -> Bool
usesPreludeName idx facts hd = match varSite hd
  Some l =>
    isNone (binderOf (factScopes facts) l)
      && not (wildBinds idx facts (varName hd))
  None => False

-- Whether the use `hd` means the export of the library module [home] so named: the file
-- lists it, under that name, in an import of [home], or has `import home.*` and no other
-- wildcard import that may bring the name.  A project's own module [home] is not the
-- library's.
export
usesModuleName : StdlibIndex -> FileFacts -> String -> Expr -> Bool
usesModuleName idx facts home hd = match varSite hd
  None => False
  Some l =>
    not (elem home facts.ffLocalMods)
      && (match binderOf (factScopes facts) l
        Some b =>
          b.binderKind == BImport
            && b.binderFrom == [home]
            && b.binderOrigin == varName hd
        None =>
          filter
              (wildMayBind idx facts.ffLocalMods (varName hd))
              (wildImports (factScopes facts))
            == [[home]])

-- Whether the file binds `name` anywhere, or a wildcard import may.
bindsName : StdlibIndex -> FileFacts -> String -> Bool
bindsName idx facts name =
  not (isEmpty (bindersNamed (factScopes facts) name))
    || wildBinds idx facts name

-- Whether a call to `name` written into the body `ctx` sits in would not be
-- the prelude's: the file or a wildcard import binds it, or it is the name of
-- the method being defined, so the call would be the method calling itself.  A
-- test's or prop's owner name is its description, not a binder.
export
rebinds : StdlibIndex -> FileFacts -> Ctx -> String -> Bool
rebinds idx facts ctx name =
  not ctx.ctxInTest && ctx.ctxDeclName == name || bindsName idx facts name

-- The 1-based line of the source, `None` past the end.
export
sourceLine : FileFacts -> Int -> Option String
sourceLine facts n = arrayGet (n - 1) (factLines facts)

-- Whether the character at line `sl`, column `sc` of the source is `(`.
export
parenAt : FileFacts -> Int -> Int -> Bool
parenAt facts sl sc = match sourceLine facts sl
  Some l => stringSlice sc (sc + 1) l == "("
  None => False

-- Whether `span` runs from a `(` to its closing `)`: the extent an `ELoc` takes
-- for a parenthesised node, as opposed to one that merely starts at a bracket.
export
parenSpan : FileFacts -> Loc -> Bool
parenSpan facts (Loc _ sl sc el ec) =
  parenAt facts sl sc
    && (match sourceLine facts el
      Some l => stringSlice (ec - 1) ec l == ")"
      None => False)

-- The span a replacement of a node takes, given the node's own extent `tight`
-- and the extent of the brackets around it, `own` (`None` when it has none).
-- `Closed` text reads the same bare in any position, so it takes the brackets
-- with it; any other text keeps them.
export
replaceSpan : Binding -> Option Loc -> Option Loc -> Option Loc
replaceSpan Closed (Some own) _ = Some own
replaceSpan _ _ tight = tight

-- ── rule: match-to-map ────────────────────────────────────────────────────────
-- A 2-arm `match` on an Option or Result that structurally IS a functor `map`
-- over the success side — rewrite to `map f o` (hlint "use fmap").  Fires on
-- EXACTLY these two shapes (the mapError/bimap variants fire nowhere in-tree):
--   Option: `match o { None => None; Some p => Some <expr> }` → `map (p => <expr>) o`
--   Result: `match r { Err v => Err v; Ok  p => Ok  <expr> }` → `map (p => <expr>) r`
-- Arm order is either way.  ETA-REDUCE to `map f o` when `<expr>` is exactly
-- `f p` (p the plain binder used once as the sole/last argument, `f` not
-- mentioning p).  Firing conditions (census-precision ~100%):
--   (1) EXACTLY 2 arms, NO guards, flat single-expression bodies.
--   (2) ONE Option ctor-pair (None+Some) or ONE Result ctor-pair (Err+Ok); these
--       ctor names belong only to the prelude Option/Result types, so keying off
--       the arm patterns is sound with no type inference.
--   (3) the PASSTHROUGH arm reconstructs VERBATIM: `None => None`, or `Err v =>
--       Err v` with the SAME identifier v (rejects `Err e => Err (…e…)` rebuilds
--       and `None => Some …`).
--   (4) LINCHPIN — the transform arm's body HEAD is literally the SAME ctor
--       wrapping an expression (`Some <expr>` / `Ok <expr>`).  This excludes the
--       `Ok x => f x` / `Ok x => andThen …` BIND chains (they UNWRAP, no re-wrap)
--       which are `andThen`/monadic, NOT map.
-- No self-reference risk: the prelude `map` impls are multi-clause function
-- clauses, not a scrutinee `EMatch`, so `map`'s own definition never fires.

-- pattern is a nullary `PCon name` (e.g. `None`)
export
isNilPCon : String -> Pat -> Bool
isNilPCon name (PCon n _ []) = n == name
isNilPCon _ _ = False

-- transform arm: `PCon ctor [binder] => <ctor> <expr>` — the body head is
-- LITERALLY `ctor` (condition 4).  Returns `(binder, <expr>)`.
export
matchToMapTransform : String -> Pat -> Expr -> Option (Pat, Expr)
matchToMapTransform ctor (PCon c _ [binder]) body
  | c == ctor = match unwrapLoc body
    EApp hd inner => if isEVarNamed ctor hd then Some (binder, inner) else None
    _ => None
matchToMapTransform _ _ _ = None

-- Arm `PCon ctor [v] => <ctor> v` — unwraps and re-wraps the SAME identifier v,
-- so the arm is the identity on that constructor.  Rejects a rebuild
-- (`Err e => Err (wrap e)`) and a ctor swap (`None => Some …`).
export
ctorVarPassthru : String -> Pat -> Expr -> Bool
ctorVarPassthru ctor (PCon c _ [PVar v _ _]) body
  | c == ctor = match unwrapLoc body
    EApp hd arg => isEVarNamed ctor hd && isEVarNamed v arg
    _ => False
ctorVarPassthru _ _ _ = False

-- Result passthrough arm: `Err v => Err v` with the SAME identifier v (condition 3).
export
matchToMapErrPassthru : Pat -> Expr -> Bool
matchToMapErrPassthru p body = ctorVarPassthru "Err" p body

-- the scrutinee of a `match`, or the expression itself when it is not one.
export
matchScrutOf : Expr -> Expr
matchScrutOf e = match unwrapLoc e
  EMatch s _ => s
  _ => e

-- The code portion of every source line (text before the line's comment, or the
-- whole line when it has none), by one linear merge of the line list against the
-- comment list — both are in ascending line order.
export
codePortions : List String -> List Comment -> Int -> List String
codePortions [] _ _ = []
codePortions (l :: rest) [] n = l :: codePortions rest [] (n + 1)
codePortions (l :: rest) (c :: cs) n
  | commentLine c < n = codePortions (l :: rest) cs n
  | commentLine c == n =
    stringSlice 0 (commentCol c) l :: codePortions rest cs (n + 1)
  | otherwise = l :: codePortions rest (c :: cs) (n + 1)

-- The comments grouped into `CommentBlock`s against the code portion of each line.
export
commentBlocks : List Comment -> Array String -> List CommentBlock
commentBlocks [] _ = []
commentBlocks (c :: rest) codeLines =
  let line = commentLine c
  let trailing = trimWs (codeLineAt codeLines line) /= ""
  if trailing then
    let block = CommentBlock {
      blockFirst = line,
      blockLast = line,
      blockTrailing = True,
      blockText = commentText c,
    }
    block :: commentBlocks rest codeLines
  else match commentBlockExtend rest codeLines line (commentText c)
    (lastLine, text, rest2) =>
      let block = CommentBlock {
        blockFirst = line,
        blockLast = lastLine,
        blockTrailing = False,
        blockText = text,
      }
      block :: commentBlocks rest2 codeLines

commentBlockExtend : List Comment ->
  Array String ->
  Int ->
  String ->
  (Int, String, List Comment)
commentBlockExtend [] _ last text = (last, text, [])
commentBlockExtend (c :: rest) codeLines last text
  | commentLine c == last + 1
    && trimWs (codeLineAt codeLines (last + 1)) == "" =
    commentBlockExtend rest codeLines (last + 1) "\{text}\n\{commentText c}"
  | otherwise = (last, text, c :: rest)

-- The comments split into the block comments and the `--` comments with only
-- blanks before them on their line, against `srcLines`, the source split on
-- `\n`.  A comment in column 0 needs no look at its line.
export
proseComments : Array String -> List Comment -> ProseComments
proseComments srcLines comments =
  let (blocks, dashes) = partition isBlockComment comments
  ProseComments {
    proseBlocks = blocks,
    proseLines = filterList (ownLine srcLines) dashes,
  }

isBlockComment : Comment -> Bool
isBlockComment c = startsWith "{-" (commentText c)

ownLine : Array String -> Comment -> Bool
ownLine srcLines c =
  let i = commentLine c - 1
  commentCol c == 0
    || i >= 0
      && i < arrayLength srcLines
      && trim (stringSlice 0 (commentCol c) (arrayGetUnsafe i srcLines)) == ""

export
codeLineAt : Array String -> Int -> String
codeLineAt codeLines line
  | line >= 1 && line <= arrayLength codeLines =
    arrayGetUnsafe (line - 1) codeLines
  | otherwise = ""

-- Build a HashMap-as-set from a name list (membership testing only).
export
nameSetOf : List String -> HashMap String Unit
nameSetOf names =
  let s = new ()
  insertNames names s
  s

-- The span the fix replaces.  An unparenthesised `match` starts at its keyword,
-- which its own `ELoc` gives, but that `ELoc` runs to the layout token after the
-- block, past any comment or blank line that follows.  The end is therefore the
-- last arm's last token.  A parenthesised match is wrapped by the parentheses'
-- `ELoc`, which starts at `(` and ends at `)`, so it is exact as it stands.
export
matchSpan : FileFacts -> Ctx -> Expr -> Option Loc
matchSpan facts ctx (EMatch _ arms) = match (ctx.ctxOwn, lastArmSpan arms)
  (Some (own@(Loc f sl sc _ _)), Some (Loc _ _ _ el ec)) =>
    if parenAt facts sl sc then Some own else Some (Loc f sl sc el ec)
  _ => None
matchSpan _ _ _ = None

lastArmSpan : List Arm -> Option Loc
lastArmSpan arms = do
  (Arm _ _ body) <- last arms
  tightSpan body

export
ruleNameResliceInLoop : String
ruleNameResliceInLoop = "rule-reslice-in-loop"

export
ruleNameListAsSet : String
ruleNameListAsSet = "rule-list-as-set"

export
ruleNameWalkerWildcard : String
ruleNameWalkerWildcard = "rule-walker-wildcard"

export
ruleNameThreadedInvariant : String
ruleNameThreadedInvariant = "rule-threaded-invariant"

export
ruleNamePassthroughArm : String
ruleNamePassthroughArm = "rule-passthrough-arm"

export
ruleNameCommentStaleBacktick : String
ruleNameCommentStaleBacktick = "rule-comment-stale-backtick"

export
ruleNameDoctestEqualsTrue : String
ruleNameDoctestEqualsTrue = "rule-doctest-equals-true"

export
ruleNameCommentHistory : String
ruleNameCommentHistory = "rule-comment-history"

export
ruleNameCommentRuling : String
ruleNameCommentRuling = "rule-comment-ruling"

export
ruleNameCommentTombstone : String
ruleNameCommentTombstone = "rule-comment-tombstone"

export
ruleNameCommentEmoji : String
ruleNameCommentEmoji = "rule-comment-emoji"

export
ruleNameCommentDraft : String
ruleNameCommentDraft = "rule-comment-draft"

export
ruleNameCommentDeictic : String
ruleNameCommentDeictic = "rule-comment-deictic"

export
ruleNameCommentDeadPath : String
ruleNameCommentDeadPath = "rule-comment-dead-path"

export
ruleNameCommentProvenanceId : String
ruleNameCommentProvenanceId = "rule-comment-provenance-id"

export
ruleNameCommentShout : String
ruleNameCommentShout = "rule-comment-shout"

-- Columns of leading whitespace on a source line.
export
indentWidth : String -> Int
indentWidth l = stringLength l - stringLength (trimLeft l)

-- A line that is neither blank nor a `--` comment.
export
isCodeText : String -> Bool
isCodeText l = not (trim l == "" || startsWith "--" (trim l))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Constraint" true) (mem "Loc" true) (mem "Expr" true) (mem "Decl" true) (mem "orElseLoc" false) (mem "noBinderId" false) (mem "noDeclLoc" false) (mem "Ty" true) (mem "Pat" true) (mem "UseMember" true) (mem "Guard" true) (mem "Arm" true) (mem "patBoundNames" false) (mem "ImplMethod" true) (mem "DoStmt" true) (mem "Section" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "LetBind" true) (mem "FunClause" true) (mem "Ns" true) (mem "bareDecl" false) (mem "guardMissName" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "spellingNs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true) (mem "DeclPos" false) (mem "positionsDecls" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "splitOnChar" false) (mem "joinWith" false) (mem "startsWith" false) (mem "listLen" false) (mem "anyList" false) (mem "joinNl" false) (mem "dedupBy" false) (mem "insertNames" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "reverse" false) (mem "findMap" false) (mem "partition" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("string") ((mem "words" false) (mem "unwords" false) (mem "trim" false) (mem "trimLeft" false) (mem "lines" false))))
(DUse false (UseGroup ("support" "path") ((mem "stripMdk" false))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind") (mem "escape" false) (mem "isMatch" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentLine" false) (mem "commentText" false) (mem "commentCol" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "CommentBlock" true) (mem "Ctx" true) (mem "DirScope" true) (mem "Directive" true) (mem "FileFacts" true) (mem "ProseComments" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Memo" false) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "factLines" false) (mem "factScopes" false) (mem "fixLater" false) (mem "stdlibKnowsModule" false) (mem "stdlibSigIn" false))))
(DUse false (UseGroup ("tools" "lint_fix") ((mem "Binding" true) (mem "parenIfNeeded" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "BinderKind" true) (mem "Binder" true) (mem "binderOf" false) (mem "bindersNamed" false) (mem "wildImports" false))))
(DUse true (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false) (mem "mapChildExprs" false) (mem "stmtExprs" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "declBodies" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("ir" "sexp") ((mem "exprSexp" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false) (mem "oGetCtorSiblings" false))))
(DTypeSig true "ruleNameMatchParam" (TyCon "String"))
(DFunDef false "ruleNameMatchParam" () (ELit (LString "rule-match-on-param")))
(DTypeSig true "ruleNameDerivable" (TyCon "String"))
(DFunDef false "ruleNameDerivable" () (ELit (LString "rule-hand-rolled-derivable")))
(DTypeSig true "ruleNameStdlibReimpl" (TyCon "String"))
(DFunDef false "ruleNameStdlibReimpl" () (ELit (LString "rule-stdlib-reimpl")))
(DTypeSig true "ruleNameDuplicateBody" (TyCon "String"))
(DFunDef false "ruleNameDuplicateBody" () (ELit (LString "rule-duplicate-body")))
(DTypeSig true "ruleNameListRecursion" (TyCon "String"))
(DFunDef false "ruleNameListRecursion" () (ELit (LString "rule-list-recursion")))
(DTypeSig true "ruleNameTupleResult" (TyCon "String"))
(DFunDef false "ruleNameTupleResult" () (ELit (LString "rule-tuple-result")))
(DTypeSig true "ruleNameAdjacentBools" (TyCon "String"))
(DFunDef false "ruleNameAdjacentBools" () (ELit (LString "rule-adjacent-bools")))
(DTypeSig true "ruleNameBindThenDestructure" (TyCon "String"))
(DFunDef false "ruleNameBindThenDestructure" () (ELit (LString "rule-bind-then-destructure")))
(DTypeSig true "ruleNameLambdaSection" (TyCon "String"))
(DFunDef false "ruleNameLambdaSection" () (ELit (LString "rule-lambda-section")))
(DTypeSig true "ruleNameIfMaxMin" (TyCon "String"))
(DFunDef false "ruleNameIfMaxMin" () (ELit (LString "rule-if-max-min")))
(DTypeSig true "ruleNameAndThenPureMap" (TyCon "String"))
(DFunDef false "ruleNameAndThenPureMap" () (ELit (LString "rule-andthen-pure-map")))
(DTypeSig true "ruleNameDestructureInParam" (TyCon "String"))
(DFunDef false "ruleNameDestructureInParam" () (ELit (LString "rule-destructure-in-param")))
(DTypeSig true "ruleNameMissingSignature" (TyCon "String"))
(DFunDef false "ruleNameMissingSignature" () (ELit (LString "rule-missing-signature")))
(DTypeSig true "ruleNameNotEq" (TyCon "String"))
(DFunDef false "ruleNameNotEq" () (ELit (LString "rule-not-eq")))
(DTypeSig true "ruleNameBoolSimplify" (TyCon "String"))
(DFunDef false "ruleNameBoolSimplify" () (ELit (LString "rule-bool-simplify")))
(DTypeSig true "ruleNameRemParity" (TyCon "String"))
(DFunDef false "ruleNameRemParity" () (ELit (LString "rule-rem-parity")))
(DTypeSig true "ruleNameDoubleReverse" (TyCon "String"))
(DFunDef false "ruleNameDoubleReverse" () (ELit (LString "rule-double-reverse")))
(DTypeSig true "ruleNameFuseListPipeline" (TyCon "String"))
(DFunDef false "ruleNameFuseListPipeline" () (ELit (LString "rule-fuse-list-pipeline")))
(DTypeSig true "ruleNameWhenUnless" (TyCon "String"))
(DFunDef false "ruleNameWhenUnless" () (ELit (LString "rule-when-unless")))
(DTypeSig true "ruleNameComplementPredicate" (TyCon "String"))
(DFunDef false "ruleNameComplementPredicate" () (ELit (LString "rule-complement-predicate")))
(DTypeSig true "ruleNameMatchToMap" (TyCon "String"))
(DFunDef false "ruleNameMatchToMap" () (ELit (LString "rule-match-to-map")))
(DTypeSig true "ruleNameEagerDefault" (TyCon "String"))
(DFunDef false "ruleNameEagerDefault" () (ELit (LString "rule-eager-default")))
(DTypeSig true "ruleNameOptionEliminators" (TyCon "String"))
(DFunDef false "ruleNameOptionEliminators" () (ELit (LString "rule-option-eliminators")))
(DTypeSig true "ruleNameBindChainToDo" (TyCon "String"))
(DFunDef false "ruleNameBindChainToDo" () (ELit (LString "rule-bind-chain-to-do")))
(DTypeSig true "ruleNameDeadCode" (TyCon "String"))
(DFunDef false "ruleNameDeadCode" () (ELit (LString "rule-dead-code")))
(DTypeSig true "ruleNameConcatToInterp" (TyCon "String"))
(DFunDef false "ruleNameConcatToInterp" () (ELit (LString "rule-concat-to-interp")))
(DTypeSig true "ruleNameSelfShadowExtern" (TyCon "String"))
(DFunDef false "ruleNameSelfShadowExtern" () (ELit (LString "rule-self-shadow-extern")))
(DTypeSig true "ruleNameUnusedImport" (TyCon "String"))
(DFunDef false "ruleNameUnusedImport" () (ELit (LString "rule-unused-import")))
(DTypeSig true "ruleNameUnusedParam" (TyCon "String"))
(DFunDef false "ruleNameUnusedParam" () (ELit (LString "rule-unused-param")))
(DTypeSig true "ruleNameUnusedLocal" (TyCon "String"))
(DFunDef false "ruleNameUnusedLocal" () (ELit (LString "rule-unused-local")))
(DTypeSig true "ruleNameLetUnderscoreUnit" (TyCon "String"))
(DFunDef false "ruleNameLetUnderscoreUnit" () (ELit (LString "rule-let-underscore-unit")))
(DTypeSig true "ruleNameDiscardedResult" (TyCon "String"))
(DFunDef false "ruleNameDiscardedResult" () (ELit (LString "rule-discarded-result")))
(DTypeSig true "ruleNameFoldableOnResult" (TyCon "String"))
(DFunDef false "ruleNameFoldableOnResult" () (ELit (LString "rule-foldable-on-result")))
(DTypeSig true "ruleNameAccumulatorAppend" (TyCon "String"))
(DFunDef false "ruleNameAccumulatorAppend" () (ELit (LString "rule-accumulator-append")))
(DTypeSig true "ruleNamePreferAssignOp" (TyCon "String"))
(DFunDef false "ruleNamePreferAssignOp" () (ELit (LString "rule-prefer-assign-op")))
(DTypeSig true "ruleNamePromissoryReader" (TyCon "String"))
(DFunDef false "ruleNamePromissoryReader" () (ELit (LString "rule-promissory-reader")))
(DTypeSig true "ruleNameOrElseStaircase" (TyCon "String"))
(DFunDef false "ruleNameOrElseStaircase" () (ELit (LString "rule-orelse-staircase")))
(DTypeSig true "ruleNameCloneType" (TyCon "String"))
(DFunDef false "ruleNameCloneType" () (ELit (LString "rule-clone-type")))
(DTypeSig true "ruleNameParamClump" (TyCon "String"))
(DFunDef false "ruleNameParamClump" () (ELit (LString "rule-param-clump")))
(DTypeSig true "ruleNameClauseMap" (TyCon "String"))
(DFunDef false "ruleNameClauseMap" () (ELit (LString "rule-clause-map")))
(DTypeSig true "ruleNameDirectiveReason" (TyCon "String"))
(DFunDef false "ruleNameDirectiveReason" () (ELit (LString "rule-directive-reason")))
(DTypeSig true "ruleNameRegexLiteral" (TyCon "String"))
(DFunDef false "ruleNameRegexLiteral" () (ELit (LString "rule-regex-literal")))
(DTypeSig true "ruleNameTestBoolLiteralEqual" (TyCon "String"))
(DFunDef false "ruleNameTestBoolLiteralEqual" () (ELit (LString "rule-test-bool-literal-equal")))
(DTypeSig true "ruleNameTestEqualNone" (TyCon "String"))
(DFunDef false "ruleNameTestEqualNone" () (ELit (LString "rule-test-equal-none")))
(DTypeSig true "ruleNameEscapedProgram" (TyCon "String"))
(DFunDef false "ruleNameEscapedProgram" () (ELit (LString "rule-escaped-program")))
(DTypeSig true "ruleNameTestBoolHelper" (TyCon "String"))
(DFunDef false "ruleNameTestBoolHelper" () (ELit (LString "rule-test-bool-helper")))
(DTypeSig true "ruleNameTestEqualInTrue" (TyCon "String"))
(DFunDef false "ruleNameTestEqualInTrue" () (ELit (LString "rule-test-equal-in-true")))
(DTypeSig true "ruleNameShellInterpolation" (TyCon "String"))
(DFunDef false "ruleNameShellInterpolation" () (ELit (LString "rule-shell-interpolation")))
(DTypeSig true "ruleNameHashedRawBlock" (TyCon "String"))
(DFunDef false "ruleNameHashedRawBlock" () (ELit (LString "rule-hashed-raw-block")))
(DTypeSig true "ruleNamePreludeShadow" (TyCon "String"))
(DFunDef false "ruleNamePreludeShadow" () (ELit (LString "rule-prelude-shadow")))
(DTypeSig false "isStdlibPath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStdlibPath" ((PVar "path")) (EApp (EApp (EVar "contains") (ELit (LString "stdlib"))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "path"))))
(DTypeSig true "factFilePath" (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "factFilePath" ((PVar "facts") (PVar "path")) (EIf (EBinOp "==" (EFieldAccess (EVar "facts") "ffCanonPath") (ELit (LString ""))) (EVar "path") (EFieldAccess (EVar "facts") "ffCanonPath")))
(DTypeSig true "isStdlibFile" (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isStdlibFile" ((PVar "facts") (PVar "path")) (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "facts") "ffStdlibRel")) (EApp (EVar "isStdlibPath") (EVar "path"))))
(DTypeSig true "stdlibModuleOfFile" (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdlibModuleOfFile" ((PVar "facts") (PVar "path")) (EMatch (EFieldAccess (EVar "facts") "ffStdlibRel") (arm (PCon "Some" (PVar "rel")) () (EApp (EVar "stdlibModuleOf") (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib/")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EVar "stdlibModuleOf") (EVar "path")))))
(DTypeSig false "stdlibModuleOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "stdlibModuleOf" ((PVar "path")) (EApp (EApp (EVar "stdlibModuleGo") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EApp (EVar "stripMdk") (EVar "path")))) (EVar "None")))
(DTypeSig false "stdlibModuleGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdlibModuleGo" ((PList) (PVar "found")) (EVar "found"))
(DFunDef false "stdlibModuleGo" ((PCons (PVar "seg") (PVar "rest")) (PVar "found")) (EIf (EBinOp "==" (EVar "seg") (ELit (LString "stdlib"))) (EApp (EApp (EVar "stdlibModuleGo") (EVar "rest")) (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "rest")))) (EApp (EApp (EVar "stdlibModuleGo") (EVar "rest")) (EVar "found"))))
(DTypeSig true "collectDirectives" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Directive"))))
(DFunDef false "collectDirectives" ((PVar "cmts")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EVar "dirToList") (EApp (EVar "parseDirective") (EVar "c"))))) (EVar "cmts")))
(DTypeSig true "declPosSpan" (TyFun (TyCon "DeclPos") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "declPosSpan" ((PVar "p")) (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p"))))
(DTypeSig true "signatureHeads" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "signatureHeads" ((PVar "prog") (PVar "pos")) (EApp (EVar "headsOf") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (EVar "bareDecl")) (EVar "prog"))) (EApp (EVar "positionsDecls") (EVar "pos")))))
(DTypeSig false "headsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "headsOf" ((PCons (PTuple (PCon "DTypeSig" PWild (PVar "n") PWild PWild) (PVar "p")) (PAs "rest" (PCons (PTuple (PCon "DFunDef" PWild (PVar "m") PWild PWild (PCon "Loc" PWild (PVar "l") PWild PWild PWild) PWild) PWild) PWild)))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EBinOp "::" (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EVar "l")) (EApp (EVar "headsOf") (EVar "rest"))) (EApp (EVar "headsOf") (EVar "rest"))))
(DFunDef false "headsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "headsOf") (EVar "rest")))
(DFunDef false "headsOf" ((PList)) (EListLit))
(DTypeSig true "collectDirectivesIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Directive"))))))
(DFunDef false "collectDirectivesIn" ((PVar "spans") (PVar "heads") (PVar "cmts")) (EBlock (DoLet false false (PVar "ends") (EApp (EVar "M.fromList") (EVar "spans"))) (DoLet false false (PVar "headEnds") (EApp (EVar "M.fromList") (EVar "heads"))) (DoLet false false (PVar "extents") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (EVar "commentExtent")) (EVar "cmts")))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EVar "dirToList") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "widenDirective") (EVar "ends")) (EVar "headEnds")) (EVar "extents")) (EVar "c"))) (EApp (EVar "parseDirective") (EVar "c")))))) (EVar "cmts")))))
(DTypeSig false "commentExtent" (TyFun (TyCon "Comment") (TyTuple (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "commentExtent" ((PVar "c")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "commentText") (EVar "c"))) (DoExpr (ETuple (EApp (EVar "commentLine") (EVar "c")) (ETuple (EBinOp "-" (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "listLen") (EApp (EVar "lines") (EVar "text")))) (ELit (LInt 1))) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-- |"))) (EVar "text")) (EApp (EApp (EVar "startsWith") (ELit (LString "{- |"))) (EVar "text"))))))))
(DTypeSig false "anchorLine" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Bool"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "anchorLine" ((PVar "extents") (PVar "target")) (EMatch (EApp (EApp (EVar "M.get") (EVar "target")) (EVar "extents")) (arm (PCon "Some" (PTuple PWild (PCon "True"))) () (EBinOp "+" (EApp (EApp (EVar "afterComments") (EVar "extents")) (EVar "target")) (ELit (LInt 1)))) (arm PWild () (EVar "target"))))
(DTypeSig false "afterComments" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Bool"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "afterComments" ((PVar "extents") (PVar "t")) (EMatch (EApp (EApp (EVar "M.get") (EVar "t")) (EVar "extents")) (arm (PCon "Some" (PTuple (PVar "lastLine") PWild)) () (EMatch (EApp (EApp (EVar "M.get") (EBinOp "+" (EVar "lastLine") (ELit (LInt 1)))) (EVar "extents")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "afterComments") (EVar "extents")) (EBinOp "+" (EVar "lastLine") (ELit (LInt 1))))) (arm (PCon "None") () (EVar "lastLine")))) (arm (PCon "None") () (EBinOp "-" (EVar "t") (ELit (LInt 1))))))
(DTypeSig false "widenDirective" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Bool"))) (TyFun (TyCon "Comment") (TyFun (TyCon "Directive") (TyCon "Directive")))))))
(DFunDef false "widenDirective" ((PVar "ends") (PVar "headEnds") (PVar "extents") (PVar "c") (PCon "Directive" (PVar "own") (PCon "DScopeLine" (PVar "target")) (PVar "names"))) (EIf (EBinOp "==" (EVar "target") (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "anchor") (EApp (EApp (EVar "anchorLine") (EVar "extents")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "anchor")) (EVar "ends")) (arm (PCon "Some" (PVar "lastLine")) () (EBlock (DoLet false false (PVar "headLine") (EApp (EApp (EVar "optionOr") (EVar "anchor")) (EApp (EApp (EVar "M.get") (EVar "anchor")) (EVar "headEnds")))) (DoExpr (EApp (EApp (EApp (EVar "Directive") (EVar "own")) (EApp (EApp (EVar "DScopeSpan") (EVar "target")) (EApp (EApp (EVar "max") (EVar "headLine")) (EApp (EApp (EVar "max") (EVar "target")) (EVar "lastLine"))))) (EVar "names"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "Directive") (EVar "own")) (EApp (EVar "DScopeLine") (EVar "target"))) (EVar "names")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "widenDirective" (PWild PWild PWild PWild (PVar "d")) (EVar "d"))
(DTypeSig false "dirToList" (TyFun (TyApp (TyCon "Option") (TyCon "Directive")) (TyApp (TyCon "List") (TyCon "Directive"))))
(DFunDef false "dirToList" ((PCon "None")) (EListLit))
(DFunDef false "dirToList" ((PCon "Some" (PVar "d"))) (EListLit (EVar "d")))
(DTypeSig true "parseDirective" (TyFun (TyCon "Comment") (TyApp (TyCon "Option") (TyCon "Directive"))))
(DFunDef false "parseDirective" ((PVar "c")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "trimWs") (EApp (EVar "commentText") (EVar "c")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "body")) (EApp (EApp (EVar "parseDirectiveBody") (EApp (EVar "commentLine") (EVar "c"))) (EApp (EVar "trimWs") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "body"))) (EVar "body")))) (EVar "None")))))
(DTypeSig false "lintDisableNextLineRe" (TyCon "Regex"))
(DFunDef false "lintDisableNextLineRe" () (EApp (EVar "keywordRe") (ELit (LString "lint-disable-next-line"))))
(DTypeSig false "lintDisableLineRe" (TyCon "Regex"))
(DFunDef false "lintDisableLineRe" () (EApp (EVar "keywordRe") (ELit (LString "lint-disable-line"))))
(DTypeSig false "lintDisableFileRe" (TyCon "Regex"))
(DFunDef false "lintDisableFileRe" () (EApp (EVar "keywordRe") (ELit (LString "lint-disable-file"))))
(DTypeSig false "keywordRe" (TyFun (TyCon "String") (TyCon "Regex")))
(DFunDef false "keywordRe" ((PVar "kw")) (EApp (EVar "compileOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "^")) (EApp (EVar "escape") (EVar "kw"))) (ELit (LString "($|[ \\t].*)$")))))
(DTypeSig false "parseDirectiveBody" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Directive")))))
(DFunDef false "parseDirectiveBody" ((PVar "line") (PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "lint-"))) (EVar "s")) (EApp (EApp (EVar "parseDirectiveKeyword") (EVar "line")) (EVar "s")) (EVar "None")))
(DTypeSig false "parseDirectiveKeyword" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Directive")))))
(DFunDef false "parseDirectiveKeyword" ((PVar "line") (PVar "s")) (EMatch (EApp (EApp (EVar "matchKeyword") (EVar "lintDisableNextLineRe")) (EVar "s")) (arm (PCon "Some" (PVar "names")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Directive") (EVar "line")) (EApp (EVar "DScopeLine") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (EApp (EVar "parseRuleNames") (EVar "names"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "matchKeyword") (EVar "lintDisableLineRe")) (EVar "s")) (arm (PCon "Some" (PVar "names")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Directive") (EVar "line")) (EApp (EVar "DScopeLine") (EVar "line"))) (EApp (EVar "parseRuleNames") (EVar "names"))))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "names")) (EApp (EApp (EApp (EVar "Directive") (EVar "line")) (EVar "DScopeFile")) (EApp (EVar "parseRuleNames") (EVar "names"))))) (EApp (EApp (EVar "matchKeyword") (EVar "lintDisableFileRe")) (EVar "s"))))))))
(DTypeSig false "matchKeyword" (TyFun (TyCon "Regex") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "matchKeyword" ((PVar "re") (PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "re")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "g")) PWild) () (EApp (EVar "Some") (EApp (EVar "trimWs") (EFieldAccess (EVar "g") "text")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "parseRuleNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "parseRuleNames" ((PVar "s")) (EApp (EApp (EVar "filterList") (EVar "nonEmptyStr")) (EApp (EApp (EVar "flatMap") (EApp (EVar "splitOnChar") (ELit (LChar " ")))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar ","))) (EVar "s")))))
(DTypeSig false "nonEmptyStr" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nonEmptyStr" ((PVar "n")) (EBinOp "/=" (EVar "n") (ELit (LString ""))))
(DTypeSig true "trimWs" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trimWs" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "trimWsStart") (EVar "cs")) (EVar "n")) (ELit (LInt 0)))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "trimWsEnd") (EVar "cs")) (EVar "a")) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EVar "a")) (EVar "b")) (EVar "s")))))
(DTypeSig false "trimWsStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trimWsStart" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "i") (EIf (EApp (EVar "isWsChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "trimWsEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trimWsEnd" ((PVar "cs") (PVar "a") (PVar "n0")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (EVar "a")) (EVar "a") (EIf (EApp (EVar "isWsChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "cs"))) (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "n") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "n0"))))
(DTypeSig false "isWsChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWsChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))) (EBinOp "==" (EVar "c") (ELit (LChar "\r")))) (EBinOp "==" (EVar "c") (ELit (LChar "\n")))))
(DTypeSig true "unwrapLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "unwrapLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "unwrapLoc") (EVar "e")))
(DFunDef false "unwrapLoc" ((PVar "e")) (EVar "e"))
(DTypeSig true "firstLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "firstLoc" ((PVar "e")) (EApp (EApp (EVar "findMap") (EVar "firstLoc")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig true "declLocList" (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "declLocList" ((PVar "pos") (PVar "prog")) (EApp (EApp (EVar "zipDeclLoc") (EVar "prog")) (EApp (EVar "positionsDecls") (EVar "pos"))))
(DTypeSig false "zipDeclLoc" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "zipDeclLoc" ((PList) PWild) (EListLit))
(DFunDef false "zipDeclLoc" ((PCons (PVar "d") (PVar "ds")) (PList)) (EBinOp "::" (ETuple (EVar "d") (EVar "None")) (EApp (EApp (EVar "zipDeclLoc") (EVar "ds")) (EListLit))))
(DFunDef false "zipDeclLoc" ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EBinOp "::" (ETuple (EVar "d") (EApp (EVar "Some") (EApp (EVar "declPosToLoc") (EVar "p")))) (EApp (EApp (EVar "zipDeclLoc") (EVar "ds")) (EVar "ps"))))
(DTypeSig false "declPosToLoc" (TyFun (TyCon "DeclPos") (TyCon "Loc")))
(DFunDef false "declPosToLoc" ((PVar "p")) (EApp (EApp (EVar "lineLoc") (ELit (LString ""))) (EApp (EVar "declPosLine") (EVar "p"))))
(DTypeSig true "lineLoc" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Loc"))))
(DFunDef false "lineLoc" ((PVar "file") (PVar "line")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0))))
(DTypeSig true "isBareParam" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isBareParam" ((PVar "p") (PCon "PVar" (PVar "q") PWild PWild)) (EBinOp "==" (EVar "p") (EVar "q")))
(DFunDef false "isBareParam" (PWild PWild) (EVar "False"))
(DTypeSig true "matchBodyOnBareParam" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Arm")))))))
(DFunDef false "matchBodyOnBareParam" ((PVar "pats") (PVar "body")) (EMatch (EApp (EVar "unwrapLoc") (EVar "body")) (arm (PCon "EMatch" (PVar "scrut") (PVar "arms")) () (EMatch (EApp (EVar "unwrapLoc") (EVar "scrut")) (arm (PCon "EVar" (PVar "p")) () (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "p") (EVar "k") (EVar "arms")))) (EApp (EApp (EVar "paramIndex") (EVar "p")) (EVar "pats")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig true "patIsWild" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patIsWild" ((PCon "PWild")) (EVar "True"))
(DFunDef false "patIsWild" ((PCon "PVar" (PVar "n") PWild PWild)) (EBinOp "==" (EVar "n") (EVar "guardMissName")))
(DFunDef false "patIsWild" (PWild) (EVar "False"))
(DTypeSig true "armRebindsParam" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyFun (TyCon "Arm") (TyCon "Bool")))))
(DFunDef false "armRebindsParam" ((PVar "pats") (PVar "k") (PCon "Arm" (PVar "pat") PWild PWild)) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "flatMap") (EVar "patBoundNames")) (EBinOp "++" (EApp (EApp (EVar "take") (EVar "k")) (EVar "pats")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "pats"))))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "elem") (EVar "n")) (EVar "others")))) (EApp (EVar "patBoundNames") (EVar "pat"))))))
(DTypeSig false "paramIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "paramIndex" ((PVar "p") (PVar "pats")) (EApp (EApp (EApp (EVar "paramIndexGo") (EVar "p")) (EVar "pats")) (ELit (LInt 0))))
(DTypeSig false "paramIndexGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "paramIndexGo" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "paramIndexGo" ((PVar "p") (PCons (PVar "pat") (PVar "rest")) (PVar "i")) (EIf (EApp (EApp (EVar "isBareParam") (EVar "p")) (EVar "pat")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "paramIndexGo") (EVar "p")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "armToClause" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyFun (TyCon "Arm") (TyCon "Decl"))))))))
(DFunDef false "armToClause" ((PVar "vis") (PVar "name") (PVar "p") (PVar "pats") (PVar "k") (PCon "Arm" (PVar "pat") PWild (PVar "body"))) (EBlock (DoLet false false (PVar "cpat") (EIf (EBinOp "&&" (EApp (EVar "patIsWild") (EVar "pat")) (EApp (EApp (EVar "wholeWordIn") (EVar "p")) (EApp (EVar "exprToString") (EVar "body")))) (EApp (EApp (EApp (EVar "PVar") (EVar "p")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "vis")) (EVar "name")) (EApp (EApp (EApp (EVar "replaceAt") (EVar "k")) (EVar "cpat")) (EVar "pats"))) (EVar "body")) (EVar "noDeclLoc")) (EVar "noBinderId")))))
(DTypeSig false "replaceAt" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "replaceAt" (PWild PWild (PList)) (EListLit))
(DFunDef false "replaceAt" ((PLit (LInt 0)) (PVar "x") (PCons PWild (PVar "rest"))) (EBinOp "::" (EVar "x") (EVar "rest")))
(DFunDef false "replaceAt" ((PVar "n") (PVar "x") (PCons (PVar "y") (PVar "rest"))) (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "replaceAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "x")) (EVar "rest"))))
(DTypeSig true "wholeWordIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "wholeWordIn" ((PVar "name") (PVar "s")) (EApp (EApp (EVar "isMatch") (EApp (EVar "compileOrPanic") (EApp (EVar "wholeWordPattern") (EVar "name")))) (EVar "s")))
(DTypeSig false "wholeWordPattern" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wholeWordPattern" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "(?:^|[^A-Za-z0-9_'])")) (EApp (EVar "escape") (EVar "name"))) (ELit (LString "(?:$|[^A-Za-z0-9_'])"))))
(DTypeSig true "ctorIsSingle" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorIsSingle" ((PVar "orc") (PVar "c")) (EMatch (EApp (EApp (EVar "oGetCtorSiblings") (EVar "orc")) (EVar "c")) (arm (PCon "Some" (PVar "ctors")) () (EBinOp "==" (EApp (EVar "listLen") (EVar "ctors")) (ELit (LInt 1)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "tyHeadName" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "tyHeadName" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "tyHeadName" ((PCon "TyApp" (PVar "f") PWild)) (EApp (EVar "tyHeadName") (EVar "f")))
(DFunDef false "tyHeadName" (PWild) (EVar "None"))
(DTypeSig true "tyVarsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyVarsOf" ((PCon "TyVar" (PVar "v"))) (EListLit (EVar "v")))
(DFunDef false "tyVarsOf" ((POr (PRec "TyCon" () false) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DFunDef false "tyVarsOf" ((POr (PCon "TyApp" (PVar "a") (PVar "b")) (PCon "TyFun" (PVar "a") (PVar "b")))) (EBinOp "++" (EApp (EVar "tyVarsOf") (EVar "a")) (EApp (EVar "tyVarsOf") (EVar "b"))))
(DFunDef false "tyVarsOf" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "tyVarsOf")) (EVar "ts")))
(DFunDef false "tyVarsOf" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "constrTyVars")) (EVar "cs")) (EApp (EVar "tyVarsOf") (EVar "t"))))
(DFunDef false "tyVarsOf" ((POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) (EApp (EVar "tyVarsOf") (EVar "t")))
(DTypeSig true "tyMentionsCon" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "tyMentionsCon" ((PVar "n") (PRec "TyCon" ((rf "tyConName" None)) true)) (EBinOp "==" (EVar "tyConName") (EVar "n")))
(DFunDef false "tyMentionsCon" (PWild (POr (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EVar "False"))
(DFunDef false "tyMentionsCon" ((PVar "n") (POr (PCon "TyApp" (PVar "a") (PVar "b")) (PCon "TyFun" (PVar "a") (PVar "b")))) (EBinOp "||" (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "a")) (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "b"))))
(DFunDef false "tyMentionsCon" ((PVar "n") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "any") (EApp (EVar "tyMentionsCon") (EVar "n"))) (EVar "ts")))
(DFunDef false "tyMentionsCon" ((PVar "n") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "t")))
(DFunDef false "tyMentionsCon" ((PVar "n") (POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "t")))
(DTypeSig false "constrTyVars" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrTyVars" ((PVar "c")) (EApp (EApp (EVar "flatMap") (EVar "tyVarsOf")) (EFieldAccess (EVar "c") "constraintArgs")))
(DTypeSig true "topDefNameL" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "topDefNameL" ((PTuple (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) (PVar "loc"))) (EListLit (ETuple (EVar "name") (EVar "loc"))))
(DFunDef false "topDefNameL" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "topDefNameL") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "topDefNameL" (PWild) (EListLit))
(DTypeSig true "dedupeNamesLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "dedupeNamesLoc" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EVar "xs")))
(DTypeSig true "clauseTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clauseTable" ((PVar "prog")) (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "cs")) (EApp (EVar "reverse") (EVar "cs")))) (EApp (EApp (EApp (EVar "fold") (EVar "clauseTableAdd")) (EApp (EVar "M.fromList") (EListLit))) (EVar "prog"))))
(DTypeSig false "clauseTableAdd" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "Decl") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "clauseTableAdd" ((PVar "m") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "clauseTableAdd") (EVar "m")) (EVar "d")))
(DFunDef false "clauseTableAdd" ((PVar "m") (PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "n")) (EListLit (ETuple (EVar "ps") (EVar "body")))) (EVar "m")))
(DFunDef false "clauseTableAdd" ((PVar "m") PWild) (EVar "m"))
(DTypeSig true "stripELoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripELoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "stripELoc") (EVar "e")))
(DFunDef false "stripELoc" ((PVar "e")) (EVar "e"))
(DTypeSig true "appSpineOf" (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "appSpineOf" ((PVar "e")) (EApp (EApp (EVar "appSpineGo") (EVar "e")) (EListLit)))
(DTypeSig true "appArgsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "appArgsOf" ((PVar "e")) (EMatch (EApp (EVar "appSpineOf") (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EVar "args"))))
(DTypeSig false "appSpineGo" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpineGo" ((PVar "e") (PVar "acc")) (EMatch (EApp (EVar "stripELoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "a")) () (EApp (EApp (EVar "appSpineGo") (EVar "f")) (EBinOp "::" (EVar "a") (EVar "acc")))) (arm (PVar "other") () (ETuple (EVar "other") (EVar "acc")))))
(DTypeSig true "paramNameOf" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "paramNameOf" ((PCon "PVar" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "paramNameOf" (PWild) (EVar "None"))
(DTypeSig true "memberLocalIfOrigin" (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "memberLocalIfOrigin" ((PVar "stdName") (PCon "UseMember" (PVar "origin") PWild PWild (PVar "alias"))) (EIf (EBinOp "==" (EVar "origin") (EVar "stdName")) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EVar "origin")) (EVar "alias"))) (EVar "None")))
(DTypeSig true "lastSegOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lastSegOf" ((PVar "segments")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "segments"))))
(DTypeSig true "isEVarNamed" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isEVarNamed" ((PVar "x") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "w")) () (EBinOp "==" (EVar "w") (EVar "x"))) (arm PWild () (EVar "False"))))
(DTypeSig true "mentionsVar" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "mentionsVar" ((PVar "x") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "w")) () (EBinOp "==" (EVar "w") (EVar "x"))) (arm (PVar "e2") () (EApp (EApp (EVar "anyList") (EApp (EVar "mentionsVar") (EVar "x"))) (EApp (EVar "childExprs") (EVar "e2"))))))
(DTypeSig true "countVar" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Int"))))
(DFunDef false "countVar" ((PVar "x") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "w")) () (EIf (EBinOp "==" (EVar "w") (EVar "x")) (ELit (LInt 1)) (ELit (LInt 0)))) (arm (PVar "e2") () (EApp (EVar "sum") (EApp (EApp (EVar "map") (EApp (EVar "countVar") (EVar "x"))) (EApp (EVar "childExprs") (EVar "e2")))))))
(DTypeSig false "implMethodsBodyKey" (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "String")))
(DFunDef false "implMethodsBodyKey" ((PVar "ms")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "implMethodBodySexp")) (EVar "ms"))))
(DTypeSig false "implMethodBodySexp" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodBodySexp" ((PCon "ImplMethod" PWild PWild (PVar "body"))) (EApp (EVar "exprSexp") (EVar "body")))
(DTypeSig true "andThenEtaFn" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "andThenEtaFn" ((PVar "x") (PVar "arg")) (EMatch (EApp (EVar "unwrapLoc") (EVar "arg")) (arm (PCon "EApp" (PVar "f") (PVar "lastArg")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EVar "x")) (EVar "lastArg")) (EApp (EVar "not") (EApp (EApp (EVar "mentionsVar") (EVar "x")) (EVar "f")))))) (EApp (EVar "Some") (EVar "f"))) (arm PWild () (EVar "None"))))
(DTypeSig true "etaNameFn" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "etaNameFn" ((PVar "x") (PVar "arg")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThenEtaFn") (EVar "x")) (EVar "arg"))) (ELam ((PVar "f")) (EIf (EApp (EVar "isName") (EVar "f")) (EApp (EVar "Some") (EVar "f")) (EVar "None")))))
(DTypeSig true "isName" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "rewriteExprBU" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "rewriteExprBU" ((PVar "f") (PVar "e")) (EApp (EVar "f") (EApp (EApp (EVar "mapChildExprs") (EApp (EVar "rewriteExprBU") (EVar "f"))) (EVar "e"))))
(DTypeSig true "detApply" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "detApply" ((PVar "det") (PVar "e")) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EVar "det") (EVar "e"))))
(DTypeSig true "exprRuleVisitors" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Finding"))) (TyApp (TyCon "List") (TyCon "Visitor"))))))
(DFunDef false "exprRuleVisitors" ((PVar "excl") (PVar "det") (PVar "mkFinding")) (EApp (EApp (EApp (EApp (EVar "exprRuleEditVisitors") (EVar "excl")) (EVar "det")) (ELam (PWild PWild PWild) (EVar "None"))) (ELam ((PVar "loc") (PVar "hit") PWild) (EApp (EApp (EVar "mkFinding") (EVar "loc")) (EVar "hit")))))
(DTypeSig true "exprRuleEditVisitors" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))) (TyFun (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))) (TyApp (TyCon "List") (TyCon "Visitor")))))))
(DFunDef false "exprRuleEditVisitors" ((PVar "excl") (PVar "det") (PVar "fixOf") (PVar "mkFinding")) (EListLit (EApp (EVar "OnAnyExpr") (EApp (EApp (EApp (EApp (EVar "exprRuleEditHit") (EVar "excl")) (EVar "det")) (EVar "fixOf")) (EVar "mkFinding")))))
(DTypeSig false "exprRuleEditHit" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))) (TyFun (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))) (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "exprRuleEditHit" ((PVar "excl") (PVar "det") (PVar "fixOf") (PVar "mkFinding") (PVar "ctx") (PVar "e")) (EIf (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "ctx") "ctxInTest")) (EApp (EVar "excl") (EFieldAccess (EVar "ctx") "ctxDeclName"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "det") (EVar "e")) (arm (PCon "Some" (PVar "hit")) () (EListLit (EApp (EApp (EApp (EVar "mkFinding") (EApp (EApp (EVar "nodeLoc") (EVar "ctx")) (EVar "e"))) (EVar "hit")) (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EVar "fixOf") (EVar "ctx")) (EVar "e")) (EVar "hit"))))))) (arm (PCon "None") () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "underAttributes" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "underAttributes" ((PVar "fix") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EMatch (EApp (EApp (EVar "underAttributes") (EVar "fix")) (EVar "d")) (arm (PCon "Some" (PList (PVar "d2"))) () (EApp (EVar "Some") (EListLit (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EVar "d2"))))) (arm PWild () (EVar "None"))))
(DFunDef false "underAttributes" ((PVar "fix") (PVar "d")) (EApp (EVar "fix") (EVar "d")))
(DTypeSig false "declBodyFix" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "declBodyFix" ((PVar "tests") (PVar "excl") (PVar "rw") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "vis") (PVar "name") (PVar "pats") (PVar "body") (PVar "site") (PVar "bid"))) (EIf (EApp (EVar "excl") (EVar "name")) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bodyFix") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "vis")) (EVar "name")) (EVar "pats")) (EVar "b")) (EVar "site")) (EVar "bid")))) (EVar "rw")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PAs "d" (PCon "DAttrib" PWild PWild))) (EApp (EApp (EVar "underAttributes") (EVar "go")) (EVar "d"))) (clause ((PAs "d" (PRec "DImpl" ((rf "implOrigin" PWild) (rf "methods" None)) false))) (EBlock (DoLet false false (PVar "methods2") (EApp (EApp (EVar "map") (EApp (EApp (EVar "fixImplMethodWith") (EVar "excl")) (EVar "rw"))) (EVar "methods"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "implMethodsBodyKey") (EVar "methods2")) (EApp (EVar "implMethodsBodyKey") (EVar "methods"))) (EVar "None") (EApp (EVar "Some") (EListLit (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EVar "methods2")))))))))) (clause ((PCon "DTest" (PVar "pub") (PVar "name") (PVar "loc") (PVar "body"))) (EIf (EVar "tests") (EApp (EApp (EApp (EVar "bodyFix") (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EVar "loc"))) (EVar "rw")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "ps") (PVar "loc") (PVar "body"))) (EIf (EVar "tests") (EApp (EApp (EApp (EVar "bodyFix") (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "ps")) (EVar "loc"))) (EVar "rw")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "fixImplMethodWith" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod")))))
(DFunDef false "fixImplMethodWith" ((PVar "excl") (PVar "rw") (PCon "ImplMethod" (PVar "nm") (PVar "ps") (PVar "body"))) (EIf (EApp (EVar "excl") (EVar "nm")) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "nm")) (EVar "ps")) (EVar "body")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "nm")) (EVar "ps")) (EApp (EVar "rw") (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bodyFix" (TyFun (TyFun (TyCon "Expr") (TyCon "Decl")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "bodyFix" ((PVar "rebuild") (PVar "rw") (PVar "body")) (EBlock (DoLet false false (PVar "body2") (EApp (EVar "rw") (EVar "body"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "exprSexp") (EVar "body2")) (EApp (EVar "exprSexp") (EVar "body"))) (EVar "None") (EApp (EVar "Some") (EListLit (EApp (EVar "rebuild") (EVar "body2"))))))))
(DTypeSig true "exprRuleFix" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "exprRuleFix" ((PVar "excl") (PVar "f") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "declBodyFix") (EVar "False")) (EVar "excl")) (EApp (EVar "rewriteExprBU") (EVar "f"))) (EVar "d")))
(DTypeSig true "noExcl" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "noExcl" (PWild) (EVar "False"))
(DTypeSig true "exprRuleFixTestDecls" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "exprRuleFixTestDecls" ((PVar "excl") (PVar "f") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "declBodyFix") (EVar "True")) (EVar "excl")) (EApp (EVar "rewriteExprBU") (EVar "f"))) (EVar "d")))
(DTypeSig false "collectHeads" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Expr"))))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "collectHeads" ((PVar "pick") (PVar "e")) (EMatch (EApp (EVar "pick") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "hit") (PVar "rest"))) () (EBinOp "::" (EVar "hit") (EApp (EApp (EVar "flatMap") (EApp (EVar "collectHeads") (EVar "pick"))) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "flatMap") (EApp (EVar "collectHeads") (EVar "pick"))) (EApp (EVar "childExprs") (EVar "e"))))))
(DTypeSig true "declHeadHits" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Expr"))))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "declHeadHits" ((PVar "pick") (PVar "d")) (EApp (EApp (EVar "flatMap") (EApp (EVar "declBodyHeads") (EVar "pick"))) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "declBodyHeads" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Expr"))))) (TyFun (TyCon "DeclBody") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "declBodyHeads" ((PVar "pick") (PCon "DeclBody" PWild (PVar "body"))) (EApp (EApp (EVar "collectHeads") (EVar "pick")) (EVar "body")))
(DTypeSig true "notArgOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "notArgOf" ((PCon "EApp" (PVar "hd") (PVar "x"))) (EIf (EApp (EApp (EVar "isEVarNamed") (ELit (LString "not"))) (EVar "hd")) (EApp (EVar "Some") (EVar "x")) (EVar "None")))
(DFunDef false "notArgOf" (PWild) (EVar "None"))
(DTypeSig true "isTrueLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTrueLit" ((PVar "e")) (EApp (EApp (EVar "isEVarNamed") (ELit (LString "True"))) (EVar "e")))
(DTypeSig true "isFalseLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isFalseLit" ((PVar "e")) (EApp (EApp (EVar "isEVarNamed") (ELit (LString "False"))) (EVar "e")))
(DTypeSig true "isBoolLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBoolLit" ((PVar "e")) (EBinOp "||" (EApp (EVar "isTrueLit") (EVar "e")) (EApp (EVar "isFalseLit") (EVar "e"))))
(DTypeSig false "joinLocs" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "joinLocs" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))
(DFunDef false "joinLocs" (PWild PWild) (EVar "None"))
(DTypeSig true "tightSpan" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "tightSpan" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "tightSpan" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "joinLocs") (EApp (EVar "tightSpan") (EVar "f"))) (EApp (EVar "tightSpan") (EVar "x"))))
(DFunDef false "tightSpan" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "joinLocs") (EApp (EVar "tightSpan") (EVar "a"))) (EApp (EVar "tightSpan") (EVar "b"))))
(DFunDef false "tightSpan" ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig true "exprLoc" (TyFun (TyCon "Ctx") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "exprLoc" ((PVar "ctx")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "ctx") "ctxOwn")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "ctx") "ctxSpan")) (EFieldAccess (EVar "ctx") "ctxDeclLoc"))))
(DTypeSig false "nodeSpan" (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "nodeSpan" ((PVar "ctx") (PVar "e")) (EMatch (EFieldAccess (EVar "ctx") "ctxOwn") (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "tightSpan") (EVar "e")))))
(DTypeSig true "nodeLoc" (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "nodeLoc" ((PVar "ctx") (PVar "e")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "nodeSpan") (EVar "ctx")) (EVar "e"))) (EFieldAccess (EVar "ctx") "ctxSpan")))
(DTypeSig true "subNodeLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "subNodeLoc" ((PVar "fallback") (PVar "e")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "tightSpan") (EVar "e"))) (EVar "fallback")))
(DTypeSig true "bindingOf" (TyFun (TyCon "Expr") (TyCon "Binding")))
(DFunDef false "bindingOf" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" PWild) () (EVar "Closed")) (arm (PCon "ELit" PWild) () (EVar "Closed")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "Closed")) (arm (PCon "EApp" PWild PWild) () (EVar "Applied")) (arm (PCon "ETuple" PWild) () (EVar "Closed")) (arm (PCon "EListLit" PWild) () (EVar "Closed")) (arm (PCon "EArrayLit" PWild) () (EVar "Closed")) (arm (PCon "EStringInterp" PWild) () (EVar "Closed")) (arm (PCon "ESection" PWild) () (EVar "Closed")) (arm (PCon "EFieldAccess" PWild PWild PWild) () (EVar "Closed")) (arm PWild () (EVar "Open"))))
(DTypeSig true "replaceFix" (TyFun (TyCon "Applicability") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Binding") (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Fix")))))))))
(DFunDef false "replaceFix" ((PVar "applicability") (PVar "message") (PVar "span") (PVar "binding") (PVar "ctx") (PVar "text")) (EIf (EApp (EApp (EVar "elem") (ELit (LChar "\n"))) (EApp (EVar "stringToChars") (EVar "text"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (ELam ((PVar "loc")) (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "applicability")) (fa "fixEdits" (EListLit (EApp (EApp (EVar "FixEdit") (EVar "loc")) (EApp (EApp (EApp (EVar "parenIfNeeded") (EVar "binding")) (EFieldAccess (EVar "ctx") "ctxParent")) (EVar "text"))))) (fa "fixMessage" (EVar "message")))))) (EVar "span")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "replaceNodeFix" (TyFun (TyCon "Applicability") (TyFun (TyCon "String") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))))))
(DFunDef false "replaceNodeFix" ((PVar "applicability") (PVar "message") (PVar "ctx") (PVar "e") (PVar "rewritten")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceFix") (EVar "applicability")) (EVar "message")) (EApp (EApp (EVar "nodeSpan") (EVar "ctx")) (EVar "e"))) (EApp (EVar "bindingOf") (EVar "rewritten"))) (EVar "ctx")) (EApp (EVar "exprToString") (EVar "rewritten"))))
(DTypeSig true "isCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorName" ((PVar "n")) (EBinOp "==" (EApp (EVar "spellingNs") (EVar "n")) (EVar "NsCtor")))
(DTypeSig true "isCtorRef" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isCtorRef" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EApp (EVar "isCtorName") (EVar "n"))) (arm PWild () (EVar "False"))))
(DTypeSig true "isIdentityArm" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "isIdentityArm" ((PVar "ctor") (PCon "PCon" (PVar "c") PWild (PList (PCon "PVar" (PVar "x") PWild PWild))) (PVar "body")) (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "ctor")) (EApp (EApp (EVar "isEVarNamed") (EVar "x")) (EVar "body"))))
(DFunDef false "isIdentityArm" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "movableDefault" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "movableDefault" ((PVar "facts") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ELit" PWild) () (EVar "True")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "||" (EApp (EVar "isCtorName") (EVar "n")) (EApp (EApp (EVar "strictLocal") (EVar "facts")) (EVar "e")))) (arm PWild () (EVar "False"))))
(DTypeSig false "strictLocal" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "strictLocal" ((PVar "facts") (PVar "e")) (EMatch (EApp (EVar "varSite") (EVar "e")) (arm (PCon "Some" (PVar "l")) () (EMatch (EApp (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "l")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "strictKind") (EFieldAccess (EVar "b") "binderKind"))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "strictKind" (TyFun (TyCon "BinderKind") (TyCon "Bool")))
(DFunDef false "strictKind" ((PCon "BParam")) (EVar "True"))
(DFunDef false "strictKind" ((PCon "BLet")) (EVar "True"))
(DFunDef false "strictKind" ((PCon "BLambda")) (EVar "True"))
(DFunDef false "strictKind" ((PCon "BMatchArm")) (EVar "True"))
(DFunDef false "strictKind" ((PCon "BDoBind")) (EVar "True"))
(DFunDef false "strictKind" (PWild) (EVar "False"))
(DTypeSig true "outerStart" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "outerStart" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "outerStart" (PWild) (EVar "None"))
(DTypeSig true "earlier" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "earlier" ((PVar "a") (PVar "b")) (EMatch (ETuple (EVar "a") (EVar "b")) (arm (PTuple (PCon "Loc" PWild (PVar "al") (PVar "ac") PWild PWild) (PCon "Loc" PWild (PVar "bl") (PVar "bc") PWild PWild)) () (EIf (EBinOp "||" (EBinOp "<" (EVar "al") (EVar "bl")) (EBinOp "&&" (EBinOp "==" (EVar "al") (EVar "bl")) (EBinOp "<=" (EVar "ac") (EVar "bc")))) (EVar "a") (EVar "b")))))
(DTypeSig true "oneLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneLine" ((PVar "t")) (EApp (EVar "unwords") (EApp (EVar "words") (EVar "t"))))
(DTypeSig true "calledName" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "calledName" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EVar "calledName") (EVar "f"))) (arm (PCon "EVar" (PVar "n")) () (EVar "n")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "varSite" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "varSite" ((PCon "ELoc" (PVar "l") (PVar "inner"))) (EMatch (EApp (EVar "varSite") (EVar "inner")) (arm (PCon "Some" (PVar "inner2")) () (EApp (EVar "Some") (EVar "inner2"))) (arm (PCon "None") () (EMatch (EVar "inner") (arm (PCon "EVar" PWild) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None"))))))
(DFunDef false "varSite" (PWild) (EVar "None"))
(DTypeSig false "wildBinds" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "wildBinds" ((PVar "idx") (PVar "facts") (PVar "name")) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "wildMayBind") (EVar "idx")) (EFieldAccess (EVar "facts") "ffLocalMods")) (EVar "name"))) (EApp (EVar "wildImports") (EApp (EVar "factScopes") (EVar "facts")))))
(DTypeSig false "wildMayBind" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "wildMayBind" ((PVar "idx") (PVar "localMods") (PVar "name") (PVar "path")) (EBlock (DoLet false false (PVar "modName") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "path"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "elem") (EVar "modName")) (EVar "localMods")) (EApp (EVar "not") (EApp (EApp (EVar "stdlibKnowsModule") (EVar "idx")) (EVar "modName")))) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "stdlibSigIn") (EVar "idx")) (EVar "modName")) (EVar "name")))))))
(DTypeSig false "varName" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "varName" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EVar "n")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "usesPreludeName" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "usesPreludeName" ((PVar "idx") (PVar "facts") (PVar "hd")) (EMatch (EApp (EVar "varSite") (EVar "hd")) (arm (PCon "Some" (PVar "l")) () (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "l"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "wildBinds") (EVar "idx")) (EVar "facts")) (EApp (EVar "varName") (EVar "hd")))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "usesModuleName" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))))
(DFunDef false "usesModuleName" ((PVar "idx") (PVar "facts") (PVar "home") (PVar "hd")) (EMatch (EApp (EVar "varSite") (EVar "hd")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "l")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "home")) (EFieldAccess (EVar "facts") "ffLocalMods"))) (EMatch (EApp (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "l")) (arm (PCon "Some" (PVar "b")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BImport")) (EBinOp "==" (EFieldAccess (EVar "b") "binderFrom") (EListLit (EVar "home")))) (EBinOp "==" (EFieldAccess (EVar "b") "binderOrigin") (EApp (EVar "varName") (EVar "hd"))))) (arm (PCon "None") () (EBinOp "==" (EApp (EApp (EVar "filter") (EApp (EApp (EApp (EVar "wildMayBind") (EVar "idx")) (EFieldAccess (EVar "facts") "ffLocalMods")) (EApp (EVar "varName") (EVar "hd")))) (EApp (EVar "wildImports") (EApp (EVar "factScopes") (EVar "facts")))) (EListLit (EListLit (EVar "home"))))))))))
(DTypeSig false "bindsName" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "bindsName" ((PVar "idx") (PVar "facts") (PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "bindersNamed") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "name")))) (EApp (EApp (EApp (EVar "wildBinds") (EVar "idx")) (EVar "facts")) (EVar "name"))))
(DTypeSig true "rebinds" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "rebinds" ((PVar "idx") (PVar "facts") (PVar "ctx") (PVar "name")) (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "ctx") "ctxInTest")) (EBinOp "==" (EFieldAccess (EVar "ctx") "ctxDeclName") (EVar "name"))) (EApp (EApp (EApp (EVar "bindsName") (EVar "idx")) (EVar "facts")) (EVar "name"))))
(DTypeSig true "sourceLine" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceLine" ((PVar "facts") (PVar "n")) (EApp (EApp (EVar "arrayGet") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "factLines") (EVar "facts"))))
(DTypeSig true "parenAt" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "parenAt" ((PVar "facts") (PVar "sl") (PVar "sc")) (EMatch (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "sl")) (arm (PCon "Some" (PVar "l")) () (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "sc")) (EBinOp "+" (EVar "sc") (ELit (LInt 1)))) (EVar "l")) (ELit (LString "(")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "parenSpan" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "parenSpan" ((PVar "facts") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "&&" (EApp (EApp (EApp (EVar "parenAt") (EVar "facts")) (EVar "sl")) (EVar "sc")) (EMatch (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "el")) (arm (PCon "Some" (PVar "l")) () (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "ec") (ELit (LInt 1)))) (EVar "ec")) (EVar "l")) (ELit (LString ")")))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig true "replaceSpan" (TyFun (TyCon "Binding") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "replaceSpan" ((PCon "Closed") (PCon "Some" (PVar "own")) PWild) (EApp (EVar "Some") (EVar "own")))
(DFunDef false "replaceSpan" (PWild PWild (PVar "tight")) (EVar "tight"))
(DTypeSig true "isNilPCon" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isNilPCon" ((PVar "name") (PCon "PCon" (PVar "n") PWild (PList))) (EBinOp "==" (EVar "n") (EVar "name")))
(DFunDef false "isNilPCon" (PWild PWild) (EVar "False"))
(DTypeSig true "matchToMapTransform" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyCon "Expr")))))))
(DFunDef false "matchToMapTransform" ((PVar "ctor") (PCon "PCon" (PVar "c") PWild (PList (PVar "binder"))) (PVar "body")) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EMatch (EApp (EVar "unwrapLoc") (EVar "body")) (arm (PCon "EApp" (PVar "hd") (PVar "inner")) () (EIf (EApp (EApp (EVar "isEVarNamed") (EVar "ctor")) (EVar "hd")) (EApp (EVar "Some") (ETuple (EVar "binder") (EVar "inner"))) (EVar "None"))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "matchToMapTransform" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "ctorVarPassthru" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "ctorVarPassthru" ((PVar "ctor") (PCon "PCon" (PVar "c") PWild (PList (PCon "PVar" (PVar "v") PWild PWild))) (PVar "body")) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EMatch (EApp (EVar "unwrapLoc") (EVar "body")) (arm (PCon "EApp" (PVar "hd") (PVar "arg")) () (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EVar "ctor")) (EVar "hd")) (EApp (EApp (EVar "isEVarNamed") (EVar "v")) (EVar "arg")))) (arm PWild () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "ctorVarPassthru" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "matchToMapErrPassthru" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "matchToMapErrPassthru" ((PVar "p") (PVar "body")) (EApp (EApp (EApp (EVar "ctorVarPassthru") (ELit (LString "Err"))) (EVar "p")) (EVar "body")))
(DTypeSig true "matchScrutOf" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "matchScrutOf" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EMatch" (PVar "s") PWild) () (EVar "s")) (arm PWild () (EVar "e"))))
(DTypeSig true "codePortions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "codePortions" ((PList) PWild PWild) (EListLit))
(DFunDef false "codePortions" ((PCons (PVar "l") (PVar "rest")) (PList) (PVar "n")) (EBinOp "::" (EVar "l") (EApp (EApp (EApp (EVar "codePortions") (EVar "rest")) (EListLit)) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DFunDef false "codePortions" ((PCons (PVar "l") (PVar "rest")) (PCons (PVar "c") (PVar "cs")) (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "commentLine") (EVar "c")) (EVar "n")) (EApp (EApp (EApp (EVar "codePortions") (EBinOp "::" (EVar "l") (EVar "rest"))) (EVar "cs")) (EVar "n")) (EIf (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EVar "n")) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "commentCol") (EVar "c"))) (EVar "l")) (EApp (EApp (EApp (EVar "codePortions") (EVar "rest")) (EVar "cs")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EApp (EApp (EVar "codePortions") (EVar "rest")) (EBinOp "::" (EVar "c") (EVar "cs"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "commentBlocks" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CommentBlock")))))
(DFunDef false "commentBlocks" ((PList) PWild) (EListLit))
(DFunDef false "commentBlocks" ((PCons (PVar "c") (PVar "rest")) (PVar "codeLines")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "commentLine") (EVar "c"))) (DoLet false false (PVar "trailing") (EBinOp "/=" (EApp (EVar "trimWs") (EApp (EApp (EVar "codeLineAt") (EVar "codeLines")) (EVar "line"))) (ELit (LString "")))) (DoExpr (EIf (EVar "trailing") (EBlock (DoLet false false (PVar "block") (ERecordCreate "CommentBlock" ((fa "blockFirst" (EVar "line")) (fa "blockLast" (EVar "line")) (fa "blockTrailing" (EVar "True")) (fa "blockText" (EApp (EVar "commentText") (EVar "c")))))) (DoExpr (EBinOp "::" (EVar "block") (EApp (EApp (EVar "commentBlocks") (EVar "rest")) (EVar "codeLines"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "commentBlockExtend") (EVar "rest")) (EVar "codeLines")) (EVar "line")) (EApp (EVar "commentText") (EVar "c"))) (arm (PTuple (PVar "lastLine") (PVar "text") (PVar "rest2")) () (EBlock (DoLet false false (PVar "block") (ERecordCreate "CommentBlock" ((fa "blockFirst" (EVar "line")) (fa "blockLast" (EVar "lastLine")) (fa "blockTrailing" (EVar "False")) (fa "blockText" (EVar "text"))))) (DoExpr (EBinOp "::" (EVar "block") (EApp (EApp (EVar "commentBlocks") (EVar "rest2")) (EVar "codeLines")))))))))))
(DTypeSig false "commentBlockExtend" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyTuple (TyCon "Int") (TyCon "String") (TyApp (TyCon "List") (TyCon "Comment"))))))))
(DFunDef false "commentBlockExtend" ((PList) PWild (PVar "last") (PVar "text")) (ETuple (EVar "last") (EVar "text") (EListLit)))
(DFunDef false "commentBlockExtend" ((PCons (PVar "c") (PVar "rest")) (PVar "codeLines") (PVar "last") (PVar "text")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EBinOp "+" (EVar "last") (ELit (LInt 1)))) (EBinOp "==" (EApp (EVar "trimWs") (EApp (EApp (EVar "codeLineAt") (EVar "codeLines")) (EBinOp "+" (EVar "last") (ELit (LInt 1))))) (ELit (LString "")))) (EApp (EApp (EApp (EApp (EVar "commentBlockExtend") (EVar "rest")) (EVar "codeLines")) (EBinOp "+" (EVar "last") (ELit (LInt 1)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "commentText") (EVar "c")))) (ELit (LString "")))) (EIf (EVar "otherwise") (ETuple (EVar "last") (EVar "text") (EBinOp "::" (EVar "c") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "proseComments" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "ProseComments"))))
(DFunDef false "proseComments" ((PVar "srcLines") (PVar "comments")) (EBlock (DoLet false false (PTuple (PVar "blocks") (PVar "dashes")) (EApp (EApp (EVar "partition") (EVar "isBlockComment")) (EVar "comments"))) (DoExpr (ERecordCreate "ProseComments" ((fa "proseBlocks" (EVar "blocks")) (fa "proseLines" (EApp (EApp (EVar "filterList") (EApp (EVar "ownLine") (EVar "srcLines"))) (EVar "dashes"))))))))
(DTypeSig false "isBlockComment" (TyFun (TyCon "Comment") (TyCon "Bool")))
(DFunDef false "isBlockComment" ((PVar "c")) (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EApp (EVar "commentText") (EVar "c"))))
(DTypeSig false "ownLine" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Comment") (TyCon "Bool"))))
(DFunDef false "ownLine" ((PVar "srcLines") (PVar "c")) (EBlock (DoLet false false (PVar "i") (EBinOp "-" (EApp (EVar "commentLine") (EVar "c")) (ELit (LInt 1)))) (DoExpr (EBinOp "||" (EBinOp "==" (EApp (EVar "commentCol") (EVar "c")) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "srcLines")))) (EBinOp "==" (EApp (EVar "trim") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "commentCol") (EVar "c"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "srcLines")))) (ELit (LString ""))))))))
(DTypeSig true "codeLineAt" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "codeLineAt" ((PVar "codeLines") (PVar "line")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "line") (ELit (LInt 1))) (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "codeLines")))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "codeLines")) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "nameSetOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "nameSetOf" ((PVar "names")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "insertNames") (EVar "names")) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig true "matchSpan" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "matchSpan" ((PVar "facts") (PVar "ctx") (PCon "EMatch" PWild (PVar "arms"))) (EMatch (ETuple (EFieldAccess (EVar "ctx") "ctxOwn") (EApp (EVar "lastArmSpan") (EVar "arms"))) (arm (PTuple (PCon "Some" (PAs "own" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild))) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EIf (EApp (EApp (EApp (EVar "parenAt") (EVar "facts")) (EVar "sl")) (EVar "sc")) (EApp (EVar "Some") (EVar "own")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))) (arm PWild () (EVar "None"))))
(DFunDef false "matchSpan" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "lastArmSpan" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "lastArmSpan" ((PVar "arms")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "arms"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Arm" PWild PWild (PVar "body")) () (EApp (EVar "tightSpan") (EVar "body")))))))
(DTypeSig true "ruleNameResliceInLoop" (TyCon "String"))
(DFunDef false "ruleNameResliceInLoop" () (ELit (LString "rule-reslice-in-loop")))
(DTypeSig true "ruleNameListAsSet" (TyCon "String"))
(DFunDef false "ruleNameListAsSet" () (ELit (LString "rule-list-as-set")))
(DTypeSig true "ruleNameWalkerWildcard" (TyCon "String"))
(DFunDef false "ruleNameWalkerWildcard" () (ELit (LString "rule-walker-wildcard")))
(DTypeSig true "ruleNameThreadedInvariant" (TyCon "String"))
(DFunDef false "ruleNameThreadedInvariant" () (ELit (LString "rule-threaded-invariant")))
(DTypeSig true "ruleNamePassthroughArm" (TyCon "String"))
(DFunDef false "ruleNamePassthroughArm" () (ELit (LString "rule-passthrough-arm")))
(DTypeSig true "ruleNameCommentStaleBacktick" (TyCon "String"))
(DFunDef false "ruleNameCommentStaleBacktick" () (ELit (LString "rule-comment-stale-backtick")))
(DTypeSig true "ruleNameDoctestEqualsTrue" (TyCon "String"))
(DFunDef false "ruleNameDoctestEqualsTrue" () (ELit (LString "rule-doctest-equals-true")))
(DTypeSig true "ruleNameCommentHistory" (TyCon "String"))
(DFunDef false "ruleNameCommentHistory" () (ELit (LString "rule-comment-history")))
(DTypeSig true "ruleNameCommentRuling" (TyCon "String"))
(DFunDef false "ruleNameCommentRuling" () (ELit (LString "rule-comment-ruling")))
(DTypeSig true "ruleNameCommentTombstone" (TyCon "String"))
(DFunDef false "ruleNameCommentTombstone" () (ELit (LString "rule-comment-tombstone")))
(DTypeSig true "ruleNameCommentEmoji" (TyCon "String"))
(DFunDef false "ruleNameCommentEmoji" () (ELit (LString "rule-comment-emoji")))
(DTypeSig true "ruleNameCommentDraft" (TyCon "String"))
(DFunDef false "ruleNameCommentDraft" () (ELit (LString "rule-comment-draft")))
(DTypeSig true "ruleNameCommentDeictic" (TyCon "String"))
(DFunDef false "ruleNameCommentDeictic" () (ELit (LString "rule-comment-deictic")))
(DTypeSig true "ruleNameCommentDeadPath" (TyCon "String"))
(DFunDef false "ruleNameCommentDeadPath" () (ELit (LString "rule-comment-dead-path")))
(DTypeSig true "ruleNameCommentProvenanceId" (TyCon "String"))
(DFunDef false "ruleNameCommentProvenanceId" () (ELit (LString "rule-comment-provenance-id")))
(DTypeSig true "ruleNameCommentShout" (TyCon "String"))
(DFunDef false "ruleNameCommentShout" () (ELit (LString "rule-comment-shout")))
(DTypeSig true "indentWidth" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "indentWidth" ((PVar "l")) (EBinOp "-" (EApp (EVar "stringLength") (EVar "l")) (EApp (EVar "stringLength") (EApp (EVar "trimLeft") (EVar "l")))))
(DTypeSig true "isCodeText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCodeText" ((PVar "l")) (EApp (EVar "not") (EBinOp "||" (EBinOp "==" (EApp (EVar "trim") (EVar "l")) (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EApp (EVar "trim") (EVar "l"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Constraint" true) (mem "Loc" true) (mem "Expr" true) (mem "Decl" true) (mem "orElseLoc" false) (mem "noBinderId" false) (mem "noDeclLoc" false) (mem "Ty" true) (mem "Pat" true) (mem "UseMember" true) (mem "Guard" true) (mem "Arm" true) (mem "patBoundNames" false) (mem "ImplMethod" true) (mem "DoStmt" true) (mem "Section" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "LetBind" true) (mem "FunClause" true) (mem "Ns" true) (mem "bareDecl" false) (mem "guardMissName" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "spellingNs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true) (mem "DeclPos" false) (mem "positionsDecls" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "splitOnChar" false) (mem "joinWith" false) (mem "startsWith" false) (mem "listLen" false) (mem "anyList" false) (mem "joinNl" false) (mem "dedupBy" false) (mem "insertNames" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "reverse" false) (mem "findMap" false) (mem "partition" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("string") ((mem "words" false) (mem "unwords" false) (mem "trim" false) (mem "trimLeft" false) (mem "lines" false))))
(DUse false (UseGroup ("support" "path") ((mem "stripMdk" false))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind") (mem "escape" false) (mem "isMatch" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentLine" false) (mem "commentText" false) (mem "commentCol" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "CommentBlock" true) (mem "Ctx" true) (mem "DirScope" true) (mem "Directive" true) (mem "FileFacts" true) (mem "ProseComments" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Memo" false) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "factLines" false) (mem "factScopes" false) (mem "fixLater" false) (mem "stdlibKnowsModule" false) (mem "stdlibSigIn" false))))
(DUse false (UseGroup ("tools" "lint_fix") ((mem "Binding" true) (mem "parenIfNeeded" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "BinderKind" true) (mem "Binder" true) (mem "binderOf" false) (mem "bindersNamed" false) (mem "wildImports" false))))
(DUse true (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false) (mem "mapChildExprs" false) (mem "stmtExprs" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "declBodies" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("ir" "sexp") ((mem "exprSexp" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false) (mem "oGetCtorSiblings" false))))
(DTypeSig true "ruleNameMatchParam" (TyCon "String"))
(DFunDef false "ruleNameMatchParam" () (ELit (LString "rule-match-on-param")))
(DTypeSig true "ruleNameDerivable" (TyCon "String"))
(DFunDef false "ruleNameDerivable" () (ELit (LString "rule-hand-rolled-derivable")))
(DTypeSig true "ruleNameStdlibReimpl" (TyCon "String"))
(DFunDef false "ruleNameStdlibReimpl" () (ELit (LString "rule-stdlib-reimpl")))
(DTypeSig true "ruleNameDuplicateBody" (TyCon "String"))
(DFunDef false "ruleNameDuplicateBody" () (ELit (LString "rule-duplicate-body")))
(DTypeSig true "ruleNameListRecursion" (TyCon "String"))
(DFunDef false "ruleNameListRecursion" () (ELit (LString "rule-list-recursion")))
(DTypeSig true "ruleNameTupleResult" (TyCon "String"))
(DFunDef false "ruleNameTupleResult" () (ELit (LString "rule-tuple-result")))
(DTypeSig true "ruleNameAdjacentBools" (TyCon "String"))
(DFunDef false "ruleNameAdjacentBools" () (ELit (LString "rule-adjacent-bools")))
(DTypeSig true "ruleNameBindThenDestructure" (TyCon "String"))
(DFunDef false "ruleNameBindThenDestructure" () (ELit (LString "rule-bind-then-destructure")))
(DTypeSig true "ruleNameLambdaSection" (TyCon "String"))
(DFunDef false "ruleNameLambdaSection" () (ELit (LString "rule-lambda-section")))
(DTypeSig true "ruleNameIfMaxMin" (TyCon "String"))
(DFunDef false "ruleNameIfMaxMin" () (ELit (LString "rule-if-max-min")))
(DTypeSig true "ruleNameAndThenPureMap" (TyCon "String"))
(DFunDef false "ruleNameAndThenPureMap" () (ELit (LString "rule-andthen-pure-map")))
(DTypeSig true "ruleNameDestructureInParam" (TyCon "String"))
(DFunDef false "ruleNameDestructureInParam" () (ELit (LString "rule-destructure-in-param")))
(DTypeSig true "ruleNameMissingSignature" (TyCon "String"))
(DFunDef false "ruleNameMissingSignature" () (ELit (LString "rule-missing-signature")))
(DTypeSig true "ruleNameNotEq" (TyCon "String"))
(DFunDef false "ruleNameNotEq" () (ELit (LString "rule-not-eq")))
(DTypeSig true "ruleNameBoolSimplify" (TyCon "String"))
(DFunDef false "ruleNameBoolSimplify" () (ELit (LString "rule-bool-simplify")))
(DTypeSig true "ruleNameRemParity" (TyCon "String"))
(DFunDef false "ruleNameRemParity" () (ELit (LString "rule-rem-parity")))
(DTypeSig true "ruleNameDoubleReverse" (TyCon "String"))
(DFunDef false "ruleNameDoubleReverse" () (ELit (LString "rule-double-reverse")))
(DTypeSig true "ruleNameFuseListPipeline" (TyCon "String"))
(DFunDef false "ruleNameFuseListPipeline" () (ELit (LString "rule-fuse-list-pipeline")))
(DTypeSig true "ruleNameWhenUnless" (TyCon "String"))
(DFunDef false "ruleNameWhenUnless" () (ELit (LString "rule-when-unless")))
(DTypeSig true "ruleNameComplementPredicate" (TyCon "String"))
(DFunDef false "ruleNameComplementPredicate" () (ELit (LString "rule-complement-predicate")))
(DTypeSig true "ruleNameMatchToMap" (TyCon "String"))
(DFunDef false "ruleNameMatchToMap" () (ELit (LString "rule-match-to-map")))
(DTypeSig true "ruleNameEagerDefault" (TyCon "String"))
(DFunDef false "ruleNameEagerDefault" () (ELit (LString "rule-eager-default")))
(DTypeSig true "ruleNameOptionEliminators" (TyCon "String"))
(DFunDef false "ruleNameOptionEliminators" () (ELit (LString "rule-option-eliminators")))
(DTypeSig true "ruleNameBindChainToDo" (TyCon "String"))
(DFunDef false "ruleNameBindChainToDo" () (ELit (LString "rule-bind-chain-to-do")))
(DTypeSig true "ruleNameDeadCode" (TyCon "String"))
(DFunDef false "ruleNameDeadCode" () (ELit (LString "rule-dead-code")))
(DTypeSig true "ruleNameConcatToInterp" (TyCon "String"))
(DFunDef false "ruleNameConcatToInterp" () (ELit (LString "rule-concat-to-interp")))
(DTypeSig true "ruleNameSelfShadowExtern" (TyCon "String"))
(DFunDef false "ruleNameSelfShadowExtern" () (ELit (LString "rule-self-shadow-extern")))
(DTypeSig true "ruleNameUnusedImport" (TyCon "String"))
(DFunDef false "ruleNameUnusedImport" () (ELit (LString "rule-unused-import")))
(DTypeSig true "ruleNameUnusedParam" (TyCon "String"))
(DFunDef false "ruleNameUnusedParam" () (ELit (LString "rule-unused-param")))
(DTypeSig true "ruleNameUnusedLocal" (TyCon "String"))
(DFunDef false "ruleNameUnusedLocal" () (ELit (LString "rule-unused-local")))
(DTypeSig true "ruleNameLetUnderscoreUnit" (TyCon "String"))
(DFunDef false "ruleNameLetUnderscoreUnit" () (ELit (LString "rule-let-underscore-unit")))
(DTypeSig true "ruleNameDiscardedResult" (TyCon "String"))
(DFunDef false "ruleNameDiscardedResult" () (ELit (LString "rule-discarded-result")))
(DTypeSig true "ruleNameFoldableOnResult" (TyCon "String"))
(DFunDef false "ruleNameFoldableOnResult" () (ELit (LString "rule-foldable-on-result")))
(DTypeSig true "ruleNameAccumulatorAppend" (TyCon "String"))
(DFunDef false "ruleNameAccumulatorAppend" () (ELit (LString "rule-accumulator-append")))
(DTypeSig true "ruleNamePreferAssignOp" (TyCon "String"))
(DFunDef false "ruleNamePreferAssignOp" () (ELit (LString "rule-prefer-assign-op")))
(DTypeSig true "ruleNamePromissoryReader" (TyCon "String"))
(DFunDef false "ruleNamePromissoryReader" () (ELit (LString "rule-promissory-reader")))
(DTypeSig true "ruleNameOrElseStaircase" (TyCon "String"))
(DFunDef false "ruleNameOrElseStaircase" () (ELit (LString "rule-orelse-staircase")))
(DTypeSig true "ruleNameCloneType" (TyCon "String"))
(DFunDef false "ruleNameCloneType" () (ELit (LString "rule-clone-type")))
(DTypeSig true "ruleNameParamClump" (TyCon "String"))
(DFunDef false "ruleNameParamClump" () (ELit (LString "rule-param-clump")))
(DTypeSig true "ruleNameClauseMap" (TyCon "String"))
(DFunDef false "ruleNameClauseMap" () (ELit (LString "rule-clause-map")))
(DTypeSig true "ruleNameDirectiveReason" (TyCon "String"))
(DFunDef false "ruleNameDirectiveReason" () (ELit (LString "rule-directive-reason")))
(DTypeSig true "ruleNameRegexLiteral" (TyCon "String"))
(DFunDef false "ruleNameRegexLiteral" () (ELit (LString "rule-regex-literal")))
(DTypeSig true "ruleNameTestBoolLiteralEqual" (TyCon "String"))
(DFunDef false "ruleNameTestBoolLiteralEqual" () (ELit (LString "rule-test-bool-literal-equal")))
(DTypeSig true "ruleNameTestEqualNone" (TyCon "String"))
(DFunDef false "ruleNameTestEqualNone" () (ELit (LString "rule-test-equal-none")))
(DTypeSig true "ruleNameEscapedProgram" (TyCon "String"))
(DFunDef false "ruleNameEscapedProgram" () (ELit (LString "rule-escaped-program")))
(DTypeSig true "ruleNameTestBoolHelper" (TyCon "String"))
(DFunDef false "ruleNameTestBoolHelper" () (ELit (LString "rule-test-bool-helper")))
(DTypeSig true "ruleNameTestEqualInTrue" (TyCon "String"))
(DFunDef false "ruleNameTestEqualInTrue" () (ELit (LString "rule-test-equal-in-true")))
(DTypeSig true "ruleNameShellInterpolation" (TyCon "String"))
(DFunDef false "ruleNameShellInterpolation" () (ELit (LString "rule-shell-interpolation")))
(DTypeSig true "ruleNameHashedRawBlock" (TyCon "String"))
(DFunDef false "ruleNameHashedRawBlock" () (ELit (LString "rule-hashed-raw-block")))
(DTypeSig true "ruleNamePreludeShadow" (TyCon "String"))
(DFunDef false "ruleNamePreludeShadow" () (ELit (LString "rule-prelude-shadow")))
(DTypeSig false "isStdlibPath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStdlibPath" ((PVar "path")) (EApp (EApp (EVar "contains") (ELit (LString "stdlib"))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "path"))))
(DTypeSig true "factFilePath" (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "factFilePath" ((PVar "facts") (PVar "path")) (EIf (EBinOp "==" (EFieldAccess (EVar "facts") "ffCanonPath") (ELit (LString ""))) (EVar "path") (EFieldAccess (EVar "facts") "ffCanonPath")))
(DTypeSig true "isStdlibFile" (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isStdlibFile" ((PVar "facts") (PVar "path")) (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "facts") "ffStdlibRel")) (EApp (EVar "isStdlibPath") (EVar "path"))))
(DTypeSig true "stdlibModuleOfFile" (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdlibModuleOfFile" ((PVar "facts") (PVar "path")) (EMatch (EFieldAccess (EVar "facts") "ffStdlibRel") (arm (PCon "Some" (PVar "rel")) () (EApp (EVar "stdlibModuleOf") (EBinOp "++" (EBinOp "++" (ELit (LString "stdlib/")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EVar "stdlibModuleOf") (EVar "path")))))
(DTypeSig false "stdlibModuleOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "stdlibModuleOf" ((PVar "path")) (EApp (EApp (EVar "stdlibModuleGo") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EApp (EVar "stripMdk") (EVar "path")))) (EVar "None")))
(DTypeSig false "stdlibModuleGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdlibModuleGo" ((PList) (PVar "found")) (EVar "found"))
(DFunDef false "stdlibModuleGo" ((PCons (PVar "seg") (PVar "rest")) (PVar "found")) (EIf (EBinOp "==" (EVar "seg") (ELit (LString "stdlib"))) (EApp (EApp (EVar "stdlibModuleGo") (EVar "rest")) (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "rest")))) (EApp (EApp (EVar "stdlibModuleGo") (EVar "rest")) (EVar "found"))))
(DTypeSig true "collectDirectives" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Directive"))))
(DFunDef false "collectDirectives" ((PVar "cmts")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EVar "dirToList") (EApp (EVar "parseDirective") (EVar "c"))))) (EVar "cmts")))
(DTypeSig true "declPosSpan" (TyFun (TyCon "DeclPos") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "declPosSpan" ((PVar "p")) (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "declPosEndLine") (EVar "p"))))
(DTypeSig true "signatureHeads" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "signatureHeads" ((PVar "prog") (PVar "pos")) (EApp (EVar "headsOf") (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (EVar "bareDecl")) (EVar "prog"))) (EApp (EVar "positionsDecls") (EVar "pos")))))
(DTypeSig false "headsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "headsOf" ((PCons (PTuple (PCon "DTypeSig" PWild (PVar "n") PWild PWild) (PVar "p")) (PAs "rest" (PCons (PTuple (PCon "DFunDef" PWild (PVar "m") PWild PWild (PCon "Loc" PWild (PVar "l") PWild PWild PWild) PWild) PWild) PWild)))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EBinOp "::" (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EVar "l")) (EApp (EVar "headsOf") (EVar "rest"))) (EApp (EVar "headsOf") (EVar "rest"))))
(DFunDef false "headsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "headsOf") (EVar "rest")))
(DFunDef false "headsOf" ((PList)) (EListLit))
(DTypeSig true "collectDirectivesIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "Directive"))))))
(DFunDef false "collectDirectivesIn" ((PVar "spans") (PVar "heads") (PVar "cmts")) (EBlock (DoLet false false (PVar "ends") (EApp (EVar "M.fromList") (EVar "spans"))) (DoLet false false (PVar "headEnds") (EApp (EVar "M.fromList") (EVar "heads"))) (DoLet false false (PVar "extents") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (EVar "commentExtent")) (EVar "cmts")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EVar "dirToList") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "widenDirective") (EVar "ends")) (EVar "headEnds")) (EVar "extents")) (EVar "c"))) (EApp (EVar "parseDirective") (EVar "c")))))) (EVar "cmts")))))
(DTypeSig false "commentExtent" (TyFun (TyCon "Comment") (TyTuple (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "commentExtent" ((PVar "c")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "commentText") (EVar "c"))) (DoExpr (ETuple (EApp (EVar "commentLine") (EVar "c")) (ETuple (EBinOp "-" (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "listLen") (EApp (EVar "lines") (EVar "text")))) (ELit (LInt 1))) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-- |"))) (EVar "text")) (EApp (EApp (EVar "startsWith") (ELit (LString "{- |"))) (EVar "text"))))))))
(DTypeSig false "anchorLine" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Bool"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "anchorLine" ((PVar "extents") (PVar "target")) (EMatch (EApp (EApp (EVar "M.get") (EVar "target")) (EVar "extents")) (arm (PCon "Some" (PTuple PWild (PCon "True"))) () (EBinOp "+" (EApp (EApp (EVar "afterComments") (EVar "extents")) (EVar "target")) (ELit (LInt 1)))) (arm PWild () (EVar "target"))))
(DTypeSig false "afterComments" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Bool"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "afterComments" ((PVar "extents") (PVar "t")) (EMatch (EApp (EApp (EVar "M.get") (EVar "t")) (EVar "extents")) (arm (PCon "Some" (PTuple (PVar "lastLine") PWild)) () (EMatch (EApp (EApp (EVar "M.get") (EBinOp "+" (EVar "lastLine") (ELit (LInt 1)))) (EVar "extents")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "afterComments") (EVar "extents")) (EBinOp "+" (EVar "lastLine") (ELit (LInt 1))))) (arm (PCon "None") () (EVar "lastLine")))) (arm (PCon "None") () (EBinOp "-" (EVar "t") (ELit (LInt 1))))))
(DTypeSig false "widenDirective" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Bool"))) (TyFun (TyCon "Comment") (TyFun (TyCon "Directive") (TyCon "Directive")))))))
(DFunDef false "widenDirective" ((PVar "ends") (PVar "headEnds") (PVar "extents") (PVar "c") (PCon "Directive" (PVar "own") (PCon "DScopeLine" (PVar "target")) (PVar "names"))) (EIf (EBinOp "==" (EVar "target") (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "anchor") (EApp (EApp (EVar "anchorLine") (EVar "extents")) (EVar "target"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "anchor")) (EVar "ends")) (arm (PCon "Some" (PVar "lastLine")) () (EBlock (DoLet false false (PVar "headLine") (EApp (EApp (EVar "optionOr") (EVar "anchor")) (EApp (EApp (EVar "M.get") (EVar "anchor")) (EVar "headEnds")))) (DoExpr (EApp (EApp (EApp (EVar "Directive") (EVar "own")) (EApp (EApp (EVar "DScopeSpan") (EVar "target")) (EApp (EApp (EMethodRef "max") (EVar "headLine")) (EApp (EApp (EMethodRef "max") (EVar "target")) (EVar "lastLine"))))) (EVar "names"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "Directive") (EVar "own")) (EApp (EVar "DScopeLine") (EVar "target"))) (EVar "names")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "widenDirective" (PWild PWild PWild PWild (PVar "d")) (EVar "d"))
(DTypeSig false "dirToList" (TyFun (TyApp (TyCon "Option") (TyCon "Directive")) (TyApp (TyCon "List") (TyCon "Directive"))))
(DFunDef false "dirToList" ((PCon "None")) (EListLit))
(DFunDef false "dirToList" ((PCon "Some" (PVar "d"))) (EListLit (EVar "d")))
(DTypeSig true "parseDirective" (TyFun (TyCon "Comment") (TyApp (TyCon "Option") (TyCon "Directive"))))
(DFunDef false "parseDirective" ((PVar "c")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "trimWs") (EApp (EVar "commentText") (EVar "c")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "body")) (EApp (EApp (EVar "parseDirectiveBody") (EApp (EVar "commentLine") (EVar "c"))) (EApp (EVar "trimWs") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "body"))) (EVar "body")))) (EVar "None")))))
(DTypeSig false "lintDisableNextLineRe" (TyCon "Regex"))
(DFunDef false "lintDisableNextLineRe" () (EApp (EVar "keywordRe") (ELit (LString "lint-disable-next-line"))))
(DTypeSig false "lintDisableLineRe" (TyCon "Regex"))
(DFunDef false "lintDisableLineRe" () (EApp (EVar "keywordRe") (ELit (LString "lint-disable-line"))))
(DTypeSig false "lintDisableFileRe" (TyCon "Regex"))
(DFunDef false "lintDisableFileRe" () (EApp (EVar "keywordRe") (ELit (LString "lint-disable-file"))))
(DTypeSig false "keywordRe" (TyFun (TyCon "String") (TyCon "Regex")))
(DFunDef false "keywordRe" ((PVar "kw")) (EApp (EVar "compileOrPanic") (EBinOp "++" (EBinOp "++" (ELit (LString "^")) (EApp (EVar "escape") (EVar "kw"))) (ELit (LString "($|[ \\t].*)$")))))
(DTypeSig false "parseDirectiveBody" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Directive")))))
(DFunDef false "parseDirectiveBody" ((PVar "line") (PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "lint-"))) (EVar "s")) (EApp (EApp (EVar "parseDirectiveKeyword") (EVar "line")) (EVar "s")) (EVar "None")))
(DTypeSig false "parseDirectiveKeyword" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Directive")))))
(DFunDef false "parseDirectiveKeyword" ((PVar "line") (PVar "s")) (EMatch (EApp (EApp (EVar "matchKeyword") (EVar "lintDisableNextLineRe")) (EVar "s")) (arm (PCon "Some" (PVar "names")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Directive") (EVar "line")) (EApp (EVar "DScopeLine") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (EApp (EVar "parseRuleNames") (EVar "names"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "matchKeyword") (EVar "lintDisableLineRe")) (EVar "s")) (arm (PCon "Some" (PVar "names")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Directive") (EVar "line")) (EApp (EVar "DScopeLine") (EVar "line"))) (EApp (EVar "parseRuleNames") (EVar "names"))))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "names")) (EApp (EApp (EApp (EVar "Directive") (EVar "line")) (EVar "DScopeFile")) (EApp (EVar "parseRuleNames") (EVar "names"))))) (EApp (EApp (EVar "matchKeyword") (EVar "lintDisableFileRe")) (EVar "s"))))))))
(DTypeSig false "matchKeyword" (TyFun (TyCon "Regex") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "matchKeyword" ((PVar "re") (PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "re")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "g")) PWild) () (EApp (EVar "Some") (EApp (EVar "trimWs") (EFieldAccess (EVar "g") "text")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "parseRuleNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "parseRuleNames" ((PVar "s")) (EApp (EApp (EVar "filterList") (EVar "nonEmptyStr")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "splitOnChar") (ELit (LChar " ")))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar ","))) (EVar "s")))))
(DTypeSig false "nonEmptyStr" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nonEmptyStr" ((PVar "n")) (EBinOp "/=" (EVar "n") (ELit (LString ""))))
(DTypeSig true "trimWs" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trimWs" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "trimWsStart") (EVar "cs")) (EVar "n")) (ELit (LInt 0)))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "trimWsEnd") (EVar "cs")) (EVar "a")) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EVar "a")) (EVar "b")) (EVar "s")))))
(DTypeSig false "trimWsStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trimWsStart" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "i") (EIf (EApp (EVar "isWsChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "trimWsEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trimWsEnd" ((PVar "cs") (PVar "a") (PVar "n0")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (EVar "a")) (EVar "a") (EIf (EApp (EVar "isWsChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "cs"))) (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "n") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "n0"))))
(DTypeSig false "isWsChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWsChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))) (EBinOp "==" (EVar "c") (ELit (LChar "\r")))) (EBinOp "==" (EVar "c") (ELit (LChar "\n")))))
(DTypeSig true "unwrapLoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "unwrapLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "unwrapLoc") (EVar "e")))
(DFunDef false "unwrapLoc" ((PVar "e")) (EVar "e"))
(DTypeSig true "firstLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "firstLoc" ((PVar "e")) (EApp (EApp (EVar "findMap") (EVar "firstLoc")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig true "declLocList" (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "declLocList" ((PVar "pos") (PVar "prog")) (EApp (EApp (EVar "zipDeclLoc") (EVar "prog")) (EApp (EVar "positionsDecls") (EVar "pos"))))
(DTypeSig false "zipDeclLoc" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "DeclPos")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "zipDeclLoc" ((PList) PWild) (EListLit))
(DFunDef false "zipDeclLoc" ((PCons (PVar "d") (PVar "ds")) (PList)) (EBinOp "::" (ETuple (EVar "d") (EVar "None")) (EApp (EApp (EVar "zipDeclLoc") (EVar "ds")) (EListLit))))
(DFunDef false "zipDeclLoc" ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "p") (PVar "ps"))) (EBinOp "::" (ETuple (EVar "d") (EApp (EVar "Some") (EApp (EVar "declPosToLoc") (EVar "p")))) (EApp (EApp (EVar "zipDeclLoc") (EVar "ds")) (EVar "ps"))))
(DTypeSig false "declPosToLoc" (TyFun (TyCon "DeclPos") (TyCon "Loc")))
(DFunDef false "declPosToLoc" ((PVar "p")) (EApp (EApp (EVar "lineLoc") (ELit (LString ""))) (EApp (EVar "declPosLine") (EVar "p"))))
(DTypeSig true "lineLoc" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Loc"))))
(DFunDef false "lineLoc" ((PVar "file") (PVar "line")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0))))
(DTypeSig true "isBareParam" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isBareParam" ((PVar "p") (PCon "PVar" (PVar "q") PWild PWild)) (EBinOp "==" (EVar "p") (EVar "q")))
(DFunDef false "isBareParam" (PWild PWild) (EVar "False"))
(DTypeSig true "matchBodyOnBareParam" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Arm")))))))
(DFunDef false "matchBodyOnBareParam" ((PVar "pats") (PVar "body")) (EMatch (EApp (EVar "unwrapLoc") (EVar "body")) (arm (PCon "EMatch" (PVar "scrut") (PVar "arms")) () (EMatch (EApp (EVar "unwrapLoc") (EVar "scrut")) (arm (PCon "EVar" (PVar "p")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "p") (EVar "k") (EVar "arms")))) (EApp (EApp (EVar "paramIndex") (EVar "p")) (EVar "pats")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig true "patIsWild" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patIsWild" ((PCon "PWild")) (EVar "True"))
(DFunDef false "patIsWild" ((PCon "PVar" (PVar "n") PWild PWild)) (EBinOp "==" (EVar "n") (EVar "guardMissName")))
(DFunDef false "patIsWild" (PWild) (EVar "False"))
(DTypeSig true "armRebindsParam" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyFun (TyCon "Arm") (TyCon "Bool")))))
(DFunDef false "armRebindsParam" ((PVar "pats") (PVar "k") (PCon "Arm" (PVar "pat") PWild PWild)) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EDictApp "flatMap") (EVar "patBoundNames")) (EBinOp "++" (EApp (EApp (EVar "take") (EVar "k")) (EVar "pats")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "pats"))))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "others")))) (EApp (EVar "patBoundNames") (EVar "pat"))))))
(DTypeSig false "paramIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "paramIndex" ((PVar "p") (PVar "pats")) (EApp (EApp (EApp (EVar "paramIndexGo") (EVar "p")) (EVar "pats")) (ELit (LInt 0))))
(DTypeSig false "paramIndexGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "paramIndexGo" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "paramIndexGo" ((PVar "p") (PCons (PVar "pat") (PVar "rest")) (PVar "i")) (EIf (EApp (EApp (EVar "isBareParam") (EVar "p")) (EVar "pat")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "paramIndexGo") (EVar "p")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "armToClause" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Int") (TyFun (TyCon "Arm") (TyCon "Decl"))))))))
(DFunDef false "armToClause" ((PVar "vis") (PVar "name") (PVar "p") (PVar "pats") (PVar "k") (PCon "Arm" (PVar "pat") PWild (PVar "body"))) (EBlock (DoLet false false (PVar "cpat") (EIf (EBinOp "&&" (EApp (EVar "patIsWild") (EVar "pat")) (EApp (EApp (EVar "wholeWordIn") (EVar "p")) (EApp (EVar "exprToString") (EVar "body")))) (EApp (EApp (EApp (EVar "PVar") (EVar "p")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "vis")) (EVar "name")) (EApp (EApp (EApp (EVar "replaceAt") (EVar "k")) (EVar "cpat")) (EVar "pats"))) (EVar "body")) (EVar "noDeclLoc")) (EVar "noBinderId")))))
(DTypeSig false "replaceAt" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "replaceAt" (PWild PWild (PList)) (EListLit))
(DFunDef false "replaceAt" ((PLit (LInt 0)) (PVar "x") (PCons PWild (PVar "rest"))) (EBinOp "::" (EVar "x") (EVar "rest")))
(DFunDef false "replaceAt" ((PVar "n") (PVar "x") (PCons (PVar "y") (PVar "rest"))) (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "replaceAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "x")) (EVar "rest"))))
(DTypeSig true "wholeWordIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "wholeWordIn" ((PVar "name") (PVar "s")) (EApp (EApp (EVar "isMatch") (EApp (EVar "compileOrPanic") (EApp (EVar "wholeWordPattern") (EVar "name")))) (EVar "s")))
(DTypeSig false "wholeWordPattern" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wholeWordPattern" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "(?:^|[^A-Za-z0-9_'])")) (EApp (EVar "escape") (EVar "name"))) (ELit (LString "(?:$|[^A-Za-z0-9_'])"))))
(DTypeSig true "ctorIsSingle" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorIsSingle" ((PVar "orc") (PVar "c")) (EMatch (EApp (EApp (EVar "oGetCtorSiblings") (EVar "orc")) (EVar "c")) (arm (PCon "Some" (PVar "ctors")) () (EBinOp "==" (EApp (EVar "listLen") (EVar "ctors")) (ELit (LInt 1)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "tyHeadName" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "tyHeadName" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "tyHeadName" ((PCon "TyApp" (PVar "f") PWild)) (EApp (EVar "tyHeadName") (EVar "f")))
(DFunDef false "tyHeadName" (PWild) (EVar "None"))
(DTypeSig true "tyVarsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyVarsOf" ((PCon "TyVar" (PVar "v"))) (EListLit (EVar "v")))
(DFunDef false "tyVarsOf" ((POr (PRec "TyCon" () false) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DFunDef false "tyVarsOf" ((POr (PCon "TyApp" (PVar "a") (PVar "b")) (PCon "TyFun" (PVar "a") (PVar "b")))) (EBinOp "++" (EApp (EVar "tyVarsOf") (EVar "a")) (EApp (EVar "tyVarsOf") (EVar "b"))))
(DFunDef false "tyVarsOf" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "tyVarsOf")) (EVar "ts")))
(DFunDef false "tyVarsOf" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "constrTyVars")) (EVar "cs")) (EApp (EVar "tyVarsOf") (EVar "t"))))
(DFunDef false "tyVarsOf" ((POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) (EApp (EVar "tyVarsOf") (EVar "t")))
(DTypeSig true "tyMentionsCon" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "tyMentionsCon" ((PVar "n") (PRec "TyCon" ((rf "tyConName" None)) true)) (EBinOp "==" (EVar "tyConName") (EVar "n")))
(DFunDef false "tyMentionsCon" (PWild (POr (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EVar "False"))
(DFunDef false "tyMentionsCon" ((PVar "n") (POr (PCon "TyApp" (PVar "a") (PVar "b")) (PCon "TyFun" (PVar "a") (PVar "b")))) (EBinOp "||" (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "a")) (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "b"))))
(DFunDef false "tyMentionsCon" ((PVar "n") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "any") (EApp (EVar "tyMentionsCon") (EVar "n"))) (EVar "ts")))
(DFunDef false "tyMentionsCon" ((PVar "n") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "t")))
(DFunDef false "tyMentionsCon" ((PVar "n") (POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "t")))
(DTypeSig false "constrTyVars" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrTyVars" ((PVar "c")) (EApp (EApp (EDictApp "flatMap") (EVar "tyVarsOf")) (EFieldAccess (EVar "c") "constraintArgs")))
(DTypeSig true "topDefNameL" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "topDefNameL" ((PTuple (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) (PVar "loc"))) (EListLit (ETuple (EVar "name") (EVar "loc"))))
(DFunDef false "topDefNameL" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "topDefNameL") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "topDefNameL" (PWild) (EListLit))
(DTypeSig true "dedupeNamesLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "dedupeNamesLoc" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EVar "xs")))
(DTypeSig true "clauseTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clauseTable" ((PVar "prog")) (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "cs")) (EApp (EVar "reverse") (EVar "cs")))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "clauseTableAdd")) (EApp (EVar "M.fromList") (EListLit))) (EVar "prog"))))
(DTypeSig false "clauseTableAdd" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "Decl") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))
(DFunDef false "clauseTableAdd" ((PVar "m") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "clauseTableAdd") (EVar "m")) (EVar "d")))
(DFunDef false "clauseTableAdd" ((PVar "m") (PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "n")) (EListLit (ETuple (EVar "ps") (EVar "body")))) (EVar "m")))
(DFunDef false "clauseTableAdd" ((PVar "m") PWild) (EVar "m"))
(DTypeSig true "stripELoc" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripELoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "stripELoc") (EVar "e")))
(DFunDef false "stripELoc" ((PVar "e")) (EVar "e"))
(DTypeSig true "appSpineOf" (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "appSpineOf" ((PVar "e")) (EApp (EApp (EVar "appSpineGo") (EVar "e")) (EListLit)))
(DTypeSig true "appArgsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "appArgsOf" ((PVar "e")) (EMatch (EApp (EVar "appSpineOf") (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EVar "args"))))
(DTypeSig false "appSpineGo" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpineGo" ((PVar "e") (PVar "acc")) (EMatch (EApp (EVar "stripELoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "a")) () (EApp (EApp (EVar "appSpineGo") (EVar "f")) (EBinOp "::" (EVar "a") (EVar "acc")))) (arm (PVar "other") () (ETuple (EVar "other") (EVar "acc")))))
(DTypeSig true "paramNameOf" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "paramNameOf" ((PCon "PVar" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "paramNameOf" (PWild) (EVar "None"))
(DTypeSig true "memberLocalIfOrigin" (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "memberLocalIfOrigin" ((PVar "stdName") (PCon "UseMember" (PVar "origin") PWild PWild (PVar "alias"))) (EIf (EBinOp "==" (EVar "origin") (EVar "stdName")) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EVar "origin")) (EVar "alias"))) (EVar "None")))
(DTypeSig true "lastSegOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lastSegOf" ((PVar "segments")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "segments"))))
(DTypeSig true "isEVarNamed" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isEVarNamed" ((PVar "x") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "w")) () (EBinOp "==" (EVar "w") (EVar "x"))) (arm PWild () (EVar "False"))))
(DTypeSig true "mentionsVar" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "mentionsVar" ((PVar "x") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "w")) () (EBinOp "==" (EVar "w") (EVar "x"))) (arm (PVar "e2") () (EApp (EApp (EVar "anyList") (EApp (EVar "mentionsVar") (EVar "x"))) (EApp (EVar "childExprs") (EVar "e2"))))))
(DTypeSig true "countVar" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Int"))))
(DFunDef false "countVar" ((PVar "x") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "w")) () (EIf (EBinOp "==" (EVar "w") (EVar "x")) (ELit (LInt 1)) (ELit (LInt 0)))) (arm (PVar "e2") () (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (EApp (EVar "countVar") (EVar "x"))) (EApp (EVar "childExprs") (EVar "e2")))))))
(DTypeSig false "implMethodsBodyKey" (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyCon "String")))
(DFunDef false "implMethodsBodyKey" ((PVar "ms")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "implMethodBodySexp")) (EVar "ms"))))
(DTypeSig false "implMethodBodySexp" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodBodySexp" ((PCon "ImplMethod" PWild PWild (PVar "body"))) (EApp (EVar "exprSexp") (EVar "body")))
(DTypeSig true "andThenEtaFn" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "andThenEtaFn" ((PVar "x") (PVar "arg")) (EMatch (EApp (EVar "unwrapLoc") (EVar "arg")) (arm (PCon "EApp" (PVar "f") (PVar "lastArg")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EVar "x")) (EVar "lastArg")) (EApp (EVar "not") (EApp (EApp (EVar "mentionsVar") (EVar "x")) (EVar "f")))))) (EApp (EVar "Some") (EVar "f"))) (arm PWild () (EVar "None"))))
(DTypeSig true "etaNameFn" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "etaNameFn" ((PVar "x") (PVar "arg")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThenEtaFn") (EVar "x")) (EVar "arg"))) (ELam ((PVar "f")) (EIf (EApp (EVar "isName") (EVar "f")) (EApp (EVar "Some") (EVar "f")) (EVar "None")))))
(DTypeSig true "isName" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "rewriteExprBU" (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "rewriteExprBU" ((PVar "f") (PVar "e")) (EApp (EVar "f") (EApp (EApp (EVar "mapChildExprs") (EApp (EVar "rewriteExprBU") (EVar "f"))) (EVar "e"))))
(DTypeSig true "detApply" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "detApply" ((PVar "det") (PVar "e")) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EVar "det") (EVar "e"))))
(DTypeSig true "exprRuleVisitors" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Finding"))) (TyApp (TyCon "List") (TyCon "Visitor"))))))
(DFunDef false "exprRuleVisitors" ((PVar "excl") (PVar "det") (PVar "mkFinding")) (EApp (EApp (EApp (EApp (EVar "exprRuleEditVisitors") (EVar "excl")) (EVar "det")) (ELam (PWild PWild PWild) (EVar "None"))) (ELam ((PVar "loc") (PVar "hit") PWild) (EApp (EApp (EVar "mkFinding") (EVar "loc")) (EVar "hit")))))
(DTypeSig true "exprRuleEditVisitors" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))) (TyFun (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))) (TyApp (TyCon "List") (TyCon "Visitor")))))))
(DFunDef false "exprRuleEditVisitors" ((PVar "excl") (PVar "det") (PVar "fixOf") (PVar "mkFinding")) (EListLit (EApp (EVar "OnAnyExpr") (EApp (EApp (EApp (EApp (EVar "exprRuleEditHit") (EVar "excl")) (EVar "det")) (EVar "fixOf")) (EVar "mkFinding")))))
(DTypeSig false "exprRuleEditHit" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))) (TyFun (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))) (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "exprRuleEditHit" ((PVar "excl") (PVar "det") (PVar "fixOf") (PVar "mkFinding") (PVar "ctx") (PVar "e")) (EIf (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "ctx") "ctxInTest")) (EApp (EVar "excl") (EFieldAccess (EVar "ctx") "ctxDeclName"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "det") (EVar "e")) (arm (PCon "Some" (PVar "hit")) () (EListLit (EApp (EApp (EApp (EVar "mkFinding") (EApp (EApp (EVar "nodeLoc") (EVar "ctx")) (EVar "e"))) (EVar "hit")) (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EVar "fixOf") (EVar "ctx")) (EVar "e")) (EVar "hit"))))))) (arm (PCon "None") () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "underAttributes" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "underAttributes" ((PVar "fix") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EMatch (EApp (EApp (EVar "underAttributes") (EVar "fix")) (EVar "d")) (arm (PCon "Some" (PList (PVar "d2"))) () (EApp (EVar "Some") (EListLit (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EVar "d2"))))) (arm PWild () (EVar "None"))))
(DFunDef false "underAttributes" ((PVar "fix") (PVar "d")) (EApp (EVar "fix") (EVar "d")))
(DTypeSig false "declBodyFix" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "declBodyFix" ((PVar "tests") (PVar "excl") (PVar "rw") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "vis") (PVar "name") (PVar "pats") (PVar "body") (PVar "site") (PVar "bid"))) (EIf (EApp (EVar "excl") (EVar "name")) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bodyFix") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "vis")) (EVar "name")) (EVar "pats")) (EVar "b")) (EVar "site")) (EVar "bid")))) (EVar "rw")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PAs "d" (PCon "DAttrib" PWild PWild))) (EApp (EApp (EVar "underAttributes") (EVar "go")) (EVar "d"))) (clause ((PAs "d" (PRec "DImpl" ((rf "implOrigin" PWild) (rf "methods" None)) false))) (EBlock (DoLet false false (PVar "methods2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "fixImplMethodWith") (EVar "excl")) (EVar "rw"))) (EVar "methods"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "implMethodsBodyKey") (EVar "methods2")) (EApp (EVar "implMethodsBodyKey") (EVar "methods"))) (EVar "None") (EApp (EVar "Some") (EListLit (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EVar "methods2")))))))))) (clause ((PCon "DTest" (PVar "pub") (PVar "name") (PVar "loc") (PVar "body"))) (EIf (EVar "tests") (EApp (EApp (EApp (EVar "bodyFix") (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EVar "loc"))) (EVar "rw")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "ps") (PVar "loc") (PVar "body"))) (EIf (EVar "tests") (EApp (EApp (EApp (EVar "bodyFix") (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "ps")) (EVar "loc"))) (EVar "rw")) (EVar "body")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "fixImplMethodWith" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod")))))
(DFunDef false "fixImplMethodWith" ((PVar "excl") (PVar "rw") (PCon "ImplMethod" (PVar "nm") (PVar "ps") (PVar "body"))) (EIf (EApp (EVar "excl") (EVar "nm")) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "nm")) (EVar "ps")) (EVar "body")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "nm")) (EVar "ps")) (EApp (EVar "rw") (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bodyFix" (TyFun (TyFun (TyCon "Expr") (TyCon "Decl")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "bodyFix" ((PVar "rebuild") (PVar "rw") (PVar "body")) (EBlock (DoLet false false (PVar "body2") (EApp (EVar "rw") (EVar "body"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "exprSexp") (EVar "body2")) (EApp (EVar "exprSexp") (EVar "body"))) (EVar "None") (EApp (EVar "Some") (EListLit (EApp (EVar "rebuild") (EVar "body2"))))))))
(DTypeSig true "exprRuleFix" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "exprRuleFix" ((PVar "excl") (PVar "f") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "declBodyFix") (EVar "False")) (EVar "excl")) (EApp (EVar "rewriteExprBU") (EVar "f"))) (EVar "d")))
(DTypeSig true "noExcl" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "noExcl" (PWild) (EVar "False"))
(DTypeSig true "exprRuleFixTestDecls" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "exprRuleFixTestDecls" ((PVar "excl") (PVar "f") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "declBodyFix") (EVar "True")) (EVar "excl")) (EApp (EVar "rewriteExprBU") (EVar "f"))) (EVar "d")))
(DTypeSig false "collectHeads" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Expr"))))) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "collectHeads" ((PVar "pick") (PVar "e")) (EMatch (EApp (EVar "pick") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "hit") (PVar "rest"))) () (EBinOp "::" (EVar "hit") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "collectHeads") (EVar "pick"))) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "collectHeads") (EVar "pick"))) (EApp (EVar "childExprs") (EVar "e"))))))
(DTypeSig true "declHeadHits" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Expr"))))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "declHeadHits" ((PVar "pick") (PVar "d")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declBodyHeads") (EVar "pick"))) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "declBodyHeads" (TyFun (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Expr"))))) (TyFun (TyCon "DeclBody") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "declBodyHeads" ((PVar "pick") (PCon "DeclBody" PWild (PVar "body"))) (EApp (EApp (EVar "collectHeads") (EVar "pick")) (EVar "body")))
(DTypeSig true "notArgOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "notArgOf" ((PCon "EApp" (PVar "hd") (PVar "x"))) (EIf (EApp (EApp (EVar "isEVarNamed") (ELit (LString "not"))) (EVar "hd")) (EApp (EVar "Some") (EVar "x")) (EVar "None")))
(DFunDef false "notArgOf" (PWild) (EVar "None"))
(DTypeSig true "isTrueLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTrueLit" ((PVar "e")) (EApp (EApp (EVar "isEVarNamed") (ELit (LString "True"))) (EVar "e")))
(DTypeSig true "isFalseLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isFalseLit" ((PVar "e")) (EApp (EApp (EVar "isEVarNamed") (ELit (LString "False"))) (EVar "e")))
(DTypeSig true "isBoolLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBoolLit" ((PVar "e")) (EBinOp "||" (EApp (EVar "isTrueLit") (EVar "e")) (EApp (EVar "isFalseLit") (EVar "e"))))
(DTypeSig false "joinLocs" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "joinLocs" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))
(DFunDef false "joinLocs" (PWild PWild) (EVar "None"))
(DTypeSig true "tightSpan" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "tightSpan" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "tightSpan" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "joinLocs") (EApp (EVar "tightSpan") (EVar "f"))) (EApp (EVar "tightSpan") (EVar "x"))))
(DFunDef false "tightSpan" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "joinLocs") (EApp (EVar "tightSpan") (EVar "a"))) (EApp (EVar "tightSpan") (EVar "b"))))
(DFunDef false "tightSpan" ((POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "None"))
(DTypeSig true "exprLoc" (TyFun (TyCon "Ctx") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "exprLoc" ((PVar "ctx")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "ctx") "ctxOwn")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "ctx") "ctxSpan")) (EFieldAccess (EVar "ctx") "ctxDeclLoc"))))
(DTypeSig false "nodeSpan" (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "nodeSpan" ((PVar "ctx") (PVar "e")) (EMatch (EFieldAccess (EVar "ctx") "ctxOwn") (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Some") (EVar "l"))) (arm (PCon "None") () (EApp (EVar "tightSpan") (EVar "e")))))
(DTypeSig true "nodeLoc" (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "nodeLoc" ((PVar "ctx") (PVar "e")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "nodeSpan") (EVar "ctx")) (EVar "e"))) (EFieldAccess (EVar "ctx") "ctxSpan")))
(DTypeSig true "subNodeLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "subNodeLoc" ((PVar "fallback") (PVar "e")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "tightSpan") (EVar "e"))) (EVar "fallback")))
(DTypeSig true "bindingOf" (TyFun (TyCon "Expr") (TyCon "Binding")))
(DFunDef false "bindingOf" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" PWild) () (EVar "Closed")) (arm (PCon "ELit" PWild) () (EVar "Closed")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "Closed")) (arm (PCon "EApp" PWild PWild) () (EVar "Applied")) (arm (PCon "ETuple" PWild) () (EVar "Closed")) (arm (PCon "EListLit" PWild) () (EVar "Closed")) (arm (PCon "EArrayLit" PWild) () (EVar "Closed")) (arm (PCon "EStringInterp" PWild) () (EVar "Closed")) (arm (PCon "ESection" PWild) () (EVar "Closed")) (arm (PCon "EFieldAccess" PWild PWild PWild) () (EVar "Closed")) (arm PWild () (EVar "Open"))))
(DTypeSig true "replaceFix" (TyFun (TyCon "Applicability") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Binding") (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Fix")))))))))
(DFunDef false "replaceFix" ((PVar "applicability") (PVar "message") (PVar "span") (PVar "binding") (PVar "ctx") (PVar "text")) (EIf (EApp (EApp (EDictApp "elem") (ELit (LChar "\n"))) (EApp (EVar "stringToChars") (EVar "text"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (ELam ((PVar "loc")) (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "applicability")) (fa "fixEdits" (EListLit (EApp (EApp (EVar "FixEdit") (EVar "loc")) (EApp (EApp (EApp (EVar "parenIfNeeded") (EVar "binding")) (EFieldAccess (EVar "ctx") "ctxParent")) (EVar "text"))))) (fa "fixMessage" (EVar "message")))))) (EVar "span")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "replaceNodeFix" (TyFun (TyCon "Applicability") (TyFun (TyCon "String") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))))))
(DFunDef false "replaceNodeFix" ((PVar "applicability") (PVar "message") (PVar "ctx") (PVar "e") (PVar "rewritten")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceFix") (EVar "applicability")) (EVar "message")) (EApp (EApp (EVar "nodeSpan") (EVar "ctx")) (EVar "e"))) (EApp (EVar "bindingOf") (EVar "rewritten"))) (EVar "ctx")) (EApp (EVar "exprToString") (EVar "rewritten"))))
(DTypeSig true "isCtorName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorName" ((PVar "n")) (EBinOp "==" (EApp (EVar "spellingNs") (EVar "n")) (EVar "NsCtor")))
(DTypeSig true "isCtorRef" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isCtorRef" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EApp (EVar "isCtorName") (EVar "n"))) (arm PWild () (EVar "False"))))
(DTypeSig true "isIdentityArm" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "isIdentityArm" ((PVar "ctor") (PCon "PCon" (PVar "c") PWild (PList (PCon "PVar" (PVar "x") PWild PWild))) (PVar "body")) (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "ctor")) (EApp (EApp (EVar "isEVarNamed") (EVar "x")) (EVar "body"))))
(DFunDef false "isIdentityArm" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "movableDefault" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "movableDefault" ((PVar "facts") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ELit" PWild) () (EVar "True")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "||" (EApp (EVar "isCtorName") (EVar "n")) (EApp (EApp (EVar "strictLocal") (EVar "facts")) (EVar "e")))) (arm PWild () (EVar "False"))))
(DTypeSig false "strictLocal" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "strictLocal" ((PVar "facts") (PVar "e")) (EMatch (EApp (EVar "varSite") (EVar "e")) (arm (PCon "Some" (PVar "l")) () (EMatch (EApp (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "l")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "strictKind") (EFieldAccess (EVar "b") "binderKind"))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "strictKind" (TyFun (TyCon "BinderKind") (TyCon "Bool")))
(DFunDef false "strictKind" ((PCon "BParam")) (EVar "True"))
(DFunDef false "strictKind" ((PCon "BLet")) (EVar "True"))
(DFunDef false "strictKind" ((PCon "BLambda")) (EVar "True"))
(DFunDef false "strictKind" ((PCon "BMatchArm")) (EVar "True"))
(DFunDef false "strictKind" ((PCon "BDoBind")) (EVar "True"))
(DFunDef false "strictKind" (PWild) (EVar "False"))
(DTypeSig true "outerStart" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "outerStart" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "outerStart" (PWild) (EVar "None"))
(DTypeSig true "earlier" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "earlier" ((PVar "a") (PVar "b")) (EMatch (ETuple (EVar "a") (EVar "b")) (arm (PTuple (PCon "Loc" PWild (PVar "al") (PVar "ac") PWild PWild) (PCon "Loc" PWild (PVar "bl") (PVar "bc") PWild PWild)) () (EIf (EBinOp "||" (EBinOp "<" (EVar "al") (EVar "bl")) (EBinOp "&&" (EBinOp "==" (EVar "al") (EVar "bl")) (EBinOp "<=" (EVar "ac") (EVar "bc")))) (EVar "a") (EVar "b")))))
(DTypeSig true "oneLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneLine" ((PVar "t")) (EApp (EVar "unwords") (EApp (EVar "words") (EVar "t"))))
(DTypeSig true "calledName" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "calledName" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EVar "calledName") (EVar "f"))) (arm (PCon "EVar" (PVar "n")) () (EVar "n")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "varSite" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "varSite" ((PCon "ELoc" (PVar "l") (PVar "inner"))) (EMatch (EApp (EVar "varSite") (EVar "inner")) (arm (PCon "Some" (PVar "inner2")) () (EApp (EVar "Some") (EVar "inner2"))) (arm (PCon "None") () (EMatch (EVar "inner") (arm (PCon "EVar" PWild) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None"))))))
(DFunDef false "varSite" (PWild) (EVar "None"))
(DTypeSig false "wildBinds" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "wildBinds" ((PVar "idx") (PVar "facts") (PVar "name")) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "wildMayBind") (EVar "idx")) (EFieldAccess (EVar "facts") "ffLocalMods")) (EVar "name"))) (EApp (EVar "wildImports") (EApp (EVar "factScopes") (EVar "facts")))))
(DTypeSig false "wildMayBind" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "wildMayBind" ((PVar "idx") (PVar "localMods") (PVar "name") (PVar "path")) (EBlock (DoLet false false (PVar "modName") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "path"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EDictApp "elem") (EVar "modName")) (EVar "localMods")) (EApp (EVar "not") (EApp (EApp (EVar "stdlibKnowsModule") (EVar "idx")) (EVar "modName")))) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "stdlibSigIn") (EVar "idx")) (EVar "modName")) (EVar "name")))))))
(DTypeSig false "varName" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "varName" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EVar "n")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "usesPreludeName" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "usesPreludeName" ((PVar "idx") (PVar "facts") (PVar "hd")) (EMatch (EApp (EVar "varSite") (EVar "hd")) (arm (PCon "Some" (PVar "l")) () (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "l"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "wildBinds") (EVar "idx")) (EVar "facts")) (EApp (EVar "varName") (EVar "hd")))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "usesModuleName" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))))
(DFunDef false "usesModuleName" ((PVar "idx") (PVar "facts") (PVar "home") (PVar "hd")) (EMatch (EApp (EVar "varSite") (EVar "hd")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "l")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "home")) (EFieldAccess (EVar "facts") "ffLocalMods"))) (EMatch (EApp (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "l")) (arm (PCon "Some" (PVar "b")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BImport")) (EBinOp "==" (EFieldAccess (EVar "b") "binderFrom") (EListLit (EVar "home")))) (EBinOp "==" (EFieldAccess (EVar "b") "binderOrigin") (EApp (EVar "varName") (EVar "hd"))))) (arm (PCon "None") () (EBinOp "==" (EApp (EApp (EMethodRef "filter") (EApp (EApp (EApp (EVar "wildMayBind") (EVar "idx")) (EFieldAccess (EVar "facts") "ffLocalMods")) (EApp (EVar "varName") (EVar "hd")))) (EApp (EVar "wildImports") (EApp (EVar "factScopes") (EVar "facts")))) (EListLit (EListLit (EVar "home"))))))))))
(DTypeSig false "bindsName" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "bindsName" ((PVar "idx") (PVar "facts") (PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "bindersNamed") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "name")))) (EApp (EApp (EApp (EVar "wildBinds") (EVar "idx")) (EVar "facts")) (EVar "name"))))
(DTypeSig true "rebinds" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "rebinds" ((PVar "idx") (PVar "facts") (PVar "ctx") (PVar "name")) (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "ctx") "ctxInTest")) (EBinOp "==" (EFieldAccess (EVar "ctx") "ctxDeclName") (EVar "name"))) (EApp (EApp (EApp (EVar "bindsName") (EVar "idx")) (EVar "facts")) (EVar "name"))))
(DTypeSig true "sourceLine" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceLine" ((PVar "facts") (PVar "n")) (EApp (EApp (EVar "arrayGet") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "factLines") (EVar "facts"))))
(DTypeSig true "parenAt" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "parenAt" ((PVar "facts") (PVar "sl") (PVar "sc")) (EMatch (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "sl")) (arm (PCon "Some" (PVar "l")) () (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "sc")) (EBinOp "+" (EVar "sc") (ELit (LInt 1)))) (EVar "l")) (ELit (LString "(")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "parenSpan" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "parenSpan" ((PVar "facts") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "&&" (EApp (EApp (EApp (EVar "parenAt") (EVar "facts")) (EVar "sl")) (EVar "sc")) (EMatch (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "el")) (arm (PCon "Some" (PVar "l")) () (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "ec") (ELit (LInt 1)))) (EVar "ec")) (EVar "l")) (ELit (LString ")")))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig true "replaceSpan" (TyFun (TyCon "Binding") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "replaceSpan" ((PCon "Closed") (PCon "Some" (PVar "own")) PWild) (EApp (EVar "Some") (EVar "own")))
(DFunDef false "replaceSpan" (PWild PWild (PVar "tight")) (EVar "tight"))
(DTypeSig true "isNilPCon" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isNilPCon" ((PVar "name") (PCon "PCon" (PVar "n") PWild (PList))) (EBinOp "==" (EVar "n") (EVar "name")))
(DFunDef false "isNilPCon" (PWild PWild) (EVar "False"))
(DTypeSig true "matchToMapTransform" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyCon "Expr")))))))
(DFunDef false "matchToMapTransform" ((PVar "ctor") (PCon "PCon" (PVar "c") PWild (PList (PVar "binder"))) (PVar "body")) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EMatch (EApp (EVar "unwrapLoc") (EVar "body")) (arm (PCon "EApp" (PVar "hd") (PVar "inner")) () (EIf (EApp (EApp (EVar "isEVarNamed") (EVar "ctor")) (EVar "hd")) (EApp (EVar "Some") (ETuple (EVar "binder") (EVar "inner"))) (EVar "None"))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "matchToMapTransform" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "ctorVarPassthru" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "ctorVarPassthru" ((PVar "ctor") (PCon "PCon" (PVar "c") PWild (PList (PCon "PVar" (PVar "v") PWild PWild))) (PVar "body")) (EIf (EBinOp "==" (EVar "c") (EVar "ctor")) (EMatch (EApp (EVar "unwrapLoc") (EVar "body")) (arm (PCon "EApp" (PVar "hd") (PVar "arg")) () (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (EVar "ctor")) (EVar "hd")) (EApp (EApp (EVar "isEVarNamed") (EVar "v")) (EVar "arg")))) (arm PWild () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "ctorVarPassthru" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "matchToMapErrPassthru" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "matchToMapErrPassthru" ((PVar "p") (PVar "body")) (EApp (EApp (EApp (EVar "ctorVarPassthru") (ELit (LString "Err"))) (EVar "p")) (EVar "body")))
(DTypeSig true "matchScrutOf" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "matchScrutOf" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EMatch" (PVar "s") PWild) () (EVar "s")) (arm PWild () (EVar "e"))))
(DTypeSig true "codePortions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "codePortions" ((PList) PWild PWild) (EListLit))
(DFunDef false "codePortions" ((PCons (PVar "l") (PVar "rest")) (PList) (PVar "n")) (EBinOp "::" (EVar "l") (EApp (EApp (EApp (EVar "codePortions") (EVar "rest")) (EListLit)) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DFunDef false "codePortions" ((PCons (PVar "l") (PVar "rest")) (PCons (PVar "c") (PVar "cs")) (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "commentLine") (EVar "c")) (EVar "n")) (EApp (EApp (EApp (EVar "codePortions") (EBinOp "::" (EVar "l") (EVar "rest"))) (EVar "cs")) (EVar "n")) (EIf (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EVar "n")) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "commentCol") (EVar "c"))) (EVar "l")) (EApp (EApp (EApp (EVar "codePortions") (EVar "rest")) (EVar "cs")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EApp (EApp (EVar "codePortions") (EVar "rest")) (EBinOp "::" (EVar "c") (EVar "cs"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "commentBlocks" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CommentBlock")))))
(DFunDef false "commentBlocks" ((PList) PWild) (EListLit))
(DFunDef false "commentBlocks" ((PCons (PVar "c") (PVar "rest")) (PVar "codeLines")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "commentLine") (EVar "c"))) (DoLet false false (PVar "trailing") (EBinOp "/=" (EApp (EVar "trimWs") (EApp (EApp (EVar "codeLineAt") (EVar "codeLines")) (EVar "line"))) (ELit (LString "")))) (DoExpr (EIf (EVar "trailing") (EBlock (DoLet false false (PVar "block") (ERecordCreate "CommentBlock" ((fa "blockFirst" (EVar "line")) (fa "blockLast" (EVar "line")) (fa "blockTrailing" (EVar "True")) (fa "blockText" (EApp (EVar "commentText") (EVar "c")))))) (DoExpr (EBinOp "::" (EVar "block") (EApp (EApp (EVar "commentBlocks") (EVar "rest")) (EVar "codeLines"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "commentBlockExtend") (EVar "rest")) (EVar "codeLines")) (EVar "line")) (EApp (EVar "commentText") (EVar "c"))) (arm (PTuple (PVar "lastLine") (PVar "text") (PVar "rest2")) () (EBlock (DoLet false false (PVar "block") (ERecordCreate "CommentBlock" ((fa "blockFirst" (EVar "line")) (fa "blockLast" (EVar "lastLine")) (fa "blockTrailing" (EVar "False")) (fa "blockText" (EVar "text"))))) (DoExpr (EBinOp "::" (EVar "block") (EApp (EApp (EVar "commentBlocks") (EVar "rest2")) (EVar "codeLines")))))))))))
(DTypeSig false "commentBlockExtend" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyTuple (TyCon "Int") (TyCon "String") (TyApp (TyCon "List") (TyCon "Comment"))))))))
(DFunDef false "commentBlockExtend" ((PList) PWild (PVar "last") (PVar "text")) (ETuple (EVar "last") (EVar "text") (EListLit)))
(DFunDef false "commentBlockExtend" ((PCons (PVar "c") (PVar "rest")) (PVar "codeLines") (PVar "last") (PVar "text")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "commentLine") (EVar "c")) (EBinOp "+" (EVar "last") (ELit (LInt 1)))) (EBinOp "==" (EApp (EVar "trimWs") (EApp (EApp (EVar "codeLineAt") (EVar "codeLines")) (EBinOp "+" (EVar "last") (ELit (LInt 1))))) (ELit (LString "")))) (EApp (EApp (EApp (EApp (EVar "commentBlockExtend") (EVar "rest")) (EVar "codeLines")) (EBinOp "+" (EVar "last") (ELit (LInt 1)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "commentText") (EVar "c")))) (ELit (LString "")))) (EIf (EVar "otherwise") (ETuple (EVar "last") (EVar "text") (EBinOp "::" (EVar "c") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "proseComments" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyCon "ProseComments"))))
(DFunDef false "proseComments" ((PVar "srcLines") (PVar "comments")) (EBlock (DoLet false false (PTuple (PVar "blocks") (PVar "dashes")) (EApp (EApp (EVar "partition") (EVar "isBlockComment")) (EVar "comments"))) (DoExpr (ERecordCreate "ProseComments" ((fa "proseBlocks" (EVar "blocks")) (fa "proseLines" (EApp (EApp (EVar "filterList") (EApp (EVar "ownLine") (EVar "srcLines"))) (EVar "dashes"))))))))
(DTypeSig false "isBlockComment" (TyFun (TyCon "Comment") (TyCon "Bool")))
(DFunDef false "isBlockComment" ((PVar "c")) (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EApp (EVar "commentText") (EVar "c"))))
(DTypeSig false "ownLine" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Comment") (TyCon "Bool"))))
(DFunDef false "ownLine" ((PVar "srcLines") (PVar "c")) (EBlock (DoLet false false (PVar "i") (EBinOp "-" (EApp (EVar "commentLine") (EVar "c")) (ELit (LInt 1)))) (DoExpr (EBinOp "||" (EBinOp "==" (EApp (EVar "commentCol") (EVar "c")) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "srcLines")))) (EBinOp "==" (EApp (EVar "trim") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "commentCol") (EVar "c"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "srcLines")))) (ELit (LString ""))))))))
(DTypeSig true "codeLineAt" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "codeLineAt" ((PVar "codeLines") (PVar "line")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "line") (ELit (LInt 1))) (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "codeLines")))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "codeLines")) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "nameSetOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "nameSetOf" ((PVar "names")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "insertNames") (EVar "names")) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig true "matchSpan" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "matchSpan" ((PVar "facts") (PVar "ctx") (PCon "EMatch" PWild (PVar "arms"))) (EMatch (ETuple (EFieldAccess (EVar "ctx") "ctxOwn") (EApp (EVar "lastArmSpan") (EVar "arms"))) (arm (PTuple (PCon "Some" (PAs "own" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild))) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EIf (EApp (EApp (EApp (EVar "parenAt") (EVar "facts")) (EVar "sl")) (EVar "sc")) (EApp (EVar "Some") (EVar "own")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))) (arm PWild () (EVar "None"))))
(DFunDef false "matchSpan" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "lastArmSpan" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "lastArmSpan" ((PVar "arms")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "arms"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Arm" PWild PWild (PVar "body")) () (EApp (EVar "tightSpan") (EVar "body")))))))
(DTypeSig true "ruleNameResliceInLoop" (TyCon "String"))
(DFunDef false "ruleNameResliceInLoop" () (ELit (LString "rule-reslice-in-loop")))
(DTypeSig true "ruleNameListAsSet" (TyCon "String"))
(DFunDef false "ruleNameListAsSet" () (ELit (LString "rule-list-as-set")))
(DTypeSig true "ruleNameWalkerWildcard" (TyCon "String"))
(DFunDef false "ruleNameWalkerWildcard" () (ELit (LString "rule-walker-wildcard")))
(DTypeSig true "ruleNameThreadedInvariant" (TyCon "String"))
(DFunDef false "ruleNameThreadedInvariant" () (ELit (LString "rule-threaded-invariant")))
(DTypeSig true "ruleNamePassthroughArm" (TyCon "String"))
(DFunDef false "ruleNamePassthroughArm" () (ELit (LString "rule-passthrough-arm")))
(DTypeSig true "ruleNameCommentStaleBacktick" (TyCon "String"))
(DFunDef false "ruleNameCommentStaleBacktick" () (ELit (LString "rule-comment-stale-backtick")))
(DTypeSig true "ruleNameDoctestEqualsTrue" (TyCon "String"))
(DFunDef false "ruleNameDoctestEqualsTrue" () (ELit (LString "rule-doctest-equals-true")))
(DTypeSig true "ruleNameCommentHistory" (TyCon "String"))
(DFunDef false "ruleNameCommentHistory" () (ELit (LString "rule-comment-history")))
(DTypeSig true "ruleNameCommentRuling" (TyCon "String"))
(DFunDef false "ruleNameCommentRuling" () (ELit (LString "rule-comment-ruling")))
(DTypeSig true "ruleNameCommentTombstone" (TyCon "String"))
(DFunDef false "ruleNameCommentTombstone" () (ELit (LString "rule-comment-tombstone")))
(DTypeSig true "ruleNameCommentEmoji" (TyCon "String"))
(DFunDef false "ruleNameCommentEmoji" () (ELit (LString "rule-comment-emoji")))
(DTypeSig true "ruleNameCommentDraft" (TyCon "String"))
(DFunDef false "ruleNameCommentDraft" () (ELit (LString "rule-comment-draft")))
(DTypeSig true "ruleNameCommentDeictic" (TyCon "String"))
(DFunDef false "ruleNameCommentDeictic" () (ELit (LString "rule-comment-deictic")))
(DTypeSig true "ruleNameCommentDeadPath" (TyCon "String"))
(DFunDef false "ruleNameCommentDeadPath" () (ELit (LString "rule-comment-dead-path")))
(DTypeSig true "ruleNameCommentProvenanceId" (TyCon "String"))
(DFunDef false "ruleNameCommentProvenanceId" () (ELit (LString "rule-comment-provenance-id")))
(DTypeSig true "ruleNameCommentShout" (TyCon "String"))
(DFunDef false "ruleNameCommentShout" () (ELit (LString "rule-comment-shout")))
(DTypeSig true "indentWidth" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "indentWidth" ((PVar "l")) (EBinOp "-" (EApp (EVar "stringLength") (EVar "l")) (EApp (EVar "stringLength") (EApp (EVar "trimLeft") (EVar "l")))))
(DTypeSig true "isCodeText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCodeText" ((PVar "l")) (EApp (EVar "not") (EBinOp "||" (EBinOp "==" (EApp (EVar "trim") (EVar "l")) (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EApp (EVar "trim") (EVar "l"))))))
