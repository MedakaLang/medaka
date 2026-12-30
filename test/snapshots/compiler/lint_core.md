# META
source_lines=746
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_core.mdk — the lint framework's data types: `Finding`,
-- suppression `Directive`s, the per-file `FileFacts` cell set, the `Rule` and
-- `ProjectRule` records, the visitor `Ctx` and `Visitor` a walking rule
-- registers, and the `StdlibIndex` value with its pure accessors.
-- Leaf of the lint module family: it imports no rule, registry or runner module.

import frontend.ast.{Loc(..), Ty(..), Decl(..), Expr, Pat}
import frontend.ast_walk.{ExprKind}
import tools.lint_scope.{FileScopes}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..), Diag(..)}
import driver.diagnostic_value as DV
import support.util.{listLen, filterList, lookupAssoc, anyList}
export import support.memo.{Memo, memoGet, memoMap, memoNew, memoReady}
import tools.lint_index.{
  IndexRow(..),
  RowKind(..),
  Ns(..),
  ProjectIndex,
  Answer,
  rowSig,
  emptyProjectIndex,
  mkProjectIndexWith,
  mkProjectIndexRoots,
  mkProjectIndexDeps,
  indexFingerprint,
  recording,
  recordedAnswers,
  answersHold,
  stdlibRowsNamed,
  stdlibValueNames,
  stdlibHasValueModule,
  withLocalModStates,
  localModAsked,
  localModOfKey,
}
import tools.printer.{ppTy}
import frontend.exhaust.{Oracle}
import frontend.lexer.{Comment}

-- One lint hit: which rule produced it, the human message, its severity (the
-- CLI may promote this via `lintProgram`), and an optional source span.  `fix`
-- is derived on first demand (`findingFixOf`): inline suppression runs after
-- the rules, and a finding it drops never computes its fix.
public export data Finding = Finding {
  rule : String,
  message : String,
  severity : Severity,
  loc : Option Loc,
  fix : Memo (Option Fix),
}

-- How far a fix may be trusted.  `Safe` is applied by `--fix`, `Unsafe` only
-- by `--fix --unsafe-fixes`, `Suggest` is shown and never applied.
public export data Applicability = Safe | Unsafe | Suggest deriving (Eq)

-- One source edit: the text between the start and end of `feSpan` becomes
-- `feText`.  Columns are codepoint offsets within the line, as in every `Loc`.
public export data FixEdit = FixEdit { feSpan : Loc, feText : String }

-- A finding's rewrite as span edits.  The edits of one fix are applied
-- together or not at all.
public export data Fix = Fix {
  fixApplicability : Applicability,
  fixEdits : List FixEdit,
  fixMessage : String,
}

-- The applicability's lowercase name, as `--json` and `--list-rules` print it.
export
applicabilityText : Applicability -> String
applicabilityText Safe = "safe"
applicabilityText Unsafe = "unsafe"
applicabilityText Suggest = "suggest"

-- The `Diag` form of a fix, for `--json`.
export
fixToDiagFix : Fix -> DV.Fix
fixToDiagFix fx =
  DV.FixEdits
    (applicabilityText fx.fixApplicability)
    (map (e => (e.feSpan, e.feText)) fx.fixEdits)

-- The fix of a finding that has none.
export
noFix : Memo (Option Fix)
noFix = memoReady None

-- A fix computed only when something reads it.
export
fixLater : (Unit -> Option Fix) -> Memo (Option Fix)
fixLater = memoNew

export
findingFixOf : Finding -> Option Fix
findingFixOf f = memoGet f.fix

-- One comment block: consecutive full-line comments form a block; a trailing
-- comment (code before it on its line) is a block of its own.
public export data CommentBlock = CommentBlock {
  blockFirst : Int,
  blockLast : Int,
  blockTrailing : Bool,
  blockText : String,
}

-- The comments a reader meets as prose, each list in source order: every block
-- comment, and every `--` comment with nothing but blanks before it on its line.
public export data ProseComments = ProseComments {
  proseBlocks : List Comment,
  proseLines : List Comment,
}

-- What every rule may ask of the one file being linted, each derived at most
-- once per file and only if some active rule asks: the source text, its comment
-- side channel, the constructor `Oracle`, every top-level decl paired with its
-- start location (`ffDeclLocs`, `declLocList`), the suppression directives with a
-- next-line directive on a declaration widened to its lines (`ffDirectives`),
-- the per-clause duplicate-body keys
-- shared by the same-file rule and the cross-file occurrence list, and the scope
-- model (`tools/lint_scope.mdk`), built only for a rule whose metadata says
-- `NeedsScopes`.  `ffLines` is the source split into lines, built when a fix
-- first asks for the text of a line.  `ffLocalMods` names the modules of the file's
-- `import m.*` and `import list.{…}` that resolve to a file of the project rather than
-- the stdlib, filled by the IO
-- caller (`withLocalMods`), since a rule cannot touch the file system.
-- `ffCanonPath` is the file's canonical path, filled the same way (`withCanonPath`)
-- and empty when the caller did not look: the declaration index keys files by
-- canonical path, which a path typed with `..` or through a symlink is not.
-- `ffStdlibRel` is the path below the canonical stdlib directory when the file's
-- canonical path lies under it (`withStdlibRel`), else `None`.
-- `ffSiblingReads` is what the file's test sibling reads through it
-- (`withSiblingReads`).
-- The comment-reading rules share one pass over the comments against the source
-- split on `\n`: `ffCodeLines` is each line's code portion (`codePortions`),
-- `ffCommentBlocks` the comments grouped into blocks (`commentBlocks`), and
-- `ffProseComments` the comments a reader meets as prose (`proseComments`).
public export data FileFacts = FileFacts {
  ffSrc : String,
  ffComments : Memo (List Comment),
  ffCodeLines : Memo (Array String),
  ffCommentBlocks : Memo (List CommentBlock),
  ffProseComments : Memo ProseComments,
  ffOracle : Memo Oracle,
  ffDeclLocs : Memo (List (Decl, Option Loc)),
  ffDirectives : Memo (List Directive),
  ffDupClauses : Memo (List DupClause),
  ffScopes : Memo FileScopes,
  ffLines : Memo (Array String),
  ffLocalMods : List String,
  ffCanonPath : String,
  ffStdlibRel : Option String,
  ffSiblingReads : Memo SiblingReads,
}

-- What a file's test sibling (`foo_test.mdk` beside `foo.mdk`) reads through
-- it: the names it lists in `import foo.{…}`, or any name, when it imports the
-- file in a form that lists none.  A sibling sees the names its subject imports.
-- `SiblingAny` is the widest reading, not an absence, so this is no `Option`.
-- lint-disable-next-line rule-clone-type
public export data SiblingReads =
  | SiblingNames (List String)
  | SiblingAny
  deriving (Eq, Debug)

export
siblingMayRead : String -> SiblingReads -> Bool
siblingMayRead name (SiblingNames names) = elem name names
siblingMayRead _ SiblingAny = True

-- What a fix of a source has to know about the files around it, read by the IO
-- caller: the source's `import m.*` modules that are files of the project, and
-- what its test sibling reads.
public export data FixPlace = FixPlace {
  fpLocalMods : List String,
  fpSiblingReads : SiblingReads,
}

-- A source with no files around it.
export
noPlace : FixPlace
noPlace = FixPlace { fpLocalMods = [], fpSiblingReads = SiblingNames [] }

export
factComments : FileFacts -> List Comment
factComments ff = memoGet ff.ffComments

export
factCodeLines : FileFacts -> Array String
factCodeLines ff = memoGet ff.ffCodeLines

export
factCommentBlocks : FileFacts -> List CommentBlock
factCommentBlocks ff = memoGet ff.ffCommentBlocks

export
factProseComments : FileFacts -> ProseComments
factProseComments ff = memoGet ff.ffProseComments

export
factOracle : FileFacts -> Oracle
factOracle ff = memoGet ff.ffOracle

export
factDeclLocs : FileFacts -> List (Decl, Option Loc)
factDeclLocs ff = memoGet ff.ffDeclLocs

export
factDupClauses : FileFacts -> List DupClause
factDupClauses ff = memoGet ff.ffDupClauses

export
factScopes : FileFacts -> FileScopes
factScopes ff = memoGet ff.ffScopes

export
factLines : FileFacts -> Array String
factLines ff = memoGet ff.ffLines

-- What kind of defect a rule reports, for the rules page and `--list-rules`.
public export data Category =
  | Correctness
  | Suspicious
  | Perf
  | Complexity
  | Style

-- Whether a rule is meaningful in any Medaka program (`Universal`) or enforces
-- this repository's own conventions or compiler-private code (`Internal`).
public export data Scope = Universal | Internal deriving (Eq)

-- How the repository enforces a rule: zero findings (`Gated`) or a per-file
-- count that may only fall (`Baselined`).
public export data Ratchet = Gated | Baselined deriving (Eq)

-- The most a rule's fixes may be trusted: `Fixable` is `Safe`, and a rule
-- whose fixes `--fix` leaves alone is `FixableUnsafe` or `SuggestOnly`.
-- A whole-declaration fixer is trusted as far as its rule is.
public export data Fixability =
  | Fixable
  | FixableUnsafe
  | SuggestOnly
  | NotFixable

-- The applicability ceiling of a fixability, `None` for a rule with no fix.
export
maxApplicability : Fixability -> Option Applicability
maxApplicability Fixable = Some Safe
maxApplicability FixableUnsafe = Some Unsafe
maxApplicability SuggestOnly = Some Suggest
maxApplicability NotFixable = None

-- The lower of two trusts: a fix is applied no further than its rule's ceiling.
export
clampApplicability : Applicability -> Applicability -> Applicability
clampApplicability Suggest _ = Suggest
clampApplicability _ Suggest = Suggest
clampApplicability Unsafe _ = Unsafe
clampApplicability _ Unsafe = Unsafe
clampApplicability Safe Safe = Safe

-- An input a rule's `check` reads beyond the file itself; the runner builds
-- only what some active rule needs.  `NeedsStdlibIndex` is the stdlib's index
-- rows; `NeedsProjectIndex` is the project's rows as well as the stdlib's.  A
-- rule that does not declare an index need is handed the empty index.
public export data Need =
  | NeedsStdlibIndex
  | NeedsProjectIndex
  | NeedsWildIndex
  | NeedsScopes

-- Everything the CLI, the rules page and the runner know about a rule besides
-- its `check`.  `doc` states what the rule flags, why, and a before -> after
-- example; `summary` is its first line.
public export data RuleMeta = RuleMeta {
  name : String,
  summary : String,
  doc : String,
  category : Category,
  scope : Scope,
  ratchet : Ratchet,
  defaultSeverity : Severity,
  fixability : Fixability,
  needs : List Need,
}

export
ruleMetaName : RuleMeta -> String
ruleMetaName m = m.name

-- Whether the rule reads stdlib rows: it declares either index need, since the
-- project index carries the stdlib's rows too.
export
needsStdlibIndex : RuleMeta -> Bool
needsStdlibIndex m = anyList isStdlibIndexNeed m.needs

export
needsProjectIndex : RuleMeta -> Bool
needsProjectIndex m = anyList isProjectIndexNeed m.needs

-- Whether the runner hands the rule the real index rather than the empty one.
export
readsIndex : RuleMeta -> Bool
readsIndex m = anyList isAnyIndexNeed m.needs

export
needsScopes : RuleMeta -> Bool
needsScopes m = anyList isScopesNeed m.needs

isStdlibIndexNeed : Need -> Bool
isStdlibIndexNeed NeedsStdlibIndex = True
isStdlibIndexNeed NeedsProjectIndex = True
isStdlibIndexNeed NeedsWildIndex = False
isStdlibIndexNeed NeedsScopes = False

isProjectIndexNeed : Need -> Bool
isProjectIndexNeed NeedsProjectIndex = True
isProjectIndexNeed NeedsStdlibIndex = False
isProjectIndexNeed NeedsWildIndex = False
isProjectIndexNeed NeedsScopes = False

isAnyIndexNeed : Need -> Bool
isAnyIndexNeed NeedsScopes = False
isAnyIndexNeed NeedsStdlibIndex = True
isAnyIndexNeed NeedsProjectIndex = True
isAnyIndexNeed NeedsWildIndex = True

-- A rule whose name guards read the index only to resolve an `import m.*`.
export
needsWildIndex : RuleMeta -> Bool
needsWildIndex m = anyList isWildIndexNeed m.needs

isWildIndexNeed : Need -> Bool
isWildIndexNeed NeedsWildIndex = True
isWildIndexNeed NeedsStdlibIndex = False
isWildIndexNeed NeedsProjectIndex = False
isWildIndexNeed NeedsScopes = False

isScopesNeed : Need -> Bool
isScopesNeed NeedsScopes = True
isScopesNeed NeedsStdlibIndex = False
isScopesNeed NeedsProjectIndex = False
isScopesNeed NeedsWildIndex = False

-- Where a visited node sits.  `ctxDeclName` and `ctxParams` name the body's
-- owner (a clause's function, an `impl` or interface-default method, a
-- let-group binding, a test's or prop's description) and its parameter
-- patterns, so a call to the enclosing function is recognisable; a test or prop
-- has none.  `ctxInTest` is True inside a `test` or `prop` body.  `ctxParent`
-- is the kind of the nearest enclosing expression other than an `ELoc`, `None`
-- at a body's root and for a declaration.  `ctxSpan` is the span of the
-- nearest enclosing `ELoc`, else the declaration's start line.  `ctxOwn` is the
-- span of the outermost of the `ELoc`s that directly wrap the node, which takes
-- in the brackets of a parenthesised node; `None` for a node no `ELoc` wraps (an
-- application or operator expression the parser leaves bare).  `ctxDeclLoc` is
-- always the declaration's start line, where a finding about the whole
-- declaration points; a finding about an expression points at the expression, and
-- a directive on the declaration's start line still silences it (`DScopeSpan`).
-- `ctxBinding` is the name and site of the nearest `let` or `where` binding
-- whose clause the node sits in, `None` outside every one; a node in the body
-- a `let` scopes is not in its bindings.
public export data Ctx = Ctx {
  ctxDeclName : String,
  ctxParams : List Pat,
  ctxInTest : Bool,
  ctxParent : Option ExprKind,
  ctxSpan : Option Loc,
  ctxOwn : Option Loc,
  ctxDeclLoc : Option Loc,
  ctxBinding : Option (String, Loc),
}

-- One callback a walking rule registers: on every expression node whose kind is
-- listed (an `ELoc` is never visited; its span becomes the `Ctx` span beneath
-- it), on every expression node whatever its kind (`OnAnyExpr`, for a rule
-- whose detector inspects raw nodes of any shape), or on every top-level
-- declaration, in source order.
public export data Visitor =
  | OnExpr (List ExprKind) (Ctx -> Expr -> List Finding)
  | OnAnyExpr (Ctx -> Expr -> List Finding)
  | OnDecl (Ctx -> Decl -> List Finding)

-- How a rule inspects a file.  `WholeFile` is the whole pass for the rule: the
-- STDLIB INDEX (`StdlibIndex`, below — every exported stdlib name with its
-- declared signature, so a rule can ask what the stdlib actually provides
-- instead of consulting a curated list; it is a plain value, so the pass stays
-- PURE even though building the index needs `<IO>`) + the target file PATH (so
-- a rule may scope itself, e.g. skip stdlib-owned files) + Positions (for
-- per-decl source locations) + raw decls → hits.  `Visits` takes the same
-- inputs once per file and returns the rule's visitors, which the runner's one
-- walk over the file drives; any per-file state the visitors need is computed
-- there.  The two constructors are two kinds of pass, not failure and success.
-- lint-disable-next-line rule-clone-type
public export data RuleCheck =
  | WholeFile (StdlibIndex -> String -> FileFacts -> Positions -> List Decl -> List Finding)
  | Visits (StdlibIndex -> String -> FileFacts -> Positions -> List Decl -> List Visitor)

-- What one project rule keeps of one file.  The type is closed on purpose: the
-- shard codec (`tools/lint_cache.mdk`) matches it with no wildcard arm, so a new
-- summary kind makes the encoder warn non-exhaustive and fail on the first
-- store; the decoder is not checked, so a missing decode arm makes every shard
-- holding that summary a miss.  `lint_test.mdk` round-trips every kind.
public export data Summary =
  | DupOccs (List (Int, String, String))
  | TwinFuns String (List TwinFun)
  deriving (Eq, Debug)

-- One top-level function as `tools/lint_twin.mdk` compares it: `tfShape` is its
-- clauses with each local name replaced by a number and each function it names by a
-- blank, `tfLocals` the local names and `tfCalls` the functions, both in the order
-- the shape meets them.  `tfTypes` is the declared type of a function whose twins have
-- to have the same one, else empty.  `tfPlain` says that every body is data or a text with names put in, which two functions may share by
-- chance.  A `TwinFuns` summary holds them with the file's canonical path.
public export data TwinFun = TwinFun {
  tfName : String,
  tfLine : Int,
  tfShape : String,
  tfTypes : String,
  tfLocals : String,
  tfCalls : List TwinCall,
  tfPlain : Bool,
  tfExported : Bool,
} deriving (Eq, Debug)

-- A function a body names: one of its own file, or an import's module and name.
public export data TwinCall =
  | CallsOwn String
  | CallsImport String String
  deriving (Eq, Debug)

-- A registered PROJECT rule: a relation between files, such as a body repeated
-- in two of them.  `prSummarize` turns one file into a `Summary`, a pure
-- function of that file, which is what a shard stores.  `prEvaluate` relates
-- every file's summary of this rule (`(path, summary)`, file order) and
-- returns the findings, each stamped with its own file in `loc`.  Evaluation
-- runs on every run over cached and fresh summaries alike, so a finding that
-- names file A because of file B is never cached under A.
-- Adding a project rule = one `Summary` constructor with its codec arms, one
-- rule module, one `allProjectRules` entry.
public export data ProjectRule = ProjectRule {
  meta : RuleMeta,
  name : String,
  descr : String,
  severity : Severity,
  enabled : Bool,
  prSummarize : String -> FileFacts -> Positions -> List Decl -> Summary,
  prEvaluate : ProjectIndex -> List (String, Summary) -> List Finding,
}

-- A registered rule.  `check` says how it inspects a file.  `fix`, when
-- `Some f`, is a per-decl autofixer: given the syntactic constructor `Oracle`
-- (built once from the whole target file's decls — used by the irrefutability
-- logic to recognise single-constructor patterns) and a single decl, it returns
-- `Some replacementDecls` if the rule can safely rewrite that decl, else
-- `None`.  `None` = the rule is not auto-fixable.
-- `name`/`descr`/`severity`/`enabled`/`fix` are derived from `meta` by `mkRule`;
-- `enabled`/`severity` are the defaults the CLI may override before running.
public export data Rule = Rule {
  meta : RuleMeta,
  name : String,
  descr : String,
  severity : Severity,
  enabled : Bool,
  check : RuleCheck,
  fix : Option (Oracle -> Decl -> Option (List Decl)),
}

-- The constructors of a `Rule`: the record's plain fields are read off the
-- metadata so the two cannot disagree.  A rule whose `fixability` is
-- `SuggestOnly` or `NotFixable` carries no fixer whatever `fix` says.
export
mkRule : RuleMeta ->
  (StdlibIndex -> String -> FileFacts -> Positions -> List Decl -> List Finding) ->
  Option (Oracle -> Decl -> Option (List Decl)) ->
  Rule
mkRule m check fix = ruleOf m (WholeFile check) fix

export
mkVisitorRule : RuleMeta ->
  (StdlibIndex -> String -> FileFacts -> Positions -> List Decl -> List Visitor) ->
  Option (Oracle -> Decl -> Option (List Decl)) ->
  Rule
mkVisitorRule m visits fix = ruleOf m (Visits visits) fix

ruleOf : RuleMeta ->
  RuleCheck ->
  Option (Oracle -> Decl -> Option (List Decl)) ->
  Rule
ruleOf m check fix = Rule {
  meta = m,
  name = m.name,
  descr = m.summary,
  severity = m.defaultSeverity,
  enabled = True,
  check = check,
  fix = match m.fixability
    Fixable => fix
    FixableUnsafe => fix
    SuggestOnly => None
    NotFixable => None,
}

export
mkProjectRule : RuleMeta ->
  (String -> FileFacts -> Positions -> List Decl -> Summary) ->
  (ProjectIndex -> List (String, Summary) -> List Finding) ->
  ProjectRule
mkProjectRule m summarize evaluate = ProjectRule {
  meta = m,
  name = m.name,
  descr = m.summary,
  severity = m.defaultSeverity,
  enabled = True,
  prSummarize = summarize,
  prEvaluate = evaluate,
}

-- ── the stdlib reference index ────────────────────────────────────────────────
-- A name → DECLARED-SIGNATURE map for every exported stdlib binding, built by
-- PARSING `<MEDAKA_ROOT>/stdlib/*.mdk` and reading each exported `DTypeSig`.
-- It is the reference a style rule consults instead of a hand-curated name
-- list: the stdlib is the source of truth, so the index cannot drift from it.
--
-- Signatures come from the SOURCE, never from the typechecker's `ppScheme`:
-- lint runs on the RAW pre-desugar AST with no type environment at all (there
-- is no inferred scheme to read), and what a hand-rolled user binding has to be
-- compared against is what the stdlib author WROTE.
--
-- A stdlib name is not unique, so the index maps a name to a LIST of
-- (module, type), never to one type.  Measured on this tree: 55 of the 396
-- exported names are declared in more than one stdlib module, and `reverse` is
-- declared in THREE — `array.reverse : Array a -> Array a`,
-- `list.reverse : List a -> List a`, `string.reverse : String -> String`.
-- A flat `HashMap String Ty` silently keeps whichever file `listDir` yielded
-- last: `reverse` then reads back as `String -> String`, and every List-shaped
-- question about it gets a String-shaped answer with no error anywhere.  That
-- is the bare-name-keyed-table failure mode AGENTS.md's [T-GLOBAL-TABLE] names,
-- and it is invisible to any check that only asks whether a name is PRESENT —
-- this index was written flat first and the flat version passed exactly that
-- test while answering `reverse` wrong.  Consumers must therefore say WHICH
-- module they mean (`stdlibSigIn`) or handle every candidate
-- (`stdlibEntriesOf`); there is deliberately no "the signature of X" accessor,
-- because for 55 names there is no such thing.  `stdlibAmbiguousNames` is that
-- set, derived — never a list written down here.
--
-- A rule's `check` is PURE and reading the stdlib needs `<IO>`, so the index is
-- never built inside a rule.  Each IO entry point builds it ONCE and passes it
-- down through `lintProgram` as `check`'s first argument.
--
-- DEGRADATION.  Every failure mode — `MEDAKA_ROOT` unset and the exe-relative
-- fallback wrong, no `stdlib/` directory, an unreadable or unparseable member —
-- yields an EMPTY index (or one missing that member), never a crash and never a
-- wrong entry.  A degraded run costs findings it could have made, never
-- findings it should not have made.
--
-- POSITIONAL, not a named-field record, and read ONLY through the helpers
-- below.
public export data StdlibIndex = StdlibIndex ProjectIndex

-- The degraded index.  Also what a caller passes when it deliberately wants no
-- stdlib knowledge: `medaka_cli.mdk`'s `runLintCmd` and `mcp.mdk`'s
-- `runLintTool` both pass this when `indexForRun` says the active
-- `--only`/`--disable` set never reads it, and what the runner hands a rule
-- that declares no index need.  `runLintCmd` additionally forces the real
-- index whenever `--cache` is active, regardless of the flags — a cache entry
-- outlives this process's flag choices, so it must never be populated from a
-- degraded index.
export
emptyStdlibIndex : StdlibIndex
emptyStdlibIndex = StdlibIndex emptyProjectIndex

-- The index over rows: the stdlib's, then the project's (empty when no active
-- rule reads project rows), each scope with the digest of its files' row digests.
export
mkStdlibIndex : String ->
  String ->
  List IndexRow ->
  List IndexRow ->
  StdlibIndex
mkStdlibIndex stdDigest projDigest stdlibRows projectRows =
  StdlibIndex (mkProjectIndexWith stdDigest projDigest stdlibRows projectRows)

-- The same over the project rows of each root, given as (canonical root, its
-- files' row digests, their rows) (`lint_index.mkProjectIndexRoots`).
export
mkStdlibIndexRoots : String ->
  List IndexRow ->
  List (String, List String, List IndexRow) ->
  StdlibIndex
mkStdlibIndexRoots stdDigest stdlibRows roots =
  StdlibIndex (mkProjectIndexRoots stdDigest stdlibRows roots)

-- The same with the projects the roots depend on
-- (`lint_index.mkProjectIndexDeps`).
export
mkStdlibIndexDeps : String ->
  List IndexRow ->
  List (String, List String, List IndexRow) ->
  List (String, List String, List IndexRow) ->
  List (String, List (String, String)) ->
  StdlibIndex
mkStdlibIndexDeps stdDigest stdlibRows roots depRoots deps =
  StdlibIndex (mkProjectIndexDeps stdDigest stdlibRows roots depRoots deps)

-- What a cached finding that read the index depends on (see
-- `lint_index.indexFingerprint`).
export
stdlibIndexFingerprint : StdlibIndex -> String
stdlibIndexFingerprint (StdlibIndex ix) = indexFingerprint ix

-- The row index behind the handle, for a rule that declares `NeedsProjectIndex`.
-- It records what it is asked exactly as the handle does.
export
projectIndexOf : StdlibIndex -> ProjectIndex
projectIndexOf (StdlibIndex ix) = ix

-- The same index with an empty log of what it is asked, for one file's rules
-- under `--cache` (`lint_index.recording`).
export
recordingStdlibIndex : StdlibIndex -> StdlibIndex
recordingStdlibIndex (StdlibIndex ix) = StdlibIndex (recording ix)

-- The same index told which of one file's wildcard-imported modules are files
-- of the project.
export
withStdlibLocalMods : List (String, Bool) -> StdlibIndex -> StdlibIndex
withStdlibLocalMods states (StdlibIndex ix) =
  StdlibIndex (withLocalModStates states ix)

-- Whether a wildcard-imported module is a file of the project; a recording
-- index logs the answer.
export
stdlibLocalModAsked : StdlibIndex -> String -> Bool
stdlibLocalModAsked (StdlibIndex ix) modId = localModAsked ix modId

-- The module a recorded question asks the project file's existence of, if it is
-- such a question.
export
localModOfQuestion : String -> Option String
localModOfQuestion = localModOfKey

-- What the rules handed a recording index asked, with the digest of each
-- answer.
export
stdlibRecorded : StdlibIndex -> List Answer
stdlibRecorded (StdlibIndex ix) = recordedAnswers ix

-- Whether this index answers every recorded question as it was answered then.
export
stdlibAnswersHold : StdlibIndex -> List Answer -> Bool
stdlibAnswersHold (StdlibIndex ix) recorded = answersHold ix recorded

-- Every stdlib module declaring `name`, with the type each one declares, in
-- stdlib-file order.  `[]` = not a stdlib export (or the index is degraded);
-- more than one element = the name is ambiguous and the CALLER must decide.
-- The types are decoded here, on the lookup, not when the index was built.
export
stdlibEntriesOf : StdlibIndex -> String -> List (String, Ty)
stdlibEntriesOf (StdlibIndex ix) name =
  flatMap exportedSigEntry (stdlibRowsNamed ix NsValue name)

exportedSigEntry : IndexRow -> List (String, Ty)
exportedSigEntry r =
  if r.ixrKind == RkValue && r.ixrExported then match rowSig r
    Some t => [(r.ixrModule, t)]
    None => []
  else
    []

-- The type `<module>.<name>` declares, e.g. `stdlibSigIn idx "list" "reverse"`
-- = `List a -> List a`.  The unambiguous accessor: it names the module, so it
-- cannot be answered by a same-named binding somewhere else in the stdlib.
export
stdlibSigIn : StdlibIndex -> String -> String -> Option Ty
stdlibSigIn idx modName name = lookupAssoc modName (stdlibEntriesOf idx name)

-- …rendered.  `printer.ppTy` is the precedence type printer, so `list.reverse`
-- reads back as exactly the `List a -> List a` its source declares.
export
stdlibSigTextIn : StdlibIndex -> String -> String -> Option String
stdlibSigTextIn idx modName name = map ppTy (stdlibSigIn idx modName name)

-- Every name the index knows, sorted.
export
stdlibIndexNames : StdlibIndex -> List String
stdlibIndexNames (StdlibIndex ix) = stdlibValueNames ix

-- Whether the index read `modName` (a dotted path, `crypto.hmac`) at all.  A
-- module it did not read exports nothing the index can vouch for.
export
stdlibKnowsModule : StdlibIndex -> String -> Bool
stdlibKnowsModule (StdlibIndex ix) modName = stdlibHasValueModule ix modName

-- The names declared by more than one stdlib module, sorted.  Exported because
-- it is the set every consumer has to have an answer for — a rule that treats a
-- stdlib name as having one signature is wrong for exactly these.
export
stdlibAmbiguousNames : StdlibIndex -> List String
stdlibAmbiguousNames idx =
  filterList (n => listLen (stdlibEntriesOf idx n) > 1) (stdlibIndexNames idx)

-- THE one IO entry point.  Call it ONCE per process and thread the result: it
-- parses the whole stdlib, which is cheap once and wasteful per file. Callers
-- gate this behind `stdlibIndexNeeded` first — when no active rule reads the
-- index, `emptyStdlibIndex` costs nothing and every rule's `check` behaves
-- identically (see `emptyStdlibIndex`'s own doc).
public export data StdlibIndexError = StdlibIndexError {
  path : String,
  source : String,
  diagnostic : Diag,
}

-- `public export` because `medaka lint --cache` stores a file's directives, so
-- tools/lint_cache.mdk needs the constructors.
-- `DScopeSpan a b` covers lines `a` to `b`: a next-line directive on a
-- declaration's first line covers the whole declaration, so it reaches a finding
-- located at an expression inside it.
-- lint-disable-next-line rule-clone-type
public export data DirScope =
  | DScopeLine Int
  | DScopeSpan Int Int
  | DScopeFile
  deriving (Eq, Debug)

-- one parsed directive: the line it is written on, which source lines it covers
-- and which rule ids it names (empty list = all rules).
public export data Directive =
  Directive Int DirScope (List String)
  deriving (Eq, Debug)

-- One clause of a top-level function as the duplicate-body rules read it: the text
-- two equal clauses share (`lint_dup.clauseKey`), its size in nodes, and whether
-- its body is data.
--
-- The clauses of one function are judged twice.  Alone, each clause that is large
-- enough can match a clause of another file.  Together, their sizes are added and
-- their keys joined in order, so a function of many small clauses is found when
-- every clause matches.  Neither covers the other: two functions that share some
-- clauses have unequal joined keys.  A function of one clause is judged once.
public export data DupClause = DupClause {
  dcName : String,
  dcLine : Int,
  dcKey : String,
  dcCost : Int,
  dcPure : Bool,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "Decl" true) (mem "Expr" false) (mem "Pat" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "ExprKind" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "FileScopes" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true) (mem "Diag" true))))
(DUse false (UseAlias ("driver" "diagnostic_value") "DV"))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "filterList" false) (mem "lookupAssoc" false) (mem "anyList" false))))
(DUse true (UseGroup ("support" "memo") ((mem "Memo" false) (mem "memoGet" false) (mem "memoMap" false) (mem "memoNew" false) (mem "memoReady" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "IndexRow" true) (mem "RowKind" true) (mem "Ns" true) (mem "ProjectIndex" false) (mem "Answer" false) (mem "rowSig" false) (mem "emptyProjectIndex" false) (mem "mkProjectIndexWith" false) (mem "mkProjectIndexRoots" false) (mem "mkProjectIndexDeps" false) (mem "indexFingerprint" false) (mem "recording" false) (mem "recordedAnswers" false) (mem "answersHold" false) (mem "stdlibRowsNamed" false) (mem "stdlibValueNames" false) (mem "stdlibHasValueModule" false) (mem "withLocalModStates" false) (mem "localModAsked" false) (mem "localModOfKey" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "ppTy" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false))))
(DData Public "Finding" () ((variant "Finding" (ConNamed (field "rule" (TyCon "String")) (field "message" (TyCon "String")) (field "severity" (TyCon "Severity")) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "fix" (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))))))) ())
(DData Public "Applicability" () ((variant "Safe" (ConPos)) (variant "Unsafe" (ConPos)) (variant "Suggest" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Applicability")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Safe") (PCon "Safe")) () (EVar "True")) (arm (PTuple (PCon "Unsafe") (PCon "Unsafe")) () (EVar "True")) (arm (PTuple (PCon "Suggest") (PCon "Suggest")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "FixEdit" () ((variant "FixEdit" (ConNamed (field "feSpan" (TyCon "Loc")) (field "feText" (TyCon "String"))))) ())
(DData Public "Fix" () ((variant "Fix" (ConNamed (field "fixApplicability" (TyCon "Applicability")) (field "fixEdits" (TyApp (TyCon "List") (TyCon "FixEdit"))) (field "fixMessage" (TyCon "String"))))) ())
(DTypeSig true "applicabilityText" (TyFun (TyCon "Applicability") (TyCon "String")))
(DFunDef false "applicabilityText" ((PCon "Safe")) (ELit (LString "safe")))
(DFunDef false "applicabilityText" ((PCon "Unsafe")) (ELit (LString "unsafe")))
(DFunDef false "applicabilityText" ((PCon "Suggest")) (ELit (LString "suggest")))
(DTypeSig true "fixToDiagFix" (TyFun (TyCon "Fix") (TyCon "DV.Fix")))
(DFunDef false "fixToDiagFix" ((PVar "fx")) (EApp (EApp (EVar "DV.FixEdits") (EApp (EVar "applicabilityText") (EFieldAccess (EVar "fx") "fixApplicability"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "feSpan") (EFieldAccess (EVar "e") "feText")))) (EFieldAccess (EVar "fx") "fixEdits"))))
(DTypeSig true "noFix" (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))))
(DFunDef false "noFix" () (EApp (EVar "memoReady") (EVar "None")))
(DTypeSig true "fixLater" (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "fixLater" () (EVar "memoNew"))
(DTypeSig true "findingFixOf" (TyFun (TyCon "Finding") (TyApp (TyCon "Option") (TyCon "Fix"))))
(DFunDef false "findingFixOf" ((PVar "f")) (EApp (EVar "memoGet") (EFieldAccess (EVar "f") "fix")))
(DData Public "CommentBlock" () ((variant "CommentBlock" (ConNamed (field "blockFirst" (TyCon "Int")) (field "blockLast" (TyCon "Int")) (field "blockTrailing" (TyCon "Bool")) (field "blockText" (TyCon "String"))))) ())
(DData Public "ProseComments" () ((variant "ProseComments" (ConNamed (field "proseBlocks" (TyApp (TyCon "List") (TyCon "Comment"))) (field "proseLines" (TyApp (TyCon "List") (TyCon "Comment")))))) ())
(DData Public "FileFacts" () ((variant "FileFacts" (ConNamed (field "ffSrc" (TyCon "String")) (field "ffComments" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "Comment")))) (field "ffCodeLines" (TyApp (TyCon "Memo") (TyApp (TyCon "Array") (TyCon "String")))) (field "ffCommentBlocks" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "CommentBlock")))) (field "ffProseComments" (TyApp (TyCon "Memo") (TyCon "ProseComments"))) (field "ffOracle" (TyApp (TyCon "Memo") (TyCon "Oracle"))) (field "ffDeclLocs" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "ffDirectives" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "Directive")))) (field "ffDupClauses" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "DupClause")))) (field "ffScopes" (TyApp (TyCon "Memo") (TyCon "FileScopes"))) (field "ffLines" (TyApp (TyCon "Memo") (TyApp (TyCon "Array") (TyCon "String")))) (field "ffLocalMods" (TyApp (TyCon "List") (TyCon "String"))) (field "ffCanonPath" (TyCon "String")) (field "ffStdlibRel" (TyApp (TyCon "Option") (TyCon "String"))) (field "ffSiblingReads" (TyApp (TyCon "Memo") (TyCon "SiblingReads")))))) ())
(DData Public "SiblingReads" () ((variant "SiblingNames" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "SiblingAny" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SiblingReads")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SiblingNames" (PVar "$der$a0")) (PCon "SiblingNames" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SiblingAny") (PCon "SiblingAny")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SiblingReads")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SiblingNames" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SiblingNames ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SiblingAny") () (ELit (LString "SiblingAny")))))))
(DTypeSig true "siblingMayRead" (TyFun (TyCon "String") (TyFun (TyCon "SiblingReads") (TyCon "Bool"))))
(DFunDef false "siblingMayRead" ((PVar "name") (PCon "SiblingNames" (PVar "names"))) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "names")))
(DFunDef false "siblingMayRead" (PWild (PCon "SiblingAny")) (EVar "True"))
(DData Public "FixPlace" () ((variant "FixPlace" (ConNamed (field "fpLocalMods" (TyApp (TyCon "List") (TyCon "String"))) (field "fpSiblingReads" (TyCon "SiblingReads"))))) ())
(DTypeSig true "noPlace" (TyCon "FixPlace"))
(DFunDef false "noPlace" () (ERecordCreate "FixPlace" ((fa "fpLocalMods" (EListLit)) (fa "fpSiblingReads" (EApp (EVar "SiblingNames") (EListLit))))))
(DTypeSig true "factComments" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "Comment"))))
(DFunDef false "factComments" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffComments")))
(DTypeSig true "factCodeLines" (TyFun (TyCon "FileFacts") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "factCodeLines" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffCodeLines")))
(DTypeSig true "factCommentBlocks" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "CommentBlock"))))
(DFunDef false "factCommentBlocks" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffCommentBlocks")))
(DTypeSig true "factProseComments" (TyFun (TyCon "FileFacts") (TyCon "ProseComments")))
(DFunDef false "factProseComments" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffProseComments")))
(DTypeSig true "factOracle" (TyFun (TyCon "FileFacts") (TyCon "Oracle")))
(DFunDef false "factOracle" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffOracle")))
(DTypeSig true "factDeclLocs" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "factDeclLocs" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffDeclLocs")))
(DTypeSig true "factDupClauses" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "DupClause"))))
(DFunDef false "factDupClauses" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffDupClauses")))
(DTypeSig true "factScopes" (TyFun (TyCon "FileFacts") (TyCon "FileScopes")))
(DFunDef false "factScopes" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffScopes")))
(DTypeSig true "factLines" (TyFun (TyCon "FileFacts") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "factLines" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffLines")))
(DData Public "Category" () ((variant "Correctness" (ConPos)) (variant "Suspicious" (ConPos)) (variant "Perf" (ConPos)) (variant "Complexity" (ConPos)) (variant "Style" (ConPos))) ())
(DData Public "Scope" () ((variant "Universal" (ConPos)) (variant "Internal" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Scope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Universal") (PCon "Universal")) () (EVar "True")) (arm (PTuple (PCon "Internal") (PCon "Internal")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Ratchet" () ((variant "Gated" (ConPos)) (variant "Baselined" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Ratchet")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Gated") (PCon "Gated")) () (EVar "True")) (arm (PTuple (PCon "Baselined") (PCon "Baselined")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Fixability" () ((variant "Fixable" (ConPos)) (variant "FixableUnsafe" (ConPos)) (variant "SuggestOnly" (ConPos)) (variant "NotFixable" (ConPos))) ())
(DTypeSig true "maxApplicability" (TyFun (TyCon "Fixability") (TyApp (TyCon "Option") (TyCon "Applicability"))))
(DFunDef false "maxApplicability" ((PCon "Fixable")) (EApp (EVar "Some") (EVar "Safe")))
(DFunDef false "maxApplicability" ((PCon "FixableUnsafe")) (EApp (EVar "Some") (EVar "Unsafe")))
(DFunDef false "maxApplicability" ((PCon "SuggestOnly")) (EApp (EVar "Some") (EVar "Suggest")))
(DFunDef false "maxApplicability" ((PCon "NotFixable")) (EVar "None"))
(DTypeSig true "clampApplicability" (TyFun (TyCon "Applicability") (TyFun (TyCon "Applicability") (TyCon "Applicability"))))
(DFunDef false "clampApplicability" ((PCon "Suggest") PWild) (EVar "Suggest"))
(DFunDef false "clampApplicability" (PWild (PCon "Suggest")) (EVar "Suggest"))
(DFunDef false "clampApplicability" ((PCon "Unsafe") PWild) (EVar "Unsafe"))
(DFunDef false "clampApplicability" (PWild (PCon "Unsafe")) (EVar "Unsafe"))
(DFunDef false "clampApplicability" ((PCon "Safe") (PCon "Safe")) (EVar "Safe"))
(DData Public "Need" () ((variant "NeedsStdlibIndex" (ConPos)) (variant "NeedsProjectIndex" (ConPos)) (variant "NeedsWildIndex" (ConPos)) (variant "NeedsScopes" (ConPos))) ())
(DData Public "RuleMeta" () ((variant "RuleMeta" (ConNamed (field "name" (TyCon "String")) (field "summary" (TyCon "String")) (field "doc" (TyCon "String")) (field "category" (TyCon "Category")) (field "scope" (TyCon "Scope")) (field "ratchet" (TyCon "Ratchet")) (field "defaultSeverity" (TyCon "Severity")) (field "fixability" (TyCon "Fixability")) (field "needs" (TyApp (TyCon "List") (TyCon "Need")))))) ())
(DTypeSig true "ruleMetaName" (TyFun (TyCon "RuleMeta") (TyCon "String")))
(DFunDef false "ruleMetaName" ((PVar "m")) (EFieldAccess (EVar "m") "name"))
(DTypeSig true "needsStdlibIndex" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "needsStdlibIndex" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isStdlibIndexNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig true "needsProjectIndex" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "needsProjectIndex" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isProjectIndexNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig true "readsIndex" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "readsIndex" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isAnyIndexNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig true "needsScopes" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "needsScopes" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isScopesNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig false "isStdlibIndexNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isStdlibIndexNeed" ((PCon "NeedsStdlibIndex")) (EVar "True"))
(DFunDef false "isStdlibIndexNeed" ((PCon "NeedsProjectIndex")) (EVar "True"))
(DFunDef false "isStdlibIndexNeed" ((PCon "NeedsWildIndex")) (EVar "False"))
(DFunDef false "isStdlibIndexNeed" ((PCon "NeedsScopes")) (EVar "False"))
(DTypeSig false "isProjectIndexNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isProjectIndexNeed" ((PCon "NeedsProjectIndex")) (EVar "True"))
(DFunDef false "isProjectIndexNeed" ((PCon "NeedsStdlibIndex")) (EVar "False"))
(DFunDef false "isProjectIndexNeed" ((PCon "NeedsWildIndex")) (EVar "False"))
(DFunDef false "isProjectIndexNeed" ((PCon "NeedsScopes")) (EVar "False"))
(DTypeSig false "isAnyIndexNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isAnyIndexNeed" ((PCon "NeedsScopes")) (EVar "False"))
(DFunDef false "isAnyIndexNeed" ((PCon "NeedsStdlibIndex")) (EVar "True"))
(DFunDef false "isAnyIndexNeed" ((PCon "NeedsProjectIndex")) (EVar "True"))
(DFunDef false "isAnyIndexNeed" ((PCon "NeedsWildIndex")) (EVar "True"))
(DTypeSig true "needsWildIndex" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "needsWildIndex" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isWildIndexNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig false "isWildIndexNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isWildIndexNeed" ((PCon "NeedsWildIndex")) (EVar "True"))
(DFunDef false "isWildIndexNeed" ((PCon "NeedsStdlibIndex")) (EVar "False"))
(DFunDef false "isWildIndexNeed" ((PCon "NeedsProjectIndex")) (EVar "False"))
(DFunDef false "isWildIndexNeed" ((PCon "NeedsScopes")) (EVar "False"))
(DTypeSig false "isScopesNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isScopesNeed" ((PCon "NeedsScopes")) (EVar "True"))
(DFunDef false "isScopesNeed" ((PCon "NeedsStdlibIndex")) (EVar "False"))
(DFunDef false "isScopesNeed" ((PCon "NeedsProjectIndex")) (EVar "False"))
(DFunDef false "isScopesNeed" ((PCon "NeedsWildIndex")) (EVar "False"))
(DData Public "Ctx" () ((variant "Ctx" (ConNamed (field "ctxDeclName" (TyCon "String")) (field "ctxParams" (TyApp (TyCon "List") (TyCon "Pat"))) (field "ctxInTest" (TyCon "Bool")) (field "ctxParent" (TyApp (TyCon "Option") (TyCon "ExprKind"))) (field "ctxSpan" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "ctxOwn" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "ctxDeclLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "ctxBinding" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))))) ())
(DData Public "Visitor" () ((variant "OnExpr" (ConPos (TyApp (TyCon "List") (TyCon "ExprKind")) (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding")))))) (variant "OnAnyExpr" (ConPos (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding")))))) (variant "OnDecl" (ConPos (TyFun (TyCon "Ctx") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding"))))))) ())
(DData Public "RuleCheck" () ((variant "WholeFile" (ConPos (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))) (variant "Visits" (ConPos (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor")))))))))) ())
(DData Public "Summary" () ((variant "DupOccs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))) (variant "TwinFuns" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "TwinFun"))))) ())
(DImpl true "Eq" ((TyCon "Summary")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DupOccs" (PVar "$der$a0")) (PCon "DupOccs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TwinFuns" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TwinFuns" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Summary")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DupOccs" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DupOccs ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TwinFuns" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TwinFuns ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "TwinFun" () ((variant "TwinFun" (ConNamed (field "tfName" (TyCon "String")) (field "tfLine" (TyCon "Int")) (field "tfShape" (TyCon "String")) (field "tfTypes" (TyCon "String")) (field "tfLocals" (TyCon "String")) (field "tfCalls" (TyApp (TyCon "List") (TyCon "TwinCall"))) (field "tfPlain" (TyCon "Bool")) (field "tfExported" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "TwinFun")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TwinFun" ((rf "tfName" (PVar "$der$a0")) (rf "tfLine" (PVar "$der$a1")) (rf "tfShape" (PVar "$der$a2")) (rf "tfTypes" (PVar "$der$a3")) (rf "tfLocals" (PVar "$der$a4")) (rf "tfCalls" (PVar "$der$a5")) (rf "tfPlain" (PVar "$der$a6")) (rf "tfExported" (PVar "$der$a7"))) false) (PRec "TwinFun" ((rf "tfName" (PVar "$der$b0")) (rf "tfLine" (PVar "$der$b1")) (rf "tfShape" (PVar "$der$b2")) (rf "tfTypes" (PVar "$der$b3")) (rf "tfLocals" (PVar "$der$b4")) (rf "tfCalls" (PVar "$der$b5")) (rf "tfPlain" (PVar "$der$b6")) (rf "tfExported" (PVar "$der$b7"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))))))))
(DImpl true "Debug" ((TyCon "TwinFun")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "TwinFun" ((rf "tfName" (PVar "$der$a0")) (rf "tfLine" (PVar "$der$a1")) (rf "tfShape" (PVar "$der$a2")) (rf "tfTypes" (PVar "$der$a3")) (rf "tfLocals" (PVar "$der$a4")) (rf "tfCalls" (PVar "$der$a5")) (rf "tfPlain" (PVar "$der$a6")) (rf "tfExported" (PVar "$der$a7"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TwinFun {")) (ELit (LString " tfName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", tfLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", tfShape = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", tfTypes = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", tfLocals = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", tfCalls = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", tfPlain = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", tfExported = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString " }"))))))))
(DData Public "TwinCall" () ((variant "CallsOwn" (ConPos (TyCon "String"))) (variant "CallsImport" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "TwinCall")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "CallsOwn" (PVar "$der$a0")) (PCon "CallsOwn" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CallsImport" (PVar "$der$a0") (PVar "$der$a1")) (PCon "CallsImport" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "TwinCall")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "CallsOwn" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CallsOwn ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CallsImport" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CallsImport ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ProjectRule" () ((variant "ProjectRule" (ConNamed (field "meta" (TyCon "RuleMeta")) (field "name" (TyCon "String")) (field "descr" (TyCon "String")) (field "severity" (TyCon "Severity")) (field "enabled" (TyCon "Bool")) (field "prSummarize" (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Summary")))))) (field "prEvaluate" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))) (TyApp (TyCon "List") (TyCon "Finding")))))))) ())
(DData Public "Rule" () ((variant "Rule" (ConNamed (field "meta" (TyCon "RuleMeta")) (field "name" (TyCon "String")) (field "descr" (TyCon "String")) (field "severity" (TyCon "Severity")) (field "enabled" (TyCon "Bool")) (field "check" (TyCon "RuleCheck")) (field "fix" (TyApp (TyCon "Option") (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))))) ())
(DTypeSig true "mkRule" (TyFun (TyCon "RuleMeta") (TyFun (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyCon "Rule")))))
(DFunDef false "mkRule" ((PVar "m") (PVar "check") (PVar "fix")) (EApp (EApp (EApp (EVar "ruleOf") (EVar "m")) (EApp (EVar "WholeFile") (EVar "check"))) (EVar "fix")))
(DTypeSig true "mkVisitorRule" (TyFun (TyCon "RuleMeta") (TyFun (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyCon "Rule")))))
(DFunDef false "mkVisitorRule" ((PVar "m") (PVar "visits") (PVar "fix")) (EApp (EApp (EApp (EVar "ruleOf") (EVar "m")) (EApp (EVar "Visits") (EVar "visits"))) (EVar "fix")))
(DTypeSig false "ruleOf" (TyFun (TyCon "RuleMeta") (TyFun (TyCon "RuleCheck") (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyCon "Rule")))))
(DFunDef false "ruleOf" ((PVar "m") (PVar "check") (PVar "fix")) (ERecordCreate "Rule" ((fa "meta" (EVar "m")) (fa "name" (EFieldAccess (EVar "m") "name")) (fa "descr" (EFieldAccess (EVar "m") "summary")) (fa "severity" (EFieldAccess (EVar "m") "defaultSeverity")) (fa "enabled" (EVar "True")) (fa "check" (EVar "check")) (fa "fix" (EMatch (EFieldAccess (EVar "m") "fixability") (arm (PCon "Fixable") () (EVar "fix")) (arm (PCon "FixableUnsafe") () (EVar "fix")) (arm (PCon "SuggestOnly") () (EVar "None")) (arm (PCon "NotFixable") () (EVar "None")))))))
(DTypeSig true "mkProjectRule" (TyFun (TyCon "RuleMeta") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Summary"))))) (TyFun (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))) (TyApp (TyCon "List") (TyCon "Finding")))) (TyCon "ProjectRule")))))
(DFunDef false "mkProjectRule" ((PVar "m") (PVar "summarize") (PVar "evaluate")) (ERecordCreate "ProjectRule" ((fa "meta" (EVar "m")) (fa "name" (EFieldAccess (EVar "m") "name")) (fa "descr" (EFieldAccess (EVar "m") "summary")) (fa "severity" (EFieldAccess (EVar "m") "defaultSeverity")) (fa "enabled" (EVar "True")) (fa "prSummarize" (EVar "summarize")) (fa "prEvaluate" (EVar "evaluate")))))
(DData Public "StdlibIndex" () ((variant "StdlibIndex" (ConPos (TyCon "ProjectIndex")))) ())
(DTypeSig true "emptyStdlibIndex" (TyCon "StdlibIndex"))
(DFunDef false "emptyStdlibIndex" () (EApp (EVar "StdlibIndex") (EVar "emptyProjectIndex")))
(DTypeSig true "mkStdlibIndex" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "StdlibIndex"))))))
(DFunDef false "mkStdlibIndex" ((PVar "stdDigest") (PVar "projDigest") (PVar "stdlibRows") (PVar "projectRows")) (EApp (EVar "StdlibIndex") (EApp (EApp (EApp (EApp (EVar "mkProjectIndexWith") (EVar "stdDigest")) (EVar "projDigest")) (EVar "stdlibRows")) (EVar "projectRows"))))
(DTypeSig true "mkStdlibIndexRoots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyCon "StdlibIndex")))))
(DFunDef false "mkStdlibIndexRoots" ((PVar "stdDigest") (PVar "stdlibRows") (PVar "roots")) (EApp (EVar "StdlibIndex") (EApp (EApp (EApp (EVar "mkProjectIndexRoots") (EVar "stdDigest")) (EVar "stdlibRows")) (EVar "roots"))))
(DTypeSig true "mkStdlibIndexDeps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyCon "StdlibIndex")))))))
(DFunDef false "mkStdlibIndexDeps" ((PVar "stdDigest") (PVar "stdlibRows") (PVar "roots") (PVar "depRoots") (PVar "deps")) (EApp (EVar "StdlibIndex") (EApp (EApp (EApp (EApp (EApp (EVar "mkProjectIndexDeps") (EVar "stdDigest")) (EVar "stdlibRows")) (EVar "roots")) (EVar "depRoots")) (EVar "deps"))))
(DTypeSig true "stdlibIndexFingerprint" (TyFun (TyCon "StdlibIndex") (TyCon "String")))
(DFunDef false "stdlibIndexFingerprint" ((PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "indexFingerprint") (EVar "ix")))
(DTypeSig true "projectIndexOf" (TyFun (TyCon "StdlibIndex") (TyCon "ProjectIndex")))
(DFunDef false "projectIndexOf" ((PCon "StdlibIndex" (PVar "ix"))) (EVar "ix"))
(DTypeSig true "recordingStdlibIndex" (TyFun (TyCon "StdlibIndex") (TyCon "StdlibIndex")))
(DFunDef false "recordingStdlibIndex" ((PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "StdlibIndex") (EApp (EVar "recording") (EVar "ix"))))
(DTypeSig true "withStdlibLocalMods" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "StdlibIndex") (TyCon "StdlibIndex"))))
(DFunDef false "withStdlibLocalMods" ((PVar "states") (PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "StdlibIndex") (EApp (EApp (EVar "withLocalModStates") (EVar "states")) (EVar "ix"))))
(DTypeSig true "stdlibLocalModAsked" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "stdlibLocalModAsked" ((PCon "StdlibIndex" (PVar "ix")) (PVar "modId")) (EApp (EApp (EVar "localModAsked") (EVar "ix")) (EVar "modId")))
(DTypeSig true "localModOfQuestion" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "localModOfQuestion" () (EVar "localModOfKey"))
(DTypeSig true "stdlibRecorded" (TyFun (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "Answer"))))
(DFunDef false "stdlibRecorded" ((PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "recordedAnswers") (EVar "ix")))
(DTypeSig true "stdlibAnswersHold" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "Answer")) (TyCon "Bool"))))
(DFunDef false "stdlibAnswersHold" ((PCon "StdlibIndex" (PVar "ix")) (PVar "recorded")) (EApp (EApp (EVar "answersHold") (EVar "ix")) (EVar "recorded")))
(DTypeSig true "stdlibEntriesOf" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))))))
(DFunDef false "stdlibEntriesOf" ((PCon "StdlibIndex" (PVar "ix")) (PVar "name")) (EApp (EApp (EVar "flatMap") (EVar "exportedSigEntry")) (EApp (EApp (EApp (EVar "stdlibRowsNamed") (EVar "ix")) (EVar "NsValue")) (EVar "name"))))
(DTypeSig false "exportedSigEntry" (TyFun (TyCon "IndexRow") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "exportedSigEntry" ((PVar "r")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "ixrKind") (EVar "RkValue")) (EFieldAccess (EVar "r") "ixrExported")) (EMatch (EApp (EVar "rowSig") (EVar "r")) (arm (PCon "Some" (PVar "t")) () (EListLit (ETuple (EFieldAccess (EVar "r") "ixrModule") (EVar "t")))) (arm (PCon "None") () (EListLit))) (EListLit)))
(DTypeSig true "stdlibSigIn" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ty"))))))
(DFunDef false "stdlibSigIn" ((PVar "idx") (PVar "modName") (PVar "name")) (EApp (EApp (EVar "lookupAssoc") (EVar "modName")) (EApp (EApp (EVar "stdlibEntriesOf") (EVar "idx")) (EVar "name"))))
(DTypeSig true "stdlibSigTextIn" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "stdlibSigTextIn" ((PVar "idx") (PVar "modName") (PVar "name")) (EApp (EApp (EVar "map") (EVar "ppTy")) (EApp (EApp (EApp (EVar "stdlibSigIn") (EVar "idx")) (EVar "modName")) (EVar "name"))))
(DTypeSig true "stdlibIndexNames" (TyFun (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stdlibIndexNames" ((PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "stdlibValueNames") (EVar "ix")))
(DTypeSig true "stdlibKnowsModule" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "stdlibKnowsModule" ((PCon "StdlibIndex" (PVar "ix")) (PVar "modName")) (EApp (EApp (EVar "stdlibHasValueModule") (EVar "ix")) (EVar "modName")))
(DTypeSig true "stdlibAmbiguousNames" (TyFun (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stdlibAmbiguousNames" ((PVar "idx")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EApp (EVar "stdlibEntriesOf") (EVar "idx")) (EVar "n"))) (ELit (LInt 1))))) (EApp (EVar "stdlibIndexNames") (EVar "idx"))))
(DData Public "StdlibIndexError" () ((variant "StdlibIndexError" (ConNamed (field "path" (TyCon "String")) (field "source" (TyCon "String")) (field "diagnostic" (TyCon "Diag"))))) ())
(DData Public "DirScope" () ((variant "DScopeLine" (ConPos (TyCon "Int"))) (variant "DScopeSpan" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "DScopeFile" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DirScope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DScopeLine" (PVar "$der$a0")) (PCon "DScopeLine" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DScopeSpan" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DScopeSpan" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "DScopeFile") (PCon "DScopeFile")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DirScope")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DScopeLine" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DScopeLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DScopeSpan" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DScopeSpan ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "DScopeFile") () (ELit (LString "DScopeFile")))))))
(DData Public "Directive" () ((variant "Directive" (ConPos (TyCon "Int") (TyCon "DirScope") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "Directive")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Directive" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Directive" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Directive")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Directive" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Directive ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DData Public "DupClause" () ((variant "DupClause" (ConNamed (field "dcName" (TyCon "String")) (field "dcLine" (TyCon "Int")) (field "dcKey" (TyCon "String")) (field "dcCost" (TyCon "Int")) (field "dcPure" (TyCon "Bool"))))) ())
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "Decl" true) (mem "Expr" false) (mem "Pat" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "ExprKind" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "FileScopes" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true) (mem "Diag" true))))
(DUse false (UseAlias ("driver" "diagnostic_value") "DV"))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "filterList" false) (mem "lookupAssoc" false) (mem "anyList" false))))
(DUse true (UseGroup ("support" "memo") ((mem "Memo" false) (mem "memoGet" false) (mem "memoMap" false) (mem "memoNew" false) (mem "memoReady" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "IndexRow" true) (mem "RowKind" true) (mem "Ns" true) (mem "ProjectIndex" false) (mem "Answer" false) (mem "rowSig" false) (mem "emptyProjectIndex" false) (mem "mkProjectIndexWith" false) (mem "mkProjectIndexRoots" false) (mem "mkProjectIndexDeps" false) (mem "indexFingerprint" false) (mem "recording" false) (mem "recordedAnswers" false) (mem "answersHold" false) (mem "stdlibRowsNamed" false) (mem "stdlibValueNames" false) (mem "stdlibHasValueModule" false) (mem "withLocalModStates" false) (mem "localModAsked" false) (mem "localModOfKey" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "ppTy" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false))))
(DData Public "Finding" () ((variant "Finding" (ConNamed (field "rule" (TyCon "String")) (field "message" (TyCon "String")) (field "severity" (TyCon "Severity")) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "fix" (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))))))) ())
(DData Public "Applicability" () ((variant "Safe" (ConPos)) (variant "Unsafe" (ConPos)) (variant "Suggest" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Applicability")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Safe") (PCon "Safe")) () (EVar "True")) (arm (PTuple (PCon "Unsafe") (PCon "Unsafe")) () (EVar "True")) (arm (PTuple (PCon "Suggest") (PCon "Suggest")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "FixEdit" () ((variant "FixEdit" (ConNamed (field "feSpan" (TyCon "Loc")) (field "feText" (TyCon "String"))))) ())
(DData Public "Fix" () ((variant "Fix" (ConNamed (field "fixApplicability" (TyCon "Applicability")) (field "fixEdits" (TyApp (TyCon "List") (TyCon "FixEdit"))) (field "fixMessage" (TyCon "String"))))) ())
(DTypeSig true "applicabilityText" (TyFun (TyCon "Applicability") (TyCon "String")))
(DFunDef false "applicabilityText" ((PCon "Safe")) (ELit (LString "safe")))
(DFunDef false "applicabilityText" ((PCon "Unsafe")) (ELit (LString "unsafe")))
(DFunDef false "applicabilityText" ((PCon "Suggest")) (ELit (LString "suggest")))
(DTypeSig true "fixToDiagFix" (TyFun (TyCon "Fix") (TyCon "DV.Fix")))
(DFunDef false "fixToDiagFix" ((PVar "fx")) (EApp (EApp (EVar "DV.FixEdits") (EApp (EVar "applicabilityText") (EFieldAccess (EVar "fx") "fixApplicability"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "feSpan") (EFieldAccess (EVar "e") "feText")))) (EFieldAccess (EVar "fx") "fixEdits"))))
(DTypeSig true "noFix" (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))))
(DFunDef false "noFix" () (EApp (EVar "memoReady") (EVar "None")))
(DTypeSig true "fixLater" (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "fixLater" () (EVar "memoNew"))
(DTypeSig true "findingFixOf" (TyFun (TyCon "Finding") (TyApp (TyCon "Option") (TyCon "Fix"))))
(DFunDef false "findingFixOf" ((PVar "f")) (EApp (EVar "memoGet") (EFieldAccess (EVar "f") "fix")))
(DData Public "CommentBlock" () ((variant "CommentBlock" (ConNamed (field "blockFirst" (TyCon "Int")) (field "blockLast" (TyCon "Int")) (field "blockTrailing" (TyCon "Bool")) (field "blockText" (TyCon "String"))))) ())
(DData Public "ProseComments" () ((variant "ProseComments" (ConNamed (field "proseBlocks" (TyApp (TyCon "List") (TyCon "Comment"))) (field "proseLines" (TyApp (TyCon "List") (TyCon "Comment")))))) ())
(DData Public "FileFacts" () ((variant "FileFacts" (ConNamed (field "ffSrc" (TyCon "String")) (field "ffComments" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "Comment")))) (field "ffCodeLines" (TyApp (TyCon "Memo") (TyApp (TyCon "Array") (TyCon "String")))) (field "ffCommentBlocks" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "CommentBlock")))) (field "ffProseComments" (TyApp (TyCon "Memo") (TyCon "ProseComments"))) (field "ffOracle" (TyApp (TyCon "Memo") (TyCon "Oracle"))) (field "ffDeclLocs" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))) (field "ffDirectives" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "Directive")))) (field "ffDupClauses" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "DupClause")))) (field "ffScopes" (TyApp (TyCon "Memo") (TyCon "FileScopes"))) (field "ffLines" (TyApp (TyCon "Memo") (TyApp (TyCon "Array") (TyCon "String")))) (field "ffLocalMods" (TyApp (TyCon "List") (TyCon "String"))) (field "ffCanonPath" (TyCon "String")) (field "ffStdlibRel" (TyApp (TyCon "Option") (TyCon "String"))) (field "ffSiblingReads" (TyApp (TyCon "Memo") (TyCon "SiblingReads")))))) ())
(DData Public "SiblingReads" () ((variant "SiblingNames" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "SiblingAny" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SiblingReads")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SiblingNames" (PVar "$der$a0")) (PCon "SiblingNames" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SiblingAny") (PCon "SiblingAny")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SiblingReads")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SiblingNames" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SiblingNames ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SiblingAny") () (ELit (LString "SiblingAny")))))))
(DTypeSig true "siblingMayRead" (TyFun (TyCon "String") (TyFun (TyCon "SiblingReads") (TyCon "Bool"))))
(DFunDef false "siblingMayRead" ((PVar "name") (PCon "SiblingNames" (PVar "names"))) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "names")))
(DFunDef false "siblingMayRead" (PWild (PCon "SiblingAny")) (EVar "True"))
(DData Public "FixPlace" () ((variant "FixPlace" (ConNamed (field "fpLocalMods" (TyApp (TyCon "List") (TyCon "String"))) (field "fpSiblingReads" (TyCon "SiblingReads"))))) ())
(DTypeSig true "noPlace" (TyCon "FixPlace"))
(DFunDef false "noPlace" () (ERecordCreate "FixPlace" ((fa "fpLocalMods" (EListLit)) (fa "fpSiblingReads" (EApp (EVar "SiblingNames") (EListLit))))))
(DTypeSig true "factComments" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "Comment"))))
(DFunDef false "factComments" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffComments")))
(DTypeSig true "factCodeLines" (TyFun (TyCon "FileFacts") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "factCodeLines" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffCodeLines")))
(DTypeSig true "factCommentBlocks" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "CommentBlock"))))
(DFunDef false "factCommentBlocks" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffCommentBlocks")))
(DTypeSig true "factProseComments" (TyFun (TyCon "FileFacts") (TyCon "ProseComments")))
(DFunDef false "factProseComments" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffProseComments")))
(DTypeSig true "factOracle" (TyFun (TyCon "FileFacts") (TyCon "Oracle")))
(DFunDef false "factOracle" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffOracle")))
(DTypeSig true "factDeclLocs" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "factDeclLocs" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffDeclLocs")))
(DTypeSig true "factDupClauses" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "DupClause"))))
(DFunDef false "factDupClauses" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffDupClauses")))
(DTypeSig true "factScopes" (TyFun (TyCon "FileFacts") (TyCon "FileScopes")))
(DFunDef false "factScopes" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffScopes")))
(DTypeSig true "factLines" (TyFun (TyCon "FileFacts") (TyApp (TyCon "Array") (TyCon "String"))))
(DFunDef false "factLines" ((PVar "ff")) (EApp (EVar "memoGet") (EFieldAccess (EVar "ff") "ffLines")))
(DData Public "Category" () ((variant "Correctness" (ConPos)) (variant "Suspicious" (ConPos)) (variant "Perf" (ConPos)) (variant "Complexity" (ConPos)) (variant "Style" (ConPos))) ())
(DData Public "Scope" () ((variant "Universal" (ConPos)) (variant "Internal" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Scope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Universal") (PCon "Universal")) () (EVar "True")) (arm (PTuple (PCon "Internal") (PCon "Internal")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Ratchet" () ((variant "Gated" (ConPos)) (variant "Baselined" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Ratchet")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Gated") (PCon "Gated")) () (EVar "True")) (arm (PTuple (PCon "Baselined") (PCon "Baselined")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Fixability" () ((variant "Fixable" (ConPos)) (variant "FixableUnsafe" (ConPos)) (variant "SuggestOnly" (ConPos)) (variant "NotFixable" (ConPos))) ())
(DTypeSig true "maxApplicability" (TyFun (TyCon "Fixability") (TyApp (TyCon "Option") (TyCon "Applicability"))))
(DFunDef false "maxApplicability" ((PCon "Fixable")) (EApp (EVar "Some") (EVar "Safe")))
(DFunDef false "maxApplicability" ((PCon "FixableUnsafe")) (EApp (EVar "Some") (EVar "Unsafe")))
(DFunDef false "maxApplicability" ((PCon "SuggestOnly")) (EApp (EVar "Some") (EVar "Suggest")))
(DFunDef false "maxApplicability" ((PCon "NotFixable")) (EVar "None"))
(DTypeSig true "clampApplicability" (TyFun (TyCon "Applicability") (TyFun (TyCon "Applicability") (TyCon "Applicability"))))
(DFunDef false "clampApplicability" ((PCon "Suggest") PWild) (EVar "Suggest"))
(DFunDef false "clampApplicability" (PWild (PCon "Suggest")) (EVar "Suggest"))
(DFunDef false "clampApplicability" ((PCon "Unsafe") PWild) (EVar "Unsafe"))
(DFunDef false "clampApplicability" (PWild (PCon "Unsafe")) (EVar "Unsafe"))
(DFunDef false "clampApplicability" ((PCon "Safe") (PCon "Safe")) (EVar "Safe"))
(DData Public "Need" () ((variant "NeedsStdlibIndex" (ConPos)) (variant "NeedsProjectIndex" (ConPos)) (variant "NeedsWildIndex" (ConPos)) (variant "NeedsScopes" (ConPos))) ())
(DData Public "RuleMeta" () ((variant "RuleMeta" (ConNamed (field "name" (TyCon "String")) (field "summary" (TyCon "String")) (field "doc" (TyCon "String")) (field "category" (TyCon "Category")) (field "scope" (TyCon "Scope")) (field "ratchet" (TyCon "Ratchet")) (field "defaultSeverity" (TyCon "Severity")) (field "fixability" (TyCon "Fixability")) (field "needs" (TyApp (TyCon "List") (TyCon "Need")))))) ())
(DTypeSig true "ruleMetaName" (TyFun (TyCon "RuleMeta") (TyCon "String")))
(DFunDef false "ruleMetaName" ((PVar "m")) (EFieldAccess (EVar "m") "name"))
(DTypeSig true "needsStdlibIndex" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "needsStdlibIndex" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isStdlibIndexNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig true "needsProjectIndex" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "needsProjectIndex" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isProjectIndexNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig true "readsIndex" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "readsIndex" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isAnyIndexNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig true "needsScopes" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "needsScopes" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isScopesNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig false "isStdlibIndexNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isStdlibIndexNeed" ((PCon "NeedsStdlibIndex")) (EVar "True"))
(DFunDef false "isStdlibIndexNeed" ((PCon "NeedsProjectIndex")) (EVar "True"))
(DFunDef false "isStdlibIndexNeed" ((PCon "NeedsWildIndex")) (EVar "False"))
(DFunDef false "isStdlibIndexNeed" ((PCon "NeedsScopes")) (EVar "False"))
(DTypeSig false "isProjectIndexNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isProjectIndexNeed" ((PCon "NeedsProjectIndex")) (EVar "True"))
(DFunDef false "isProjectIndexNeed" ((PCon "NeedsStdlibIndex")) (EVar "False"))
(DFunDef false "isProjectIndexNeed" ((PCon "NeedsWildIndex")) (EVar "False"))
(DFunDef false "isProjectIndexNeed" ((PCon "NeedsScopes")) (EVar "False"))
(DTypeSig false "isAnyIndexNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isAnyIndexNeed" ((PCon "NeedsScopes")) (EVar "False"))
(DFunDef false "isAnyIndexNeed" ((PCon "NeedsStdlibIndex")) (EVar "True"))
(DFunDef false "isAnyIndexNeed" ((PCon "NeedsProjectIndex")) (EVar "True"))
(DFunDef false "isAnyIndexNeed" ((PCon "NeedsWildIndex")) (EVar "True"))
(DTypeSig true "needsWildIndex" (TyFun (TyCon "RuleMeta") (TyCon "Bool")))
(DFunDef false "needsWildIndex" ((PVar "m")) (EApp (EApp (EVar "anyList") (EVar "isWildIndexNeed")) (EFieldAccess (EVar "m") "needs")))
(DTypeSig false "isWildIndexNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isWildIndexNeed" ((PCon "NeedsWildIndex")) (EVar "True"))
(DFunDef false "isWildIndexNeed" ((PCon "NeedsStdlibIndex")) (EVar "False"))
(DFunDef false "isWildIndexNeed" ((PCon "NeedsProjectIndex")) (EVar "False"))
(DFunDef false "isWildIndexNeed" ((PCon "NeedsScopes")) (EVar "False"))
(DTypeSig false "isScopesNeed" (TyFun (TyCon "Need") (TyCon "Bool")))
(DFunDef false "isScopesNeed" ((PCon "NeedsScopes")) (EVar "True"))
(DFunDef false "isScopesNeed" ((PCon "NeedsStdlibIndex")) (EVar "False"))
(DFunDef false "isScopesNeed" ((PCon "NeedsProjectIndex")) (EVar "False"))
(DFunDef false "isScopesNeed" ((PCon "NeedsWildIndex")) (EVar "False"))
(DData Public "Ctx" () ((variant "Ctx" (ConNamed (field "ctxDeclName" (TyCon "String")) (field "ctxParams" (TyApp (TyCon "List") (TyCon "Pat"))) (field "ctxInTest" (TyCon "Bool")) (field "ctxParent" (TyApp (TyCon "Option") (TyCon "ExprKind"))) (field "ctxSpan" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "ctxOwn" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "ctxDeclLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "ctxBinding" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))))) ())
(DData Public "Visitor" () ((variant "OnExpr" (ConPos (TyApp (TyCon "List") (TyCon "ExprKind")) (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding")))))) (variant "OnAnyExpr" (ConPos (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding")))))) (variant "OnDecl" (ConPos (TyFun (TyCon "Ctx") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding"))))))) ())
(DData Public "RuleCheck" () ((variant "WholeFile" (ConPos (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))) (variant "Visits" (ConPos (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor")))))))))) ())
(DData Public "Summary" () ((variant "DupOccs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))) (variant "TwinFuns" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "TwinFun"))))) ())
(DImpl true "Eq" ((TyCon "Summary")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DupOccs" (PVar "$der$a0")) (PCon "DupOccs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TwinFuns" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TwinFuns" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Summary")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DupOccs" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DupOccs ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TwinFuns" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TwinFuns ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "TwinFun" () ((variant "TwinFun" (ConNamed (field "tfName" (TyCon "String")) (field "tfLine" (TyCon "Int")) (field "tfShape" (TyCon "String")) (field "tfTypes" (TyCon "String")) (field "tfLocals" (TyCon "String")) (field "tfCalls" (TyApp (TyCon "List") (TyCon "TwinCall"))) (field "tfPlain" (TyCon "Bool")) (field "tfExported" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "TwinFun")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TwinFun" ((rf "tfName" (PVar "$der$a0")) (rf "tfLine" (PVar "$der$a1")) (rf "tfShape" (PVar "$der$a2")) (rf "tfTypes" (PVar "$der$a3")) (rf "tfLocals" (PVar "$der$a4")) (rf "tfCalls" (PVar "$der$a5")) (rf "tfPlain" (PVar "$der$a6")) (rf "tfExported" (PVar "$der$a7"))) false) (PRec "TwinFun" ((rf "tfName" (PVar "$der$b0")) (rf "tfLine" (PVar "$der$b1")) (rf "tfShape" (PVar "$der$b2")) (rf "tfTypes" (PVar "$der$b3")) (rf "tfLocals" (PVar "$der$b4")) (rf "tfCalls" (PVar "$der$b5")) (rf "tfPlain" (PVar "$der$b6")) (rf "tfExported" (PVar "$der$b7"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))))))))
(DImpl true "Debug" ((TyCon "TwinFun")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "TwinFun" ((rf "tfName" (PVar "$der$a0")) (rf "tfLine" (PVar "$der$a1")) (rf "tfShape" (PVar "$der$a2")) (rf "tfTypes" (PVar "$der$a3")) (rf "tfLocals" (PVar "$der$a4")) (rf "tfCalls" (PVar "$der$a5")) (rf "tfPlain" (PVar "$der$a6")) (rf "tfExported" (PVar "$der$a7"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TwinFun {")) (ELit (LString " tfName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", tfLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", tfShape = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", tfTypes = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", tfLocals = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", tfCalls = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", tfPlain = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", tfExported = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString " }"))))))))
(DData Public "TwinCall" () ((variant "CallsOwn" (ConPos (TyCon "String"))) (variant "CallsImport" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "TwinCall")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "CallsOwn" (PVar "$der$a0")) (PCon "CallsOwn" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CallsImport" (PVar "$der$a0") (PVar "$der$a1")) (PCon "CallsImport" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "TwinCall")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "CallsOwn" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CallsOwn ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CallsImport" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CallsImport ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ProjectRule" () ((variant "ProjectRule" (ConNamed (field "meta" (TyCon "RuleMeta")) (field "name" (TyCon "String")) (field "descr" (TyCon "String")) (field "severity" (TyCon "Severity")) (field "enabled" (TyCon "Bool")) (field "prSummarize" (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Summary")))))) (field "prEvaluate" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))) (TyApp (TyCon "List") (TyCon "Finding")))))))) ())
(DData Public "Rule" () ((variant "Rule" (ConNamed (field "meta" (TyCon "RuleMeta")) (field "name" (TyCon "String")) (field "descr" (TyCon "String")) (field "severity" (TyCon "Severity")) (field "enabled" (TyCon "Bool")) (field "check" (TyCon "RuleCheck")) (field "fix" (TyApp (TyCon "Option") (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))))))) ())
(DTypeSig true "mkRule" (TyFun (TyCon "RuleMeta") (TyFun (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyCon "Rule")))))
(DFunDef false "mkRule" ((PVar "m") (PVar "check") (PVar "fix")) (EApp (EApp (EApp (EVar "ruleOf") (EVar "m")) (EApp (EVar "WholeFile") (EVar "check"))) (EVar "fix")))
(DTypeSig true "mkVisitorRule" (TyFun (TyCon "RuleMeta") (TyFun (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))) (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyCon "Rule")))))
(DFunDef false "mkVisitorRule" ((PVar "m") (PVar "visits") (PVar "fix")) (EApp (EApp (EApp (EVar "ruleOf") (EVar "m")) (EApp (EVar "Visits") (EVar "visits"))) (EVar "fix")))
(DTypeSig false "ruleOf" (TyFun (TyCon "RuleMeta") (TyFun (TyCon "RuleCheck") (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "Oracle") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyCon "Rule")))))
(DFunDef false "ruleOf" ((PVar "m") (PVar "check") (PVar "fix")) (ERecordCreate "Rule" ((fa "meta" (EVar "m")) (fa "name" (EFieldAccess (EVar "m") "name")) (fa "descr" (EFieldAccess (EVar "m") "summary")) (fa "severity" (EFieldAccess (EVar "m") "defaultSeverity")) (fa "enabled" (EVar "True")) (fa "check" (EVar "check")) (fa "fix" (EMatch (EFieldAccess (EVar "m") "fixability") (arm (PCon "Fixable") () (EVar "fix")) (arm (PCon "FixableUnsafe") () (EVar "fix")) (arm (PCon "SuggestOnly") () (EVar "None")) (arm (PCon "NotFixable") () (EVar "None")))))))
(DTypeSig true "mkProjectRule" (TyFun (TyCon "RuleMeta") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Summary"))))) (TyFun (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))) (TyApp (TyCon "List") (TyCon "Finding")))) (TyCon "ProjectRule")))))
(DFunDef false "mkProjectRule" ((PVar "m") (PVar "summarize") (PVar "evaluate")) (ERecordCreate "ProjectRule" ((fa "meta" (EVar "m")) (fa "name" (EFieldAccess (EVar "m") "name")) (fa "descr" (EFieldAccess (EVar "m") "summary")) (fa "severity" (EFieldAccess (EVar "m") "defaultSeverity")) (fa "enabled" (EVar "True")) (fa "prSummarize" (EVar "summarize")) (fa "prEvaluate" (EVar "evaluate")))))
(DData Public "StdlibIndex" () ((variant "StdlibIndex" (ConPos (TyCon "ProjectIndex")))) ())
(DTypeSig true "emptyStdlibIndex" (TyCon "StdlibIndex"))
(DFunDef false "emptyStdlibIndex" () (EApp (EVar "StdlibIndex") (EVar "emptyProjectIndex")))
(DTypeSig true "mkStdlibIndex" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "StdlibIndex"))))))
(DFunDef false "mkStdlibIndex" ((PVar "stdDigest") (PVar "projDigest") (PVar "stdlibRows") (PVar "projectRows")) (EApp (EVar "StdlibIndex") (EApp (EApp (EApp (EApp (EVar "mkProjectIndexWith") (EVar "stdDigest")) (EVar "projDigest")) (EVar "stdlibRows")) (EVar "projectRows"))))
(DTypeSig true "mkStdlibIndexRoots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyCon "StdlibIndex")))))
(DFunDef false "mkStdlibIndexRoots" ((PVar "stdDigest") (PVar "stdlibRows") (PVar "roots")) (EApp (EVar "StdlibIndex") (EApp (EApp (EApp (EVar "mkProjectIndexRoots") (EVar "stdDigest")) (EVar "stdlibRows")) (EVar "roots"))))
(DTypeSig true "mkStdlibIndexDeps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IndexRow")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (TyCon "StdlibIndex")))))))
(DFunDef false "mkStdlibIndexDeps" ((PVar "stdDigest") (PVar "stdlibRows") (PVar "roots") (PVar "depRoots") (PVar "deps")) (EApp (EVar "StdlibIndex") (EApp (EApp (EApp (EApp (EApp (EVar "mkProjectIndexDeps") (EVar "stdDigest")) (EVar "stdlibRows")) (EVar "roots")) (EVar "depRoots")) (EVar "deps"))))
(DTypeSig true "stdlibIndexFingerprint" (TyFun (TyCon "StdlibIndex") (TyCon "String")))
(DFunDef false "stdlibIndexFingerprint" ((PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "indexFingerprint") (EVar "ix")))
(DTypeSig true "projectIndexOf" (TyFun (TyCon "StdlibIndex") (TyCon "ProjectIndex")))
(DFunDef false "projectIndexOf" ((PCon "StdlibIndex" (PVar "ix"))) (EVar "ix"))
(DTypeSig true "recordingStdlibIndex" (TyFun (TyCon "StdlibIndex") (TyCon "StdlibIndex")))
(DFunDef false "recordingStdlibIndex" ((PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "StdlibIndex") (EApp (EVar "recording") (EVar "ix"))))
(DTypeSig true "withStdlibLocalMods" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool"))) (TyFun (TyCon "StdlibIndex") (TyCon "StdlibIndex"))))
(DFunDef false "withStdlibLocalMods" ((PVar "states") (PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "StdlibIndex") (EApp (EApp (EVar "withLocalModStates") (EVar "states")) (EVar "ix"))))
(DTypeSig true "stdlibLocalModAsked" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "stdlibLocalModAsked" ((PCon "StdlibIndex" (PVar "ix")) (PVar "modId")) (EApp (EApp (EVar "localModAsked") (EVar "ix")) (EVar "modId")))
(DTypeSig true "localModOfQuestion" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "localModOfQuestion" () (EVar "localModOfKey"))
(DTypeSig true "stdlibRecorded" (TyFun (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "Answer"))))
(DFunDef false "stdlibRecorded" ((PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "recordedAnswers") (EVar "ix")))
(DTypeSig true "stdlibAnswersHold" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "Answer")) (TyCon "Bool"))))
(DFunDef false "stdlibAnswersHold" ((PCon "StdlibIndex" (PVar "ix")) (PVar "recorded")) (EApp (EApp (EVar "answersHold") (EVar "ix")) (EVar "recorded")))
(DTypeSig true "stdlibEntriesOf" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))))))
(DFunDef false "stdlibEntriesOf" ((PCon "StdlibIndex" (PVar "ix")) (PVar "name")) (EApp (EApp (EDictApp "flatMap") (EVar "exportedSigEntry")) (EApp (EApp (EApp (EVar "stdlibRowsNamed") (EVar "ix")) (EVar "NsValue")) (EVar "name"))))
(DTypeSig false "exportedSigEntry" (TyFun (TyCon "IndexRow") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "exportedSigEntry" ((PVar "r")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "ixrKind") (EVar "RkValue")) (EFieldAccess (EVar "r") "ixrExported")) (EMatch (EApp (EVar "rowSig") (EVar "r")) (arm (PCon "Some" (PVar "t")) () (EListLit (ETuple (EFieldAccess (EVar "r") "ixrModule") (EVar "t")))) (arm (PCon "None") () (EListLit))) (EListLit)))
(DTypeSig true "stdlibSigIn" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ty"))))))
(DFunDef false "stdlibSigIn" ((PVar "idx") (PVar "modName") (PVar "name")) (EApp (EApp (EVar "lookupAssoc") (EVar "modName")) (EApp (EApp (EVar "stdlibEntriesOf") (EVar "idx")) (EVar "name"))))
(DTypeSig true "stdlibSigTextIn" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "stdlibSigTextIn" ((PVar "idx") (PVar "modName") (PVar "name")) (EApp (EApp (EMethodRef "map") (EVar "ppTy")) (EApp (EApp (EApp (EVar "stdlibSigIn") (EVar "idx")) (EVar "modName")) (EVar "name"))))
(DTypeSig true "stdlibIndexNames" (TyFun (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stdlibIndexNames" ((PCon "StdlibIndex" (PVar "ix"))) (EApp (EVar "stdlibValueNames") (EVar "ix")))
(DTypeSig true "stdlibKnowsModule" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "stdlibKnowsModule" ((PCon "StdlibIndex" (PVar "ix")) (PVar "modName")) (EApp (EApp (EVar "stdlibHasValueModule") (EVar "ix")) (EVar "modName")))
(DTypeSig true "stdlibAmbiguousNames" (TyFun (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stdlibAmbiguousNames" ((PVar "idx")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EBinOp ">" (EApp (EVar "listLen") (EApp (EApp (EVar "stdlibEntriesOf") (EVar "idx")) (EVar "n"))) (ELit (LInt 1))))) (EApp (EVar "stdlibIndexNames") (EVar "idx"))))
(DData Public "StdlibIndexError" () ((variant "StdlibIndexError" (ConNamed (field "path" (TyCon "String")) (field "source" (TyCon "String")) (field "diagnostic" (TyCon "Diag"))))) ())
(DData Public "DirScope" () ((variant "DScopeLine" (ConPos (TyCon "Int"))) (variant "DScopeSpan" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "DScopeFile" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DirScope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DScopeLine" (PVar "$der$a0")) (PCon "DScopeLine" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DScopeSpan" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DScopeSpan" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "DScopeFile") (PCon "DScopeFile")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DirScope")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DScopeLine" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DScopeLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DScopeSpan" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DScopeSpan ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "DScopeFile") () (ELit (LString "DScopeFile")))))))
(DData Public "Directive" () ((variant "Directive" (ConPos (TyCon "Int") (TyCon "DirScope") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "Directive")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Directive" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Directive" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Directive")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Directive" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Directive ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DData Public "DupClause" () ((variant "DupClause" (ConNamed (field "dcName" (TyCon "String")) (field "dcLine" (TyCon "Int")) (field "dcKey" (TyCon "String")) (field "dcCost" (TyCon "Int")) (field "dcPure" (TyCon "Bool"))))) ())
